defmodule Xqlite.DoubleQuotedNameLawTest do
  @moduledoc """
  A double-quoted name that is no column is an error in a query, a write and an
  index definition, never a text, and changes nothing. One that is a column
  names it in all three.
  """

  use ExUnit.Case, async: true
  use ExUnitProperties

  import Xqlite.ConnCase

  @moduletag timeout: 300_000

  for_each_opener "a name in double quotes" do
    setup %{conn: conn} do
      Xqlite.execute_batch(conn, "CREATE TABLE r (v TEXT); INSERT INTO r VALUES ('seed')")
    end

    test "the anchor: a mistyped column is an error, not a text", %{conn: conn} do
      for sql <- statements(~s|"w"|) do
        assert {:error, {:sql_input_error, %{code: 1, sql: ^sql}}} = Xqlite.query(conn, sql)
      end

      assert {:ok, %{rows: [["seed"]]}} = Xqlite.query(conn, ~s|SELECT "v" FROM r|)
    end

    property "a name is an error while no column has it, and names the column that does",
             %{conn: conn} do
      check all(name <- quoted_name(), sql <- member_of(statements(name)), max_runs: 2000) do
        assert :ok = Xqlite.begin(conn)
        assert {:error, {:sql_input_error, %{code: 1}}} = Xqlite.query(conn, sql)
        assert {:ok, %{rows: [["seed"]]}} = Xqlite.query(conn, "SELECT v FROM r")
        assert {:ok, []} = Xqlite.schema_indexes(conn, "r")

        add_column = "ALTER TABLE r ADD COLUMN #{name} DEFAULT 'other'"
        assert {:ok, _} = Xqlite.query(conn, add_column)
        assert {:ok, %{rows: rows}} = Xqlite.query(conn, sql)
        assert rows in [[], [["other"]]]
        assert :ok = Xqlite.rollback(conn)
      end
    end
  end

  defp statements(name) do
    [
      "SELECT #{name} FROM r",
      "UPDATE r SET v = #{name}",
      "INSERT INTO r(v) SELECT #{name} FROM r",
      "CREATE INDEX i ON r(#{name})",
      "CREATE INDEX i ON r(v) WHERE #{name} IS NOT NULL"
    ]
  end

  # `v` is the table's column, and the other three name its rowid.
  defp quoted_name do
    [string(:printable, min_length: 1, max_length: 12), member_of(~w(a"b ' true null seed))]
    |> one_of()
    |> filter(&(String.downcase(&1, :ascii) not in ~w(v rowid oid _rowid_)))
    |> map(&~s|"#{String.replace(&1, ~s|"|, ~s|""|)}"|)
  end
end
