defmodule Xqlite.NIF.ExplainAnalyzeTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  import Xqlite.TestUtil, only: [connection_openers: 0, find_opener_mfa!: 1]

  alias XqliteNIF, as: NIF

  # All but the first open a table again after their first row.
  @streamed [
    "SELECT id FROM t",
    "SELECT id FROM t UNION ALL SELECT id FROM t",
    "SELECT id, (SELECT count(*) FROM t AS u WHERE u.id > t.id) FROM t",
    "WITH RECURSIVE r(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM r JOIN t ON id = n) SELECT n FROM r"
  ]

  defp fetches(stream, times), do: for(_ <- 1..times//1, do: NIF.stream_fetch(stream, 1))

  # SQLite writes `Explain` instructions into a program only while it collects statistics.
  defp collecting?(conn) do
    {:ok, %{rows: rows}} = NIF.query(conn, "EXPLAIN SELECT * FROM sqlite_schema", [])
    Enum.any?(rows, &match?([_address, "Explain" | _], &1))
  end

  defp setup_t(conn) do
    :ok =
      NIF.execute_batch(conn, """
      CREATE TABLE t(id INTEGER PRIMARY KEY, name TEXT);
      INSERT INTO t(name) VALUES ('a'), ('b'), ('c');
      CREATE INDEX t_name_idx ON t(name);
      """)

    conn
  end

  for {type_tag, prefix, _opener_mfa_ignored_here} <- connection_openers() do
    describe "using #{prefix}" do
      @describetag type_tag

      setup context do
        {mod, fun, args} = find_opener_mfa!(context)
        assert {:ok, conn} = apply(mod, fun, args)
        on_exit(fn -> NIF.close(conn) end)
        {:ok, conn: conn}
      end

      test "shape: returns all expected top-level keys", %{conn: conn} do
        setup_t(conn)

        assert {:ok, report} = NIF.explain_analyze(conn, "SELECT * FROM t", [])

        assert Map.has_key?(report, :wall_time_ns)
        assert Map.has_key?(report, :rows_produced)
        assert Map.has_key?(report, :stmt_counters)
        assert Map.has_key?(report, :scans)
        assert Map.has_key?(report, :query_plan)
      end

      test "counts rows produced by a plain SELECT", %{conn: conn} do
        setup_t(conn)

        assert {:ok, report} = NIF.explain_analyze(conn, "SELECT * FROM t", [])
        assert report.rows_produced == 3
      end

      test "filters with a bound parameter", %{conn: conn} do
        setup_t(conn)

        assert {:ok, report} =
                 NIF.explain_analyze(conn, "SELECT name FROM t WHERE name = ?", ["b"])

        assert report.rows_produced == 1
      end

      test "wall time is non-negative and reasonable for a trivial query", %{conn: conn} do
        setup_t(conn)

        assert {:ok, report} = NIF.explain_analyze(conn, "SELECT 1", [])
        assert is_integer(report.wall_time_ns)
        assert report.wall_time_ns >= 0
        # A literal SELECT should finish well under 100ms on any sane host.
        assert report.wall_time_ns < 100_000_000
      end

      test "query_plan entries have (id, parent, detail)", %{conn: conn} do
        setup_t(conn)

        assert {:ok, report} = NIF.explain_analyze(conn, "SELECT * FROM t", [])
        assert is_list(report.query_plan)
        assert length(report.query_plan) >= 1

        for row <- report.query_plan do
          assert Map.has_key?(row, :id)
          assert Map.has_key?(row, :parent)
          assert Map.has_key?(row, :detail)
          assert is_binary(row.detail)
        end
      end

      test "scans list is populated for a query with a plan", %{conn: conn} do
        setup_t(conn)

        assert {:ok, report} = NIF.explain_analyze(conn, "SELECT * FROM t", [])
        assert is_list(report.scans)
        assert length(report.scans) >= 1

        [first | _] = report.scans
        assert Map.has_key?(first, :loops)
        assert Map.has_key?(first, :rows_visited)
        assert Map.has_key?(first, :estimated_rows)
        assert Map.has_key?(first, :name)
        assert Map.has_key?(first, :explain)
        assert Map.has_key?(first, :selectid)
        assert Map.has_key?(first, :parentid)
      end

      test "indexed lookup picks the index (SEARCH, not SCAN)", %{conn: conn} do
        setup_t(conn)

        assert {:ok, report} =
                 NIF.explain_analyze(conn, "SELECT id FROM t WHERE name = ?", ["b"])

        joined = report.query_plan |> Enum.map_join(" | ", & &1.detail)
        assert joined =~ "SEARCH"
        assert joined =~ "t_name_idx"
      end

      test "unindexed query emits fullscan_step counts", %{conn: conn} do
        setup_t(conn)

        assert {:ok, report} =
                 NIF.explain_analyze(conn, "SELECT id FROM t WHERE id + 1 = 2", [])

        assert report.stmt_counters.fullscan_step > 0
      end

      test "reports wall time for COUNT queries", %{conn: conn} do
        setup_t(conn)

        assert {:ok, report} = NIF.explain_analyze(conn, "SELECT COUNT(*) FROM t", [])
        assert report.rows_produced == 1
        assert report.stmt_counters.vm_step > 0
      end

      test "statement counters describe the real run only", %{conn: conn} do
        setup_t(conn)

        assert {:ok, report} = NIF.explain_analyze(conn, "SELECT * FROM t", [])
        assert report.stmt_counters.run == 1
        assert report.stmt_counters.reprepare == 0
      end

      test "the query plan comes from the SQL as written, leading semicolon and all",
           %{conn: conn} do
        setup_t(conn)

        assert {:ok, report} = NIF.explain_analyze(conn, "; SELECT * FROM t", [])
        assert report.rows_produced == 3
        assert length(report.query_plan) >= 1
      end

      test "errors bubble up like a normal query error for bad SQL", %{conn: conn} do
        assert {:error, _} = NIF.explain_analyze(conn, "SELECT * FROM does_not_exist", [])
      end

      test "reports a syntax error with the offending SQL and byte offset", %{conn: conn} do
        assert {:error, {:sql_input_error, %{code: 1, sql: "SELCT 1", offset: 0}}} =
                 NIF.explain_analyze(conn, "SELCT 1", [])
      end

      test "classifies rejected SQL exactly like query/3 does", %{conn: conn} do
        for sql <- [
              "SELCT 1",
              "SELECT * FROM no_such_table_xyz",
              "SELECT nope FROM sqlite_master"
            ] do
          assert {:error, query_reason} = NIF.query(conn, sql, [])
          assert {:error, ^query_reason} = NIF.explain_analyze(conn, sql, [])
        end
      end

      test "DML without RETURNING reports rows_produced: 0", %{conn: conn} do
        setup_t(conn)

        assert {:ok, report} =
                 NIF.explain_analyze(conn, "INSERT INTO t(name) VALUES ('d')", [])

        assert report.rows_produced == 0
      end

      test "SQL that holds no statement is refused, not reported as empty", %{conn: conn} do
        assert {:error, :no_statement} = NIF.explain_analyze(conn, "   ", [])
      end

      # Profiling runs the statement for real, so a parameter list of the
      # wrong length used to write NULLs through it. The stored rows are the
      # oracle: nothing ran.
      test "a positional parameter list of the wrong length is refused", %{conn: conn} do
        setup_t(conn)
        sql = "UPDATE t SET name = ?2 WHERE id = ?1"

        assert {:error, {:invalid_parameter_count, %{expected: 2, provided: 1}}} =
                 NIF.explain_analyze(conn, sql, [1])

        assert {:error, {:invalid_parameter_count, %{expected: 2, provided: 3}}} =
                 NIF.explain_analyze(conn, sql, [1, "x", "y"])

        for params <- [[], nil] do
          assert {:error, {:invalid_parameter_count, %{expected: 2, provided: 0}}} =
                   NIF.explain_analyze(conn, sql, params)

          assert {:error, {:invalid_parameter_count, %{expected: 2, provided: 0}}} =
                   Xqlite.explain_analyze(conn, sql, params)
        end

        assert {:ok, %{rows: [["a"], ["b"], ["c"]]}} =
                 NIF.query(conn, "SELECT name FROM t ORDER BY id", [])
      end

      test "the anchor: it runs beside a prepared statement and an open blob, not beside the statement mid-run",
           %{conn: conn} do
        setup_t(conn)
        {:ok, stmt} = NIF.stmt_prepare(conn, "SELECT 0 UNION ALL SELECT id FROM t WHERE id>?")
        :ok = NIF.stmt_bind(stmt, [1])
        {:ok, blob} = NIF.blob_open(conn, "main", "t", "name", 2, true)
        assert {:ok, %{scans: [_]}} = NIF.explain_analyze(conn, "SELECT * FROM t", [])
        assert {:row, [0]} = NIF.stmt_step(stmt)
        assert {:error, :statement_mid_run} = Xqlite.explain_analyze(conn, "SELECT 1")
        assert {:ok, %{rows: [[2], [3]], done: true}} = NIF.stmt_multi_step(stmt, 10)
        assert {:ok, "b"} = NIF.blob_read(blob, 0, 1)
        assert [:ok, :ok] = [NIF.blob_close(blob), NIF.stmt_finalize(stmt)]
      end

      property "it answers :statement_mid_run exactly beside a stream mid-run, and every stream ends whole",
               %{conn: conn} do
        setup_t(conn)

        check all(
                streams <- list_of({member_of(@streamed), integer(0..7)}, max_length: 3),
                max_runs: 2_000
              ) do
          running =
            for {sql, count} <- streams do
              {:ok, %{rows: rows}} = NIF.query(conn, sql, [])
              {:ok, stream} = NIF.stream_open(conn, sql, [])
              {stream, count, fetches(stream, count), rows}
            end

          answer = NIF.explain_analyze(conn, "SELECT * FROM t", [])

          case Enum.any?(running, fn {_, count, _, rows} -> count in 1..length(rows) end) do
            true -> assert answer == {:error, :statement_mid_run}
            false -> assert {:ok, %{scans: [%{loops: 1, rows_visited: 3}]}} = answer
          end

          for {stream, count, first, rows} <- running do
            {read, ends} = Enum.split(first ++ fetches(stream, 8 - count), length(rows))
            assert read == for(row <- rows, do: {:ok, %{rows: [row]}})
            assert [:ok, :done] = [NIF.stream_close(stream) | Enum.uniq(ends)]
          end
        end
      end
    end
  end

  test "no opener's connection collects statistics, before or after explain_analyze" do
    path = Xqlite.TestUtil.tmp_db_path("statistics")
    on_disk = [open: [path], open_readonly: [path], open_temporary: []]
    in_memory = [open_in_memory: [":memory:"], open_in_memory_readonly: [":memory:"]]

    for {opener, args} <- on_disk ++ in_memory do
      {:ok, conn} = apply(NIF, opener, args)
      refute collecting?(conn)
      # Answered, then refused by the compile, by the binding and by the first step.
      for sql <- ["SELECT 1", "SELECT nope", "SELECT ?1", "SELECT abs(-9223372036854775808)"] do
        assert match?({:ok, _}, NIF.explain_analyze(conn, sql, [])) == (sql == "SELECT 1")
        refute collecting?(conn)
      end

      :ok = NIF.close(conn)
    end
  end
end
