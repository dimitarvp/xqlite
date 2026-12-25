defmodule Xqlite.NIF.DeepSqlLawTest do
  @moduledoc """
  A statement that SQLite's limits accept answers its rows, a deeper one answers SQLite's
  error, and the connection answers the next query. A regression ends the VM.
  """

  use ExUnit.Case, async: true
  use ExUnitProperties

  import Xqlite.ConnCase

  alias XqliteNIF, as: NIF

  @moduletag timeout: 300_000

  @ways [:query, :step, :stream]

  @repeated_parts %{
    added_terms: {"", " + 1", ""},
    or_terms: {"", " OR x", ""},
    in_lists: {"", " IN (1, 2)", ""},
    betweens: {"(5 BETWEEN ", " AND 9)", ""},
    nested_calls: {"abs(", ")", ""},
    nested_cases: {"CASE WHEN x = 0 THEN 1 ELSE ", " END", ""},
    nested_iifs: {"iif(", ", 1, 2)", ""},
    union: {"", "", " UNION SELECT 1"},
    union_all: {"", "", " UNION ALL SELECT 1"},
    except: {"", "", " EXCEPT SELECT 2"},
    union_all_and_in_lists: {"", " IN (1, 2)", " UNION ALL SELECT 1"}
  }

  @table "CREATE TABLE level_0 (x INTEGER); INSERT INTO level_0 VALUES (1);"

  for_each_opener "deep SQL" do
    setup %{conn: conn} do
      assert :ok = NIF.execute_batch(conn, @table)
      {:ok, limits: limits(conn)}
    end

    test "the anchor: the longest chain of BETWEEN in its lower bound answers its row",
         %{conn: conn, limits: limits} do
      longest = largest_sizes(limits)[:betweens]
      for way <- @ways, do: assert_answer(conn, way, single(:betweens, longest), true)
    end

    property "a shape answers its rows up to its limit and an error past it",
             %{conn: conn, limits: limits} do
      check all(
              {shape, largest} <- limits |> largest_sizes() |> member_of(),
              past = largest + 1,
              size <-
                one_of([
                  integer(1..largest),
                  integer(largest..past),
                  integer(past..(largest * 10))
                ]),
              way <- member_of(@ways),
              max_runs: 2000
            ) do
        assert_answer(conn, way, single(shape, size), size <= largest)
      end
    end

    property "shapes nested in each other answer their rows up to both limits and an error past one",
             %{conn: conn, limits: limits} do
      check all(
              {shapes, {most_levels, most_length}} <-
                limits |> largest_nestings() |> member_of(),
              {levels, length} <- levels_and_length(limits),
              way <- member_of(@ways),
              max_runs: 2000
            ) do
        accepted? = levels <= most_levels and length <= most_length
        assert_answer(conn, way, nested(shapes, {levels, length}), accepted?)
      end
    end
  end

  # Outside the loop over the openers: the stack a statement needs does not depend on the opener.
  test "the anchor: the deepest nesting of the longest BETWEEN chains answers its row" do
    assert {:ok, conn} = NIF.open_in_memory(":memory:")
    assert :ok = NIF.execute_batch(conn, @table)
    shapes = {:betweens, :subqueries}

    assert {^shapes, deepest} =
             conn |> limits() |> largest_nestings() |> List.keyfind(shapes, 0)

    assert_answer(conn, :query, nested(shapes, deepest), true)
    assert :ok = NIF.close(conn)
  end

  defp limits(conn) do
    Map.new(
      [:expr_depth, :compound_select, :trigger_depth, :like_pattern_length],
      fn category ->
        assert {:ok, limit} = NIF.get_limit(conn, category)
        {category, limit}
      end
    )
  end

  defp largest_sizes(%{expr_depth: depth, compound_select: selects} = limits) do
    [
      union_all: selects,
      except: selects,
      added_terms: depth - 1,
      or_terms: depth - 1,
      or_conditions: depth - 2,
      in_lists: depth - 1,
      betweens: depth - 1,
      nested_calls: depth - 1,
      nested_cases: depth - 2,
      union_views: depth - 1,
      generated_columns: depth,
      linked_triggers: limits.trigger_depth,
      cascading_keys: limits.trigger_depth,
      like_pattern: div(limits.like_pattern_length, 2),
      glob_pattern: div(limits.like_pattern_length, 2)
    ]
  end

  defp largest_nestings(%{expr_depth: depth, compound_select: selects}) do
    [
      {{:betweens, :subqueries}, {depth - 1, depth - 2}},
      {{:nested_iifs, :subqueries}, {depth - 1, depth - 2}},
      {{:in_lists, :subqueries}, {depth - 1, depth - 2}},
      {{:added_terms, :subqueries}, {depth - 1, depth - 2}},
      {{:added_terms, :views}, {depth - 1, depth - 2}},
      {{:added_terms, :ctes}, {depth - 1, depth - 2}},
      {{:added_terms, :generated_columns}, {depth, depth - 1}},
      {{:union_all, :subqueries}, {depth - 1, selects}},
      {{:union_all, :ctes}, {depth - 1, selects}},
      {{:except, :subqueries}, {depth - 1, selects}},
      {{:except, :ctes}, {depth - 1, selects}},
      {{:union_all_and_in_lists, :subqueries}, {depth - 1, min(selects, depth - 2)}}
    ]
  end

  # The time to compile grows with both, so their product is bounded.
  defp levels_and_length(%{expr_depth: depth}) do
    gen all(
          one <- integer(1..(depth + 50)),
          other <- integer(1..div(1000, one)),
          pair <- member_of([{one, other}, {other, one}])
        ) do
      pair
    end
  end

  defp assert_answer(conn, way, {setup, sql, params, rows}, accepted?) do
    assert :ok = NIF.begin(conn, :deferred)
    answer = with :ok <- NIF.execute_batch(conn, setup), do: answer(way, conn, sql, params)
    assert :ok = NIF.rollback(conn)
    assert {:ok, %{rows: [[1]]}} = NIF.query(conn, "SELECT x FROM level_0", [])

    case accepted? do
      true -> assert answer == {:ok, rows}
      false -> assert {:error, {:sqlite_failure, %{code: 1}}} = answer
    end
  end

  defp answer(:query, conn, sql, params) do
    with {:ok, %{rows: rows}} <- NIF.query(conn, sql, params), do: {:ok, rows}
  end

  defp answer(:step, conn, sql, params) do
    with {:ok, stmt} <- NIF.stmt_prepare(conn, sql) do
      answer = with :ok <- NIF.stmt_bind(stmt, params), do: step_to_the_end(stmt, [])
      assert :ok = NIF.stmt_finalize(stmt)
      answer
    end
  end

  defp answer(:stream, conn, sql, params) do
    with {:ok, stream} <- NIF.stream_open(conn, sql, params) do
      answer = with {:ok, %{rows: rows}} <- NIF.stream_fetch(stream, 1000), do: {:ok, rows}
      assert :ok = NIF.stream_close(stream)
      answer
    end
  end

  defp step_to_the_end(stmt, rows) do
    case NIF.stmt_step(stmt) do
      {:row, row} -> step_to_the_end(stmt, [row | rows])
      :done -> {:ok, Enum.reverse(rows)}
      error -> error
    end
  end

  defp single(:or_conditions, size) do
    where = "x = 1" <> String.duplicate(" OR x = 1", size)
    {"", "SELECT x FROM level_0 WHERE " <> where, [], [[1]]}
  end

  defp single(:union_views, size), do: nested({:union, :views}, {size, 2})

  defp single(:generated_columns, size),
    do: nested({:added_terms, :generated_columns}, {size, 1})

  defp single(:linked_triggers, size) do
    links =
      Enum.map_join(1..size, fn n ->
        "CREATE TABLE link_#{n} (x); CREATE TRIGGER fire_#{n} AFTER INSERT ON link_#{n} " <>
          "BEGIN INSERT INTO link_#{n - 1} VALUES (new.x); END;"
      end)

    insert = "INSERT INTO link_#{size} VALUES (1) RETURNING x"
    {"CREATE TABLE link_0 (x);" <> links, insert, [], [[1]]}
  end

  defp single(:cascading_keys, size) do
    keys =
      Enum.map_join(1..size, fn n ->
        "CREATE TABLE key_#{n} (x PRIMARY KEY REFERENCES key_#{n - 1} ON DELETE CASCADE);" <>
          "INSERT INTO key_#{n} VALUES (1);"
      end)

    first = "CREATE TABLE key_0 (x PRIMARY KEY); INSERT INTO key_0 VALUES (1);"
    {first <> keys, "DELETE FROM key_0 RETURNING x", [], [[1]]}
  end

  defp single(:like_pattern, size) do
    params = [String.duplicate("a", size), String.duplicate("%a", size)]
    {"", "SELECT ?1 LIKE ?2", params, [[1]]}
  end

  defp single(:glob_pattern, size) do
    params = [String.duplicate("a", size), String.duplicate("*a", size)]
    {"", "SELECT ?1 GLOB ?2", params, [[1]]}
  end

  defp single(shape, size), do: {"", level(shape, size, "level_0"), [], rows(shape, 1, size)}

  defp nested({shape, :subqueries}, {levels, length}) do
    from =
      Enum.reduce(1..levels, "level_0", fn _, from -> "(#{level(shape, length, from)})" end)

    {"", "SELECT x FROM " <> from, [], rows(shape, levels, length)}
  end

  defp nested({shape, :ctes}, {levels, length}) do
    ctes =
      Enum.map_join(1..levels, ", ", fn n ->
        "level_#{n} AS (#{level(shape, length, "level_#{n - 1}")})"
      end)

    {"", "WITH #{ctes} SELECT x FROM level_#{levels}", [], rows(shape, levels, length)}
  end

  defp nested({shape, :views}, {levels, length}) do
    views =
      Enum.map_join(1..levels, fn n ->
        "CREATE VIEW level_#{n} AS #{level(shape, length, "level_#{n - 1}")};"
      end)

    {views, "SELECT x FROM level_#{levels}", [], rows(shape, levels, length)}
  end

  defp nested({:added_terms, :generated_columns}, {levels, length}) do
    terms = String.duplicate(" + 1", length)
    columns = Enum.map_join(1..levels, fn n -> ", c#{n} AS (c#{n - 1}#{terms})" end)
    table = "CREATE TABLE chained (c0#{columns}); INSERT INTO chained VALUES (1);"
    {table, "SELECT c#{levels} FROM chained", [], rows(:added_terms, levels, length)}
  end

  defp level(shape, length, from) do
    {before, behind, arm} = @repeated_parts[shape]
    term = String.duplicate(before, length) <> "x" <> String.duplicate(behind, length)
    "SELECT #{term} AS x FROM #{from}" <> String.duplicate(arm, length - 1)
  end

  defp rows(:added_terms, levels, length), do: [[levels * length + 1]]

  defp rows(shape, levels, length) when shape in [:union_all, :union_all_and_in_lists],
    do: List.duplicate([1], levels * (length - 1) + 1)

  defp rows(_shape, _levels, _length), do: [[1]]
end
