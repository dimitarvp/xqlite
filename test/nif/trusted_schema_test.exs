defmodule Xqlite.NIF.TrustedSchemaTest do
  @moduledoc """
  A view that calls `rtreecheck()` on its own name makes SQLite call itself until the
  stack is used up, which ends the VM. With `trusted_schema` off SQLite refuses that
  function inside a view. The guides name the setting as the defence, and these tests
  hold it.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  import Xqlite.ConnCase

  alias XqliteNIF, as: NIF

  for_each_opener "with trusted_schema off" do
    setup %{conn: conn} do
      assert :ok = Xqlite.Pragma.put(conn, :trusted_schema, false)
    end

    test "a view that checks itself answers an error", %{conn: conn} do
      assert :ok = NIF.execute_batch(conn, view("v", "'v'", 3))
      assert {:error, {:sqlite_failure, %{code: 1}}} = NIF.query(conn, "SELECT * FROM v", [])
    end

    property "a view of any width that checks itself or its neighbour answers an error",
             %{conn: conn} do
      check all(
              width <- integer(1..12),
              checked <- member_of(["v", "w"]),
              db_name <- member_of(["", "'main', "]),
              max_runs: 2000
            ) do
        batch = view("v", "#{db_name}'#{checked}'", width) <> view("w", "#{db_name}'v'", width)
        assert :ok = NIF.execute_batch(conn, batch)
        assert {:error, {:sqlite_failure, %{code: 1}}} = NIF.query(conn, "SELECT * FROM v", [])
        assert :ok = NIF.execute_batch(conn, "DROP VIEW v; DROP VIEW w;")
      end
    end
  end

  defp view(name, checked, width) do
    columns = Enum.map_join(1..width, ", ", &"c#{&1}")
    literals = String.duplicate(", 0", width - 1)
    "CREATE VIEW #{name}(#{columns}) AS SELECT rtreecheck(#{checked})#{literals};"
  end
end
