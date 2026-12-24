defmodule Xqlite.ConnectionLimitLawTest do
  @moduledoc """
  `Xqlite.get_limit/2` reads and `Xqlite.put_limit/3` sets one of SQLite's
  sixteen per-connection limits; a write answers the value now in force.

  The law: for a category and a value between 0 and 2^31-1, the value that
  takes effect is the one asked for, clamped down to the category's own
  compile-time ceiling and up to its floor — 30 for `:length`, which is the
  only category with one — and the write and the next read both answer it.
  The ceiling is SQLite's own answer to a write of 2^31-1.

  Outside that domain the write is refused rather than clamped, before the
  category is looked at, and the limit stays. An
  atom naming none of the sixteen answers
  `{:error, {:invalid_limit_category, _}}`.
  """

  use ExUnit.Case, async: true
  use ExUnitProperties

  import Bitwise
  import Xqlite.ConnCase

  alias XqliteNIF, as: NIF

  @moduletag timeout: 300_000

  @categories [
    :length,
    :sql_length,
    :column,
    :expr_depth,
    :compound_select,
    :vdbe_op,
    :function_arg,
    :attached,
    :like_pattern_length,
    :variable_number,
    :trigger_depth,
    :worker_threads,
    :parser_depth,
    :schema,
    :trigger_steps,
    :ctes
  ]

  @length_floor 30
  @highest_value 2_147_483_647

  for_each_opener "a connection limit" do
    test "the anchor: every category reads a value of its own", %{conn: conn} do
      for category <- @categories do
        assert {:ok, value} = Xqlite.get_limit(conn, category)
        assert is_integer(value)
        assert value >= 0
      end
    end

    test "the anchor: a write answers the value now in force, the floor included",
         %{conn: conn} do
      assert {:ok, 100} = Xqlite.put_limit(conn, :length, 100)
      assert {:ok, 100} = Xqlite.get_limit(conn, :length)
      assert {:ok, @length_floor} = Xqlite.put_limit(conn, :length, 0)
    end

    test "the anchor: a value outside the domain is refused before the category",
         %{conn: conn} do
      for value <- [-1, 2_147_483_648, 1 <<< 64] do
        assert {:error, {:invalid_limit_value, %{category: :page_size, value: ^value}}} =
                 Xqlite.put_limit(conn, :page_size, value)
      end

      assert {:error, {:invalid_limit_value, %{category: :page_size, value: -1}}} =
               NIF.put_limit(conn, :page_size, -1)
    end

    test "an atom naming no category is refused", %{conn: conn} do
      assert {:error, {:invalid_limit_category, :page_size}} =
               Xqlite.get_limit(conn, :page_size)

      assert {:error, {:invalid_limit_category, :page_size}} =
               Xqlite.put_limit(conn, :page_size, 1)
    end

    test "a term of the wrong kind is refused at the typed door", %{conn: conn} do
      # Through apply/3, so that the terms of the wrong kind are the test's
      # subject rather than something the compiler judges at the call site.
      assert_raise FunctionClauseError, fn -> apply(Xqlite, :get_limit, [conn, "length"]) end

      assert_raise FunctionClauseError, fn ->
        apply(Xqlite, :put_limit, [conn, :column, 1.5])
      end

      assert_raise ArgumentError, fn -> apply(NIF, :put_limit, [conn, :length, 1.5]) end
      assert_raise ArgumentError, fn -> apply(NIF, :put_limit, [conn, :length, 1 <<< 64]) end
    end

    test "past :schema a CREATE and then every table read fail, until it is raised",
         %{conn: conn} do
      assert {:ok, _} = Xqlite.execute(conn, "CREATE TABLE kept (x)")
      assert {:ok, 1} = Xqlite.put_limit(conn, :schema, 1)

      for sql <- ["CREATE TABLE extra (x)", "SELECT x FROM kept"] do
        assert {:error, {:sqlite_failure, %{code: 4, extended_code: 4}}} =
                 Xqlite.execute(conn, sql)
      end

      assert {:ok, 0} = Xqlite.put_limit(conn, :schema, 0)

      assert {:error, {:sqlite_failure, %{code: 1, extended_code: 1}}} =
               Xqlite.execute(conn, "SELECT x FROM kept")

      # sqlite_schema counts itself, so two tables make three objects.
      assert {:ok, 3} = Xqlite.put_limit(conn, :schema, 3)
      assert {:ok, _} = Xqlite.execute(conn, "SELECT x FROM kept")
      assert {:ok, _} = Xqlite.execute(conn, "CREATE TABLE extra (x)")
    end

    test "a COMMIT stores the CREATE TRIGGER that :schema stopped, and no other CREATE",
         %{conn: conn} do
      assert {:ok, _} = Xqlite.execute(conn, "CREATE TABLE a (x)")
      others = ["TABLE extra (x)", "INDEX extra ON a (x)", "VIEW extra AS SELECT 1"]
      trigger = "TRIGGER extra AFTER INSERT ON a BEGIN SELECT 1; END"
      cases = for(other <- others, do: {other, :commit, 0})

      for {sql, ending, stored} <- cases ++ [{trigger, :rollback, 0}, {trigger, :commit, 1}] do
        assert {:ok, 2} = Xqlite.put_limit(conn, :schema, 2)
        assert :ok = Xqlite.begin(conn)

        assert {:error, {:sqlite_failure, %{code: 4, extended_code: 4}}} =
                 Xqlite.execute(conn, "CREATE " <> sql)

        assert :ok = apply(Xqlite, ending, [conn])
        assert {:ok, 9} = Xqlite.put_limit(conn, :schema, 9)
        count = "SELECT count(*) FROM sqlite_schema WHERE name = 'extra'"
        assert {:ok, %{rows: [[^stored]]}} = Xqlite.query(conn, count)
      end
    end

    test "past :trigger_steps a CREATE TRIGGER fails, and so does reading a stored one",
         %{conn: conn} do
      trigger = "CREATE TRIGGER two AFTER INSERT ON t BEGIN SELECT 1; SELECT 2; END"
      assert {:ok, _} = Xqlite.execute(conn, "CREATE TABLE t (x)")
      assert {:ok, 1} = Xqlite.put_limit(conn, :trigger_steps, 1)

      assert {:error, {:sqlite_failure, %{code: 1, extended_code: 1}}} =
               Xqlite.execute(conn, trigger)

      assert {:ok, 2} = Xqlite.put_limit(conn, :trigger_steps, 2)
      assert {:ok, _} = Xqlite.execute(conn, trigger)

      assert {:ok, 1} = Xqlite.put_limit(conn, :trigger_steps, 1)
      assert :ok = NIF.execute_batch(conn, "PRAGMA writable_schema = RESET")

      assert {:error, {:sqlite_failure, %{code: 11, extended_code: 11}}} =
               Xqlite.execute(conn, "SELECT x FROM t")

      assert {:ok, 2} = Xqlite.put_limit(conn, :trigger_steps, 2)
      assert {:ok, _} = Xqlite.execute(conn, "SELECT x FROM t")
    end

    test "at :ctes a statement that reads a CTE fails, and 0 turns the check off",
         %{conn: conn} do
      sql = "WITH a AS (SELECT 1 AS x) SELECT x FROM a"
      assert {:ok, 1} = Xqlite.put_limit(conn, :ctes, 1)

      assert {:error, {:sqlite_failure, %{code: 1, extended_code: 1}}} =
               Xqlite.query(conn, sql)

      for limit <- [2, 0] do
        assert {:ok, ^limit} = Xqlite.put_limit(conn, :ctes, limit)
        assert {:ok, %{rows: [[1]]}} = Xqlite.query(conn, sql)
      end
    end

    property "a write answers the value SQLite keeps, and the next read agrees",
             %{conn: conn} do
      check all(
              category <- member_of(@categories),
              drawn <- one_of([integer(0..64), integer(0..@highest_value)]),
              offset <- frequency([{2, constant(nil)}, {1, member_of([-1, 0, 1])}]),
              max_runs: 2000
            ) do
        assert {:ok, ceiling} = Xqlite.put_limit(conn, category, @highest_value)
        value = if offset, do: (ceiling + offset) |> max(0) |> min(@highest_value), else: drawn
        kept = value |> min(ceiling) |> max(floor_for(category))

        assert {:ok, ^kept} = Xqlite.put_limit(conn, category, value)
        assert {:ok, ^kept} = Xqlite.get_limit(conn, category)
      end
    end

    property "a value outside 0..2^31-1 is refused and the limit stays", %{conn: conn} do
      check all(
              category <- member_of(@categories),
              value <- refused_value(),
              max_runs: 2000
            ) do
        assert {:ok, before} = Xqlite.get_limit(conn, category)

        assert {:error, {:invalid_limit_value, %{category: ^category, value: ^value}}} =
                 Xqlite.put_limit(conn, category, value)

        assert {:ok, ^before} = Xqlite.get_limit(conn, category)
      end
    end
  end

  defp refused_value do
    one_of([
      integer(-(1 <<< 70)..-1),
      integer((@highest_value + 1)..((1 <<< 63) - 1)),
      integer((1 <<< 63)..(1 <<< 70))
    ])
  end

  defp floor_for(:length), do: @length_floor
  defp floor_for(_category), do: 0
end
