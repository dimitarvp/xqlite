defmodule Xqlite.DeepSqlLimitLawTest do
  @moduledoc """
  SQLite runs SQL with recursive C code on a VM thread's small stack, and SQL deep enough
  ends the VM. So every connection opens with four of SQLite's limits lowered.

  The laws: a shape past its limit, at any size, answers SQLite's own error and the
  connection answers the next query; up to the limit the shape works. The open option
  `:limits` sets and refuses what `Xqlite.put_limit/3` does.

  Where the first law breaks, this file's VM ends and no test reports.
  """

  use ExUnit.Case, async: true
  use ExUnitProperties

  import Xqlite.ConnCase
  import Xqlite.TestUtil, only: [tmp_db_path: 1]

  alias XqliteNIF, as: NIF

  @moduletag timeout: 300_000

  @defaults %{
    expr_depth: 200,
    compound_select: 120,
    trigger_depth: 100,
    like_pattern_length: 2000
  }

  # Each shape with the largest size that works and a size well past the one that,
  # at SQLite's own limits, ends the VM.
  @shapes [
    compound_select: {120, 700},
    added_terms: {200, 1000},
    nested_calls: {199, 900},
    or_conditions: {199, 1800},
    generated_columns: {200, 460},
    linked_triggers: {100, 300},
    like_pattern: {1000, 6800}
  ]

  for_each_opener "deep SQL" do
    setup %{conn: conn} do
      links =
        Enum.map_join(1..300, fn n ->
          "CREATE TABLE link_#{n} (x); CREATE TRIGGER fire_#{n} AFTER INSERT ON link_#{n} " <>
            "BEGIN INSERT INTO link_#{n - 1} VALUES (1); END;"
        end)

      one =
        "CREATE TABLE one (x INTEGER); INSERT INTO one VALUES (1); CREATE TABLE link_0 (x);"

      assert :ok = Xqlite.execute_batch(conn, "BEGIN; #{one} #{links} COMMIT;")
    end

    test "the anchor: a shape works at its limit and answers an error one past it",
         %{conn: conn} do
      for {shape, {most, _high}} <- @shapes do
        assert {:ok, _} = run(conn, shape, most)
        assert {:error, {:sqlite_failure, %{code: 1}}} = run(conn, shape, most + 1)
      end
    end

    test "the anchor: JSON is read 1000 levels deep and no deeper", %{conn: conn} do
      for {levels, valid} <- [{1000, 1}, {1001, 0}] do
        json = String.duplicate("[", levels) <> String.duplicate("]", levels)
        assert {:ok, %{rows: [[^valid]]}} = Xqlite.query(conn, "SELECT json_valid(?1)", [json])
      end
    end

    property "a shape past its limit answers an error and the connection lives",
             %{conn: conn} do
      check all(
              {shape, {most, high}} <- member_of(@shapes),
              size <- integer((most + 1)..high),
              max_runs: 2000
            ) do
        assert {:error, {:sqlite_failure, %{code: 1}}} = run(conn, shape, size)
        assert {:ok, %{rows: [[1]]}} = Xqlite.query(conn, "SELECT x FROM one")
      end
    end

    property "a shape up to its limit works", %{conn: conn} do
      check all(
              {shape, {most, _high}} <- member_of(@shapes),
              size <- integer(1..most),
              max_runs: 2000
            ) do
        assert {:ok, _} = run(conn, shape, size)
      end
    end
  end

  describe "the limits of an open" do
    test "the anchor: every opener answers a connection with the four limits lowered" do
      path = tmp_db_path("lowered_limits")

      for {opener, args, raw_args} <- [
            {:open, [path], [path]},
            {:open_readonly, [path], [path]},
            {:open_in_memory, [], [":memory:"]},
            {:open_in_memory_readonly, [], [":memory:"]},
            {:open_temporary, [], []}
          ],
          {module, args} <- [{Xqlite, args}, {NIF, raw_args}] do
        assert {:ok, conn} = apply(module, opener, args)
        assert in_force(conn) == @defaults
        assert :ok = NIF.close(conn)
      end
    end

    property "an open with :limits has the values given and the defaults for the rest" do
      check all(limits <- given_limits(), max_runs: 2000) do
        assert {:ok, conn} = Xqlite.open_in_memory(limits: Map.to_list(limits))
        assert in_force(conn) == Map.merge(@defaults, limits)
        assert :ok = NIF.close(conn)
      end
    end

    property "an entry put_limit/3 refuses gets its answer and opens nothing" do
      path = tmp_db_path("refused_limits")
      {:ok, conn} = Xqlite.open_in_memory()
      number = one_of([integer(-9..-1), integer((2 ** 31)..(2 ** 70))])
      refused = one_of([constant({:page_size, 1}), {member_of(Map.keys(@defaults)), number}])

      check all(limits <- given_limits(), {category, value} <- refused, max_runs: 2000) do
        assert {:error, _} = answer = Xqlite.put_limit(conn, category, value)
        others = limits |> Map.delete(category) |> Map.to_list()
        assert answer == Xqlite.open(path, limits: others ++ [{category, value}])
        refute File.exists?(path)
      end

      assert :ok = NIF.close(conn)
    end

    test "the anchor: a file with a deeper stored definition opens with the limit raised" do
      path = tmp_db_path("deep_definition")
      raised = [journal_mode: :delete, limits: [expr_depth: 400]]
      {:ok, conn} = Xqlite.open(path, raised)
      table = "CREATE TABLE deep (x CHECK (#{joined(300, "x > 0", " OR ")}))"
      {:ok, _} = Xqlite.execute(conn, table)
      {:ok, image} = Xqlite.serialize(conn)
      :ok = NIF.close(conn)

      assert {:error, {:cannot_execute_pragma, %{code: 11}}} = Xqlite.open(path)
      assert {:ok, conn} = Xqlite.open(path, raised)
      assert {:ok, _} = Xqlite.execute(conn, "INSERT INTO deep VALUES (1)")
      assert :ok = NIF.close(conn)

      assert {:ok, conn} = Xqlite.open_in_memory()
      assert {:error, {:invalid_image, %{code: 11}}} = Xqlite.deserialize(conn, image)
      assert {:error, {:sqlite_failure, %{code: 11}}} = Xqlite.restore(conn, path)
      assert :ok = NIF.close(conn)

      assert {:ok, conn} = Xqlite.open_in_memory(raised)
      assert :ok = Xqlite.deserialize(conn, image)
      assert {:ok, %{rows: []}} = Xqlite.query(conn, "SELECT x FROM deep")
      assert :ok = Xqlite.restore(conn, path)
      assert {:ok, %{rows: [[1]]}} = Xqlite.query(conn, "SELECT x FROM deep")
      assert :ok = NIF.close(conn)
    end

    test "the anchor: a DELETE cascades past 100 levels of rows with the limit raised" do
      tree = """
      CREATE TABLE node (id INTEGER PRIMARY KEY, up REFERENCES node ON DELETE CASCADE);
      WITH RECURSIVE n(i) AS (SELECT 0 UNION ALL SELECT i + 1 FROM n WHERE i < 150)
      INSERT INTO node SELECT i, nullif(i, 0) - 1 FROM n;
      """

      [refused, deleted] =
        for limits <- [[], [trigger_depth: 200]] do
          {:ok, conn} = Xqlite.open_in_memory(limits: limits)
          assert :ok = Xqlite.execute_batch(conn, tree)
          answer = Xqlite.execute(conn, "DELETE FROM node WHERE id = 0")
          {:ok, %{rows: [[left]]}} = Xqlite.query(conn, "SELECT count(*) FROM node")
          assert :ok = NIF.close(conn)
          {answer, left}
        end

      assert {{:error, {:sqlite_failure, %{code: 1}}}, 151} = refused
      assert {{:ok, _}, 0} = deleted
    end
  end

  # Up to SQLite's compile-time ceiling of each category, where it keeps a value as given.
  # At an `:expr_depth` of 0 SQLite cannot read any schema, so no open can end.
  defp given_limits do
    optional_map(%{
      expr_depth: integer(1..1000),
      compound_select: integer(0..500),
      trigger_depth: integer(0..1000),
      like_pattern_length: integer(0..50_000)
    })
  end

  defp in_force(conn) do
    Map.new(@defaults, fn {category, _value} ->
      {:ok, value} = Xqlite.get_limit(conn, category)
      {category, value}
    end)
  end

  defp run(conn, :generated_columns, n) do
    columns = Enum.map_join(1..n, fn i -> ", c#{i} AS (c#{i - 1} + 1)" end)

    with {:ok, _} <- Xqlite.execute(conn, "CREATE TABLE chained (c0 INTEGER#{columns})"),
         {:ok, _} <- Xqlite.query(conn, "SELECT c#{n} FROM chained"),
         do: Xqlite.execute(conn, "DROP TABLE chained")
  end

  defp run(conn, :like_pattern, n) do
    params = [String.duplicate("a", n), String.duplicate("%a", n)]
    Xqlite.query(conn, "SELECT ?1 LIKE ?2", params)
  end

  defp run(conn, shape, n), do: Xqlite.query(conn, sql(shape, n))

  defp sql(:compound_select, n), do: joined(n, "SELECT x FROM one", " UNION ALL ")
  defp sql(:added_terms, n), do: "SELECT #{joined(n, "x", " + ")} FROM one"
  defp sql(:or_conditions, n), do: "SELECT x FROM one WHERE " <> joined(n, "x = 1", " OR ")
  defp sql(:linked_triggers, n), do: "INSERT INTO link_#{n} VALUES (1)"

  defp sql(:nested_calls, n),
    do: "SELECT #{String.duplicate("abs(", n)}x#{String.duplicate(")", n)} FROM one"

  defp joined(n, term, joiner), do: term |> List.duplicate(n) |> Enum.join(joiner)
end
