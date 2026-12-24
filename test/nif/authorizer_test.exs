defmodule Xqlite.NIF.AuthorizerTest do
  use ExUnit.Case, async: true

  import Xqlite.ConnCase

  alias XqliteNIF, as: NIF

  # Every kind no other test here denies, and the ATTACH and DETACH forms whose name is an
  # expression: each statement's compile reports that kind's action code to the authorizer.
  @per_code [
    {:attach, "", "ATTACH ':mem' || 'ory:' AS c"},
    {:attach, "", "ATTACH printf('%s', ':memory:') AS c"},
    {:attach, "", "ATTACH CAST(':memory:' AS TEXT) AS c"},
    {:attach, "", "ATTACH (SELECT ':memory:') AS c"},
    {:detach, "ATTACH ':memory:' AS c", "DETACH 'c' || ''"},
    {:detach, "ATTACH ':memory:' AS c", "DETACH printf('%s', 'c')"},
    {:detach, "ATTACH ':memory:' AS c", "DETACH CAST('c' AS TEXT)"},
    {:detach, "ATTACH ':memory:' AS c", "DETACH (SELECT 'c')"},
    {:create_index, "", "CREATE INDEX i ON t(name)"},
    {:create_temp_index, "CREATE TEMP TABLE v(x)", "CREATE INDEX i ON v(x)"},
    {:create_temp_table, "", "CREATE TEMP TABLE v(x)"},
    {:create_temp_trigger, "", "CREATE TEMP TRIGGER g DELETE ON t BEGIN SELECT 1; END"},
    {:create_temp_view, "", "CREATE TEMP VIEW w AS SELECT 1"},
    {:create_trigger, "", "CREATE TRIGGER g DELETE ON t BEGIN SELECT 1; END"},
    {:create_view, "", "CREATE VIEW w AS SELECT 1"},
    {:drop_index, "CREATE INDEX i ON t(name)", "DROP INDEX i"},
    {:drop_table, "CREATE TABLE d(x)", "DROP TABLE d"},
    {:drop_temp_index, "CREATE TEMP TABLE v(x); CREATE INDEX i ON v(x)", "DROP INDEX i"},
    {:drop_temp_table, "CREATE TEMP TABLE v(x)", "DROP TABLE v"},
    {:drop_temp_trigger, "CREATE TEMP TRIGGER g DELETE ON t BEGIN SELECT 1; END",
     "DROP TRIGGER g"},
    {:drop_temp_view, "CREATE TEMP VIEW w AS SELECT 1", "DROP VIEW w"},
    {:drop_trigger, "CREATE TRIGGER g DELETE ON t BEGIN SELECT 1; END", "DROP TRIGGER g"},
    {:drop_view, "CREATE VIEW w AS SELECT 1", "DROP VIEW w"},
    {:update, "", "UPDATE t SET name = 'b'"},
    {:alter_table, "", "ALTER TABLE t ADD COLUMN e"},
    {:reindex, "CREATE INDEX i ON t(name)", "REINDEX i"},
    {:analyze, "", "ANALYZE t"},
    {:create_vtable, "", "CREATE VIRTUAL TABLE f USING fts5(x)"},
    {:drop_vtable, "CREATE VIRTUAL TABLE f USING fts5(x)", "DROP TABLE f"},
    {:savepoint, "", "SAVEPOINT s"},
    {:recursive, "", "WITH RECURSIVE c AS (SELECT 1 UNION SELECT * FROM c) SELECT * FROM c"}
  ]
  @optimize_kinds ~w(pragma analyze read select insert update delete create_table function
    transaction savepoint create_index drop_table reindex attach detach)a
  @analyzable "CREATE TABLE o(a); CREATE INDEX o_a ON o(a); INSERT INTO o VALUES (1), (2);"
  @stat1 "CREATE TABLE u(a); CREATE INDEX u_a ON u(a); INSERT INTO u VALUES (1); ANALYZE u;"

  for_each_opener "authorizer" do
    setup %{conn: conn} do
      :ok = NIF.execute_batch(conn, "CREATE TABLE t(id INTEGER PRIMARY KEY, name TEXT);")
      {:ok, 1} = NIF.execute(conn, "INSERT INTO t(id, name) VALUES (1, 'a')", [])
      :ok
    end

    test "denying :delete blocks DELETE but leaves SELECT working", %{conn: conn} do
      :ok = Xqlite.set_authorizer(conn, [:delete])

      # The SQLite extended code is surfaced; its low byte is the primary
      # SQLITE_AUTH (23).
      assert {:error, {:authorization_denied, %{code: code, message: msg}}} =
               NIF.execute(conn, "DELETE FROM t WHERE id = 1", [])

      assert is_integer(code)
      assert Bitwise.band(code, 0xFF) == 23
      assert is_binary(msg)

      assert {:ok, %{rows: [[1, "a"]], num_rows: 1}} =
               NIF.query(conn, "SELECT id, name FROM t", [])
    end

    test "a denied action kind is denied on every table, TEMP included", %{conn: conn} do
      :ok = NIF.execute_batch(conn, "CREATE TABLE u(x); CREATE TEMP TABLE v(x);")
      :ok = Xqlite.set_authorizer(conn, [:delete])

      for table <- ["t", "u", "temp.v"] do
        assert {:error, {:authorization_denied, %{}}} =
                 NIF.execute(conn, "DELETE FROM #{table}", [])
      end
    end

    test "denying :create_table blocks CREATE TABLE; removal restores it", %{conn: conn} do
      :ok = Xqlite.set_authorizer(conn, [:create_table])

      assert {:error, {:authorization_denied, %{}}} =
               NIF.execute(conn, "CREATE TABLE t2(x INTEGER)", [])

      :ok = Xqlite.remove_authorizer(conn)

      # Succeeds now; the affected-row count is `sqlite3_changes()`, which is
      # sticky across DDL, so we only assert on success here.
      assert {:ok, _} = NIF.execute(conn, "CREATE TABLE t2(x INTEGER)", [])

      assert {:ok, %{rows: [["t2"]]}} =
               NIF.query(conn, "SELECT name FROM sqlite_schema WHERE name = 't2'", [])
    end

    test "denying :pragma makes get_pragma and set_pragma fail", %{conn: conn} do
      :ok = Xqlite.set_authorizer(conn, [:pragma])

      assert {:error, {:authorization_denied, %{}}} = NIF.get_pragma(conn, "user_version")

      assert {:error, {:authorization_denied, %{}}} =
               NIF.set_pragma(conn, "user_version", 7)
    end

    test "a :pragma deny stops journal_mode but not wal_autocheckpoint", %{conn: conn} do
      :ok = Xqlite.set_authorizer(conn, [:pragma])

      assert {:error, {:authorization_denied, %{}}} = Xqlite.Pragma.get(conn, :journal_mode)

      # xqlite's own WAL callback owns the autocheckpoint setting and answers
      # from its own state, so this read runs no PRAGMA for SQLite to refuse.
      assert {:ok, pages} = Xqlite.Pragma.get(conn, :wal_autocheckpoint)
      assert is_integer(pages)
    end

    test "optimize and shrink_memory run their PRAGMA, which a :pragma deny stops",
         %{conn: conn} do
      for action <- [&Xqlite.optimize/1, &Xqlite.shrink_memory/1] do
        assert :ok = action.(conn)
        :ok = Xqlite.set_authorizer(conn, [:pragma])
        assert {:error, {:authorization_denied, %{}}} = action.(conn)
        :ok = Xqlite.remove_authorizer(conn)
      end
    end

    test "optimize answers each deny kind as its doc lists", context do
      for {setup, stops} <- [{"", ~w(insert update create_table)a}, {@stat1, [:delete]}] do
        denied = ~w(pragma analyze read select transaction)a ++ stops
        expected = Map.new(@optimize_kinds, &{&1, if(&1 in denied, do: :denied, else: :ok)})
        answers = Map.new(@optimize_kinds, &{&1, optimize_under_deny(context, setup, &1)})
        assert answers == %{expected | function: :code_1}
      end
    end

    test "optimize runs the PRAGMA alone with query_only on", %{conn: conn} do
      :ok = NIF.execute_batch(conn, @stat1 <> "PRAGMA query_only = 1")
      assert :ok = Xqlite.optimize(conn)
      :ok = NIF.execute_batch(conn, "PRAGMA query_only=0; #{@analyzable} PRAGMA query_only=1")
      assert {:error, {:read_only_database, %{}}} = Xqlite.optimize(conn)
    end

    test "optimize takes the write lock only in autocommit and rolls back what it began",
         %{conn: conn} do
      :ok =
        NIF.execute_batch(conn, """
        CREATE TABLE o(a INTEGER, b TEXT); CREATE INDEX o_a ON o(a); CREATE TABLE log(n);
        WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 500)
        INSERT INTO o SELECT i, 'x' FROM n;
        """)

      :ok = Xqlite.begin(conn, :deferred)
      assert {:ok, {:ok, false}} = {Xqlite.optimize(conn), Xqlite.autocommit(conn)}
      :ok = Xqlite.rollback(conn)

      :ok = Xqlite.set_authorizer(conn, [:analyze])
      assert {:error, {:authorization_denied, %{code: 23}}} = Xqlite.optimize(conn)
      assert {:ok, true} = Xqlite.autocommit(conn)
      :ok = Xqlite.remove_authorizer(conn)

      {:ok, write} =
        NIF.stmt_prepare(conn, "INSERT INTO log VALUES (1),(2),(3),(4),(5) RETURNING n")

      {:row, [1]} = NIF.stmt_step(write)
      assert {:error, :statement_mid_run} = Xqlite.optimize(conn)

      assert [{:row, [2]}, {:row, [3]}, {:row, [4]}, {:row, [5]}, :done] =
               Enum.map(1..5, fn _step -> NIF.stmt_step(write) end)

      assert :ok = NIF.stmt_finalize(write)
      assert {:ok, %{rows: [[5]]}} = NIF.query(conn, "SELECT count(*) FROM log", [])
    end

    test "get_create_sql survives a :pragma deny and falls to :read and :select",
         %{conn: conn} do
      :ok = Xqlite.set_authorizer(conn, [:pragma])
      assert {:ok, sql} = Xqlite.get_create_sql(conn, "t")
      assert is_binary(sql)

      :ok = Xqlite.set_authorizer(conn, [:read])
      assert {:error, {:authorization_denied, %{}}} = Xqlite.get_create_sql(conn, "t")

      :ok = Xqlite.set_authorizer(conn, [:select])
      assert {:error, {:authorization_denied, %{}}} = Xqlite.get_create_sql(conn, "t")
    end

    test "re-installing replaces the previous deny-list", %{conn: conn} do
      :ok = Xqlite.set_authorizer(conn, [:delete])
      :ok = Xqlite.set_authorizer(conn, [:insert])

      assert {:ok, 1} = NIF.execute(conn, "DELETE FROM t WHERE id = 1", [])

      assert {:error, {:authorization_denied, %{}}} =
               NIF.execute(conn, "INSERT INTO t(id, name) VALUES (2, 'b')", [])
    end

    test "a stream over a table a ROLLBACK took away ends with its own error, whatever the calls beside it",
         %{conn: conn} do
      numbers = "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 20)"

      joined =
        "WITH RECURSIVE r(n, v) AS (SELECT 1, '' UNION ALL SELECT r.n + 1, gone.v " <>
          "FROM r JOIN gone ON gone.id = r.n WHERE r.n < 20) SELECT n, v FROM r"

      :ok =
        NIF.execute_batch(conn, """
        BEGIN;
        CREATE TABLE gone(id INTEGER PRIMARY KEY, v);
        INSERT INTO gone #{numbers} SELECT i, 'gone' FROM n;
        """)

      {:ok, stream} = NIF.stream_open(conn, joined, [])
      assert {:ok, %{rows: [[1, ""], [2, "gone"]]}} = NIF.stream_fetch(stream, 2)

      :ok =
        NIF.execute_batch(conn, """
        ROLLBACK;
        CREATE TABLE other(id INTEGER PRIMARY KEY, v);
        INSERT INTO other #{numbers} SELECT i, 'other table' FROM n;
        """)

      assert {:error, :statement_mid_run} = Xqlite.set_authorizer(conn, [])
      assert :ok = Xqlite.remove_authorizer(conn)

      assert {:error, {:sqlite_failure, %{code: 4, extended_code: 516}}} =
               NIF.stream_fetch(stream, 1)

      assert :ok = NIF.stream_close(stream)
    end

    test "beside a statement mid-run the deny-list stays, beside an open blob it changes",
         %{conn: conn} do
      sql = "VALUES (1), (2), (3)"

      runs = [
        {fn -> NIF.stmt_prepare(conn, sql) end, &NIF.stmt_multi_step/2, &NIF.stmt_finalize/1,
         1},
        {fn -> NIF.stream_open(conn, sql, []) end, &NIF.stream_fetch/2, &NIF.stream_close/1, 2}
      ]

      {:ok, blob} = NIF.blob_open(conn, "main", "t", "name", 1, true)

      for {open, fetch, release, taken} <- runs, denied <- [[], [:insert]] do
        assert :ok = Xqlite.set_authorizer(conn, [:delete])
        {:ok, handle} = open.()
        {:ok, %{rows: first}} = fetch.(handle, taken)

        assert {:error, :statement_mid_run} = Xqlite.set_authorizer(conn, denied)
        assert {:error, :statement_mid_run} = Xqlite.remove_authorizer(conn)

        assert {:error, {:authorization_denied, %{code: 23}}} =
                 NIF.execute(conn, "DELETE FROM t", [])

        assert {:ok, 1} = NIF.execute(conn, "INSERT INTO t(name) VALUES ('b')", [])

        assert {:ok, %{rows: rest}} = fetch.(handle, 9)
        assert first ++ rest == [[1], [2], [3]]
        assert :ok = Xqlite.set_authorizer(conn, denied)
        assert :ok = release.(handle)
      end

      assert {:ok, "a"} = NIF.blob_read(blob, 0, 1)
      assert :ok = NIF.blob_close(blob)
    end

    test "unrecognized atom is a structured error and installs nothing", %{conn: conn} do
      assert {:error, {:invalid_authorizer_action, :bogus}} =
               Xqlite.set_authorizer(conn, [:delete, :bogus])

      assert {:ok, 1} = NIF.execute(conn, "DELETE FROM t WHERE id = 1", [])
    end

    test "an authorizer is scoped to its own connection", %{conn: conn} do
      {:ok, other} = NIF.open_in_memory(":memory:")
      :ok = NIF.execute_batch(other, "CREATE TABLE u(id INTEGER PRIMARY KEY);")
      {:ok, 1} = NIF.execute(other, "INSERT INTO u(id) VALUES (1)", [])

      :ok = Xqlite.set_authorizer(conn, [:delete])

      assert {:error, {:authorization_denied, %{}}} =
               NIF.execute(conn, "DELETE FROM t WHERE id = 1", [])

      assert {:ok, 1} = NIF.execute(other, "DELETE FROM u WHERE id = 1", [])

      :ok = NIF.close(other)
    end

    test "remove_authorizer is idempotent when none is installed", %{conn: conn} do
      assert :ok = Xqlite.remove_authorizer(conn)
      assert :ok = Xqlite.remove_authorizer(conn)
    end

    test "with the busy slot empty a :pragma deny answers the user's own rule",
         %{conn: conn} do
      :ok = Xqlite.set_authorizer(conn, [:pragma])

      assert {:error, {:authorization_denied, %{}}} =
               NIF.query(conn, "PRAGMA busy_timeout = 1500", [])
    end

    test "a busy_timeout write the user's rules allow sets the kept timeout, the rest is theirs",
         %{conn: conn} do
      :ok = Xqlite.set_authorizer(conn, [:insert])
      assert {:ok, %{rows: [[1500]]}} = NIF.query(conn, "PRAGMA busy_timeout = 1500", [])
      assert {:ok, 1500} = Xqlite.get_busy_timeout(conn)
      insert = "INSERT INTO t(id, name) VALUES (2, 'b')"
      assert {:error, {:authorization_denied, %{}}} = NIF.execute(conn, insert, [])
      :ok = Xqlite.remove_authorizer(conn)
      assert {:ok, 1} = NIF.execute(conn, insert, [])
    end

    for {kind, setup, sql} <- @per_code do
      test "a deny of #{inspect(kind)} stops #{sql}, and a deny of :unknown does not",
           %{conn: conn} do
        :ok = NIF.execute_batch(conn, unquote(setup))
        :ok = Xqlite.set_authorizer(conn, [unquote(kind)])
        assert {:error, {:authorization_denied, %{}}} = NIF.query(conn, unquote(sql), [])
        :ok = Xqlite.set_authorizer(conn, [:unknown])
        assert {:ok, _} = NIF.query(conn, unquote(sql), [])
      end
    end

    test "a deny of :function answers the SQL error SQLite reports for it", %{conn: conn} do
      :ok = Xqlite.set_authorizer(conn, [:function])
      assert {:error, {:sql_input_error, _}} = NIF.query(conn, "SELECT abs(-1)", [])
      :ok = Xqlite.set_authorizer(conn, [:unknown])
      assert {:ok, _} = NIF.query(conn, "SELECT abs(-1)", [])
    end

    test "a deny of :function stops the CREATE TABLE that declares one in a DEFAULT and the INSERT that takes it",
         %{conn: conn} do
      :ok = NIF.execute_batch(conn, "CREATE TABLE d(a, at DEFAULT CURRENT_TIMESTAMP)")
      :ok = Xqlite.set_authorizer(conn, [:function])

      for {table, default} <- [{"e", "(abs(1))"}, {"f", "CURRENT_TIMESTAMP"}] do
        ddl = "CREATE TABLE #{table}(a DEFAULT #{default})"
        assert {:error, {:sql_input_error, %{code: 1}}} = NIF.execute(conn, ddl, [])
      end

      take_default = NIF.execute(conn, "INSERT INTO d(a) VALUES (1)", [])
      assert {:error, {:sqlite_failure, %{code: 1, extended_code: 1}}} = take_default
      assert {:ok, 1} = NIF.execute(conn, "INSERT INTO d(a, at) VALUES (1, 2)", [])
    end

    test "a deny of :attach or :detach stops the forms whose name is a bound parameter",
         %{conn: conn} do
      attach = fn -> NIF.execute(conn, "ATTACH ? AS b", [":memory:"]) end
      :ok = Xqlite.set_authorizer(conn, [:attach])
      assert {:error, {:authorization_denied, %{}}} = attach.()
      :ok = Xqlite.set_authorizer(conn, [:unknown])
      assert {:ok, 0} = attach.()
      :ok = Xqlite.set_authorizer(conn, [:detach])
      assert {:error, {:authorization_denied, %{}}} = NIF.execute(conn, "DETACH ?", ["b"])
    end

    test "a deny of :attach stops a load, which replaces nothing", %{conn: conn} do
      {:ok, image} = Xqlite.serialize(conn)
      {:ok, 1} = NIF.execute(conn, "DELETE FROM t", [])
      :ok = Xqlite.set_authorizer(conn, [:attach])
      assert {:error, {:authorization_denied, %{code: 23}}} = Xqlite.deserialize(conn, image)
      assert {:ok, %{rows: []}} = NIF.query(conn, "SELECT * FROM t", [])
    end
  end

  test "set/remove on a closed connection returns the closed-connection error" do
    {:ok, conn} = NIF.open_in_memory(":memory:")
    :ok = NIF.close(conn)

    assert {:error, :connection_closed} = Xqlite.set_authorizer(conn, [:delete])
    assert {:error, :connection_closed} = Xqlite.remove_authorizer(conn)
  end

  test "optimize on a read-only connection runs the PRAGMA alone beside a statement mid-run" do
    {:ok, conn} = Xqlite.open_in_memory_readonly()
    {:ok, read} = NIF.stmt_prepare(conn, "VALUES (1), (2)")
    {:row, [1]} = NIF.stmt_step(read)
    assert :ok = Xqlite.optimize(conn)
    assert [{:row, [2]}, :done] = [NIF.stmt_step(read), NIF.stmt_step(read)]
    assert :ok = NIF.stmt_finalize(read)
  end

  defp optimize_under_deny(context, setup, kind) do
    {mod, fun, args} = Xqlite.TestUtil.find_opener_mfa!(context)
    {:ok, conn} = apply(mod, fun, args)
    :ok = NIF.execute_batch(conn, @analyzable <> setup)
    :ok = Xqlite.set_authorizer(conn, [kind])

    case {Xqlite.optimize(conn), NIF.close(conn)} do
      {{:error, {:authorization_denied, %{code: 23}}}, :ok} -> :denied
      {{:error, {:sqlite_failure, %{code: 1, extended_code: 1}}}, :ok} -> :code_1
      {other, :ok} -> other
    end
  end
end
