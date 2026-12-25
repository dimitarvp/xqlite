defmodule Xqlite.NIF.TrustedSchemaTest do
  @moduledoc """
  A view of three or more columns that calls `rtreecheck()` on its own name makes SQLite
  call itself until the stack is used up, which ends the VM. While `trusted_schema` is
  off SQLite refuses that function inside a view, and every connection opens with it off.
  Each test reads the setting first, so a build without the flag fails here and never
  reads such a view.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  import Xqlite.ConnCase
  import Xqlite.TestUtil, only: [tmp_db_path: 1]

  alias XqliteNIF, as: NIF

  for_each_opener "trusted_schema" do
    test "the anchor: it is off, and a view that checks itself answers an error",
         %{conn: conn} do
      assert {:ok, false} = Xqlite.Pragma.get(conn, :trusted_schema)
      assert :ok = NIF.execute_batch(conn, view("v", "'v'", 3))
      assert {:error, {:sqlite_failure, %{code: 1}}} = NIF.query(conn, "SELECT * FROM v", [])
    end

    property "a view of any width that checks itself or its neighbour answers an error",
             %{conn: conn} do
      assert {:ok, false} = Xqlite.Pragma.get(conn, :trusted_schema)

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

    test "turned on with the PRAGMA, a view of one column answers its row", %{conn: conn} do
      assert :ok = Xqlite.Pragma.put(conn, :trusted_schema, true)
      assert_view_answers(conn)
    end
  end

  test "turned on with the option, a view of one column answers its row" do
    path = tmp_db_path("trusted_schema")

    for open <- [&Xqlite.open_in_memory/1, &Xqlite.open(path, &1)] do
      assert {:ok, conn} = open.(trusted_schema: true)
      assert_view_answers(conn)
      assert :ok = Xqlite.close(conn)
    end
  end

  test "a file whose CHECK calls a refused function opens with the option only" do
    path = tmp_db_path("trusted_schema")
    table = "CREATE TABLE t (a CHECK (typeof(rtreecheck('t')) = 'text'))"
    assert {:ok, conn} = Xqlite.open(path, trusted_schema: true)
    assert :ok = Xqlite.execute_batch(conn, table)
    assert :ok = Xqlite.close(conn)

    assert {:error, {:cannot_execute_pragma, %{code: 11}}} = Xqlite.open(path)
    assert {:ok, conn} = Xqlite.open(path, trusted_schema: true)
    assert {:ok, %{rows: []}} = Xqlite.query(conn, "SELECT a FROM t")
    assert :ok = Xqlite.close(conn)
  end

  defp assert_view_answers(conn) do
    assert {:ok, true} = Xqlite.Pragma.get(conn, :trusted_schema)
    assert :ok = NIF.execute_batch(conn, view("v", "'v'", 1))
    assert {:ok, %{rows: [[answer]]}} = NIF.query(conn, "SELECT * FROM v", [])
    assert is_binary(answer)
  end

  defp view(name, checked, width) do
    columns = Enum.map_join(1..width, ", ", &"c#{&1}")
    literals = String.duplicate(", 0", width - 1)
    "CREATE VIEW #{name}(#{columns}) AS SELECT rtreecheck(#{checked})#{literals};"
  end
end
