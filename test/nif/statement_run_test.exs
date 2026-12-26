defmodule Xqlite.NIF.StatementRunTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  import Xqlite.ConnCase

  alias XqliteNIF, as: NIF

  @moduletag timeout: 300_000

  @count_to "WITH RECURSIVE n(x) AS (VALUES(1) UNION ALL SELECT x+1 FROM n WHERE x < :a) SELECT x FROM n"

  # Each statement with the number of its parameters. Several can break the UNIQUE rule of `v`
  # after they wrote a row; the last INSERT answers an unreadable row, and its commit fails.
  @statements [
    {"SELECT id, v, w FROM t WHERE w IS :a OR id > :b ORDER BY id", 2},
    {~s|SELECT :a AS "a b", typeof(:b), :b|, 2},
    {"SELECT id, CAST(v AS TEXT) AS cast_v FROM t ORDER BY id", 0},
    {"INSERT INTO t (v, w) VALUES (:a, :b)", 2},
    {"INSERT INTO t (v, w) SELECT w, :a FROM t RETURNING *", 1},
    {"INSERT INTO t (v, w) VALUES (:a, 1), (:b, 2) RETURNING CAST(v AS TEXT)", 2},
    {"UPDATE t SET v = :a", 1},
    {"UPDATE t SET w = :a WHERE v IS NOT :b RETURNING w", 2},
    {"DELETE FROM t WHERE w IS NOT :a", 1},
    {"INSERT INTO child VALUES (99) RETURNING CAST(x'FF' AS TEXT)", 0},
    {"CREATE TABLE IF NOT EXISTS side (x)", 0}
  ]

  for_each_opener "a statement's whole run" do
    setup %{conn: conn} = context do
      {mod, fun, args} = Xqlite.TestUtil.find_opener_mfa!(context)
      {:ok, twin} = apply(mod, fun, args)
      on_exit(fn -> NIF.close(twin) end)
      for db <- [conn, twin], do: reseed(db, "", [{"seed", 1}])
      %{twin: twin}
    end

    property "one call answers what the seven calls answer, run after run",
             %{conn: conn, twin: twin} do
      check all(
              affinity <- member_of(["", "TEXT", "INTEGER", "REAL", "BLOB"]),
              rows <- list_of(tuple({value(), value()}), max_length: 4),
              {sql, count} <- member_of(@statements),
              surplus <- frequency([{9, constant(0)}, {1, member_of([-1, 1])}]),
              keyword? <- boolean(),
              values <- list_of(value(), length: 3),
              max_rows <- member_of([1, 2, 100]),
              max_runs: 2_000
            ) do
        values = Enum.take(values, max(count + surplus, 0))
        params = if keyword?, do: Enum.zip([:a, :b, :c], values), else: values

        [stmt, twin_stmt] =
          for db <- [conn, twin] do
            reseed(db, affinity, rows)
            {:ok, stmt} = NIF.stmt_prepare(db, sql)
            stmt
          end

        for _run <- 1..2 do
          answer = NIF.stmt_run_cancellable(stmt, params, max_rows, [])
          assert answer == seven_calls(twin, twin_stmt, params, max_rows)
          if unfinished?(answer), do: assert(finish(stmt) == finish(twin_stmt))
        end

        # Nothing is bound here, so a value the last run left behind would show.
        assert NIF.stmt_multi_step(stmt, 1) == NIF.stmt_multi_step(twin_stmt, 1)
        assert NIF.stmt_finalize(stmt) == NIF.stmt_finalize(twin_stmt)
        assert NIF.query(conn, "SELECT * FROM t", []) == NIF.query(twin, "SELECT * FROM t", [])
      end
    end

    test "the anchor: one call binds, runs and counts, and leaves nothing bound",
         %{conn: conn} do
      {:ok, stmt} = NIF.stmt_prepare(conn, "INSERT INTO t (v) VALUES (:a) RETURNING v")
      {:ok, total} = NIF.total_changes(conn)

      assert {:ok, %{columns: ["v"], rows: [["x"]], done: true, changes: 1} = ran} =
               NIF.stmt_run_cancellable(stmt, ["x"], 10, [])

      assert %{total_changes_before: ^total} = ran
      assert {:ok, %{rows: [[nil]], done: true}} = NIF.stmt_multi_step(stmt, 10)
      assert :ok = NIF.stmt_finalize(stmt)
    end

    test "a run past max_rows is the caller's to end: mid-run, with parameters or without, a call is refused",
         %{conn: conn} do
      for {sql, params} <- [{@count_to, [3]}, {"VALUES (1), (2), (3)", []}] do
        {:ok, stmt} = NIF.stmt_prepare(conn, sql)
        run = fn -> NIF.stmt_run_cancellable(stmt, params, 2, []) end
        assert {:ok, %{rows: [[1], [2]], done: false, changes: 0}} = run.()
        assert {:error, :statement_mid_run} = run.()
        assert {:ok, %{rows: [[3]], done: true}} = NIF.stmt_multi_step_cancellable(stmt, 2, [])
        assert {:ok, %{rows: [[1], [2]], done: false}} = run.()
        assert :ok = NIF.stmt_finalize(stmt)
      end
    end

    test "an unfinished write counts 0, also when its trigger has moved the total",
         %{conn: conn} do
      {:ok, 3} = NIF.execute(conn, "INSERT INTO t (v) VALUES (1), (2), (3)", [])
      {:ok, total} = NIF.total_changes(conn)
      {:ok, stmt} = NIF.stmt_prepare(conn, "INSERT INTO t (v) VALUES (:a), (:b) RETURNING v")

      assert {:ok, %{done: false, changes: 0, total_changes_before: ^total}} =
               NIF.stmt_run_cancellable(stmt, ["x", "y"], 1, [])

      # The total has moved, and SQLite still keeps the count of the write before.
      {:ok, moved} = NIF.total_changes(conn)
      assert {true, {:ok, 3}} == {moved > total, NIF.changes(conn)}

      assert {:ok, %{rows: [["y"]], done: true}} =
               NIF.stmt_multi_step_cancellable(stmt, 10, [])

      assert {:ok, 2} = NIF.changes(conn)
      assert :ok = NIF.stmt_finalize(stmt)
    end

    test "a run a constraint stops leaves the statement ready for the next", %{conn: conn} do
      {:ok, stmt} = NIF.stmt_prepare(conn, "INSERT INTO t (v) VALUES (:a), (:b)")

      assert {:error, {:constraint_violation, %{kind: :constraint_unique}}} =
               NIF.stmt_run_cancellable(stmt, ["x", "seed"], 10, [])

      assert {:ok, %{rows: [], done: true, changes: 2}} =
               NIF.stmt_run_cancellable(stmt, ["x", "y"], 10, [])

      assert :ok = NIF.stmt_finalize(stmt)
      assert {:ok, %{rows: [["seed"], ["x"], ["y"]]}} = NIF.query(conn, "SELECT v FROM t", [])
    end

    test "a token fired before the call runs nothing, and the next run is whole",
         %{conn: conn} do
      {:ok, stmt} = NIF.stmt_prepare(conn, "INSERT INTO t (v) VALUES (:a)")
      {:ok, live} = NIF.create_cancel_token()
      {:ok, fired} = NIF.create_cancel_token()
      :ok = NIF.cancel_operation(fired)

      assert {:error, :operation_cancelled} =
               NIF.stmt_run_cancellable(stmt, ["x"], 10, [live, fired])

      assert {:ok, %{changes: 1}} = NIF.stmt_run_cancellable(stmt, ["y"], 10, [live])
      assert :ok = NIF.stmt_finalize(stmt)
      assert {:ok, %{rows: [["seed"], ["y"]]}} = NIF.query(conn, "SELECT v FROM t", [])
    end

    test "a token fired in the middle of a run ends it, and the next run is whole",
         %{conn: conn} do
      {:ok, stmt} = NIF.stmt_prepare(conn, "SELECT count(*) FROM (#{@count_to})")
      {:ok, token} = NIF.create_cancel_token()
      {:ok, hook} = NIF.register_progress_hook(conn, self(), 1_000, nil)
      run = &NIF.stmt_run_cancellable(stmt, [&1], 10, [&2])
      running = Task.async(fn -> run.(1_000_000_000, token) end)

      # Only a running statement sends progress.
      assert_receive {:xqlite_progress, _}, 60_000
      :ok = NIF.cancel_operation(token)
      assert {:error, :operation_cancelled} = Task.await(running, 60_000)
      :ok = NIF.unregister_progress_hook(conn, hook)
      {:ok, live} = NIF.create_cancel_token()
      assert {:ok, %{rows: [[3]], done: true}} = run.(3, live)
      assert :ok = NIF.stmt_finalize(stmt)
    end

    test "wrong arguments are refused with their structured errors", %{conn: conn} do
      {:ok, stmt} = NIF.stmt_prepare(conn, "SELECT :a")
      run = &NIF.stmt_run_cancellable(stmt, &1, &2, &3)

      for max_rows <- [0, -9_223_372_036_854_775_808] do
        assert {:error, {:invalid_batch_size, %{provided: max_rows, minimum: 1}}} ==
                 run.([1], max_rows, [])
      end

      assert {:error, {:invalid_cancel_tokens, %{}}} = run.([1], 1, [:no_token])

      assert {:error, {:invalid_parameter_count, %{provided: 2, expected: 1}}} =
               run.([1, 2], 1, [])

      assert {:error, {:invalid_parameter_name, _}} = run.([b: 1], 1, [])
      assert {:error, {:expected_list, _}} = run.(:no_list, 1, [])
      assert {:error, {:parameters_unbound, %{expected: 1}}} = NIF.stmt_step(stmt)
      assert :ok = NIF.stmt_finalize(stmt)
      assert {:error, :statement_finalized} = run.([1], 1, [])
    end
  end

  # A writer that holds the lock refuses the first step; a reader refuses the commit, after
  # the call read every row the write returns.
  for {holder, lock} <- [writer: "BEGIN IMMEDIATE", reader: "BEGIN; SELECT count(*) FROM t"] do
    test "a write that meets a #{holder} answers busy, and the same call again writes it once" do
      path = Xqlite.TestUtil.tmp_db_path("statement_run")
      {:ok, holder} = Xqlite.open(path, journal_mode: :delete)
      {:ok, conn} = Xqlite.open(path, journal_mode: :delete)
      on_exit(fn -> Enum.each([conn, holder], &NIF.close/1) end)
      :ok = NIF.execute_batch(holder, "CREATE TABLE t (v);")
      {:ok, stmt} = NIF.stmt_prepare(conn, "INSERT INTO t VALUES (:a), (:b) RETURNING v")
      run = fn -> NIF.stmt_run_cancellable(stmt, ["x", <<0xFF>>], 10, []) end
      :ok = NIF.execute_batch(holder, unquote(lock))
      assert {:error, {:database_busy, %{retry: :call}}} = run.()

      # The refused call left the statement reset, both its parameters NULL.
      :ok = NIF.execute_batch(holder, "COMMIT")
      :ok = NIF.execute_batch(conn, "BEGIN")
      assert {:ok, %{rows: [[nil], [nil]], done: true}} = NIF.stmt_multi_step(stmt, 10)
      :ok = NIF.execute_batch(conn, "ROLLBACK")

      # The lock goes once the first call inside `retry_busy/3` has been refused.
      :ok = NIF.execute_batch(holder, unquote(lock))

      assert {:ok, %{columns: ["v"], rows: [["x"], [<<0xFF>>]], done: true, changes: 2}} =
               Xqlite.retry_busy(conn, fn ->
                 answer = run.()
                 send(self(), {:answer, answer})
                 _ = NIF.execute_batch(holder, "COMMIT")
                 answer
               end)

      assert_received {:answer, {:error, {:database_busy, %{retry: :call}}}}
      assert :ok = NIF.stmt_finalize(stmt)
      assert {:ok, %{rows: [["x"], [<<0xFF>>]]}} = NIF.query(holder, "SELECT v FROM t", [])
    end
  end

  defp reseed(db, affinity, rows) do
    :ok =
      NIF.execute_batch(db, """
      PRAGMA journal_mode = MEMORY; PRAGMA synchronous = OFF;
      DROP TABLE IF EXISTS side; DROP TABLE IF EXISTS child; DROP TABLE IF EXISTS t;
      CREATE TABLE IF NOT EXISTS log (id);
      CREATE TABLE t (id INTEGER PRIMARY KEY, v #{affinity} UNIQUE, w);
      CREATE TABLE child (parent REFERENCES t (id) DEFERRABLE INITIALLY DEFERRED);
      CREATE TRIGGER noted AFTER INSERT ON t BEGIN INSERT INTO log VALUES (new.id); END;
      """)

    for {v, w} <- rows do
      {:ok, _} = NIF.execute(db, "INSERT OR IGNORE INTO t (v, w) VALUES (?1, ?2)", [v, w])
    end
  end

  defp value do
    one_of([
      member_of([nil, 0, -1, 9_223_372_036_854_775_807, -9_223_372_036_854_775_808, 1.5]),
      member_of(["", <<0>>, "a\0b", "it's \"q\"", <<0xFF, 0xFE>>, %Xqlite.Blob{bytes: ""}]),
      member_of([String.duplicate("long", 5_000), :binary.copy(<<0xFF>>, 20_000)]),
      scale(binary(), &min(&1, 32))
    ])
  end

  # The calls a caller that keeps a statement makes today, in their order. The reset answers
  # an error of its own when it ends a write whose commit fails.
  defp seven_calls(db, stmt, params, max_rows) do
    with :ok <- NIF.stmt_bind(stmt, params),
         {:ok, before} = NIF.total_changes(db),
         stepped = NIF.stmt_multi_step_cancellable(stmt, max_rows, []),
         {:ok, columns} = NIF.stmt_column_names(stmt),
         {:ok, total} = NIF.total_changes(db),
         {:ok, last} = NIF.changes(db),
         :ok <- if(unfinished?(stepped), do: :ok, else: clean(stmt)),
         {:ok, batch} <- stepped do
      changes = if unfinished?(stepped) or total == before, do: 0, else: last
      counted = %{columns: columns, changes: changes, total_changes_before: before}
      {:ok, Map.merge(batch, counted)}
    end
  end

  defp unfinished?(answer), do: match?({:ok, %{done: false}}, answer)

  defp finish(stmt) do
    case NIF.stmt_multi_step_cancellable(stmt, 1, []) do
      {:ok, %{rows: rows, done: false}} -> [rows | finish(stmt)]
      last -> [last, clean(stmt)]
    end
  end

  defp clean(stmt) do
    ended = NIF.stmt_reset(stmt)
    :ok = NIF.stmt_clear_bindings(stmt)
    ended
  end
end
