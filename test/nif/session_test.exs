defmodule Xqlite.NIF.SessionTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  import Xqlite.ConnCase

  alias XqliteNIF, as: NIF

  for_each_opener "session" do
    test "create and delete session", %{conn: conn} do
      assert {:ok, session} = NIF.session_new(conn)
      assert :ok = NIF.session_delete(session)
    end

    test "session_delete is idempotent", %{conn: conn} do
      {:ok, session} = NIF.session_new(conn)
      assert :ok = NIF.session_delete(session)
      assert :ok = NIF.session_delete(session)
    end

    test "new session is empty", %{conn: conn} do
      {:ok, session} = NIF.session_new(conn)
      assert NIF.session_is_empty(session) == {:ok, true}
      NIF.session_delete(session)
    end

    test "attach specific table", %{conn: conn} do
      :ok =
        NIF.execute_batch(conn, "CREATE TABLE sess_t1 (id INTEGER PRIMARY KEY, val TEXT);")

      {:ok, session} = NIF.session_new(conn)
      assert :ok = NIF.session_attach(session, "sess_t1")

      {:ok, 1} = NIF.execute(conn, "INSERT INTO sess_t1 VALUES (1, 'hello')", [])
      assert NIF.session_is_empty(session) == {:ok, false}

      NIF.session_delete(session)
    end

    test "attach :all tracks all tables, \"\" is a table name and nil is none", %{conn: conn} do
      :ok =
        NIF.execute_batch(conn, """
        CREATE TABLE sess_all1 (id INTEGER PRIMARY KEY, val TEXT);
        CREATE TABLE sess_all2 (id INTEGER PRIMARY KEY, val TEXT);
        """)

      {:ok, session} = NIF.session_new(conn)
      assert_raise ArgumentError, fn -> NIF.session_attach(session, nil) end
      assert :ok = NIF.session_attach(session, "")
      :ok = NIF.session_attach(session, :all)

      {:ok, 1} = NIF.execute(conn, "INSERT INTO sess_all1 VALUES (1, 'a')", [])
      {:ok, 1} = NIF.execute(conn, "INSERT INTO sess_all2 VALUES (1, 'b')", [])

      assert NIF.session_is_empty(session) == {:ok, false}

      NIF.session_delete(session)
    end

    test "untracked table changes are not recorded", %{conn: conn} do
      :ok =
        NIF.execute_batch(conn, """
        CREATE TABLE sess_tracked (id INTEGER PRIMARY KEY, val TEXT);
        CREATE TABLE sess_untracked (id INTEGER PRIMARY KEY, val TEXT);
        """)

      {:ok, session} = NIF.session_new(conn)
      :ok = NIF.session_attach(session, "sess_tracked")

      {:ok, 1} = NIF.execute(conn, "INSERT INTO sess_untracked VALUES (1, 'ignored')", [])

      assert NIF.session_is_empty(session) == {:ok, true}

      NIF.session_delete(session)
    end

    test "changeset captures INSERT", %{conn: conn} do
      :ok =
        NIF.execute_batch(
          conn,
          "CREATE TABLE sess_cs_ins (id INTEGER PRIMARY KEY, val TEXT);"
        )

      {:ok, session} = NIF.session_new(conn)
      :ok = NIF.session_attach(session, :all)

      {:ok, 1} = NIF.execute(conn, "INSERT INTO sess_cs_ins VALUES (1, 'hello')", [])

      assert {:ok, changeset} = NIF.session_changeset(session)
      assert is_binary(changeset)
      assert byte_size(changeset) > 0

      NIF.session_delete(session)
    end

    test "changeset captures UPDATE", %{conn: conn} do
      :ok =
        NIF.execute_batch(
          conn,
          "CREATE TABLE sess_cs_upd (id INTEGER PRIMARY KEY, val TEXT);"
        )

      {:ok, 1} = NIF.execute(conn, "INSERT INTO sess_cs_upd VALUES (1, 'old')", [])

      {:ok, session} = NIF.session_new(conn)
      :ok = NIF.session_attach(session, :all)

      {:ok, 1} = NIF.execute(conn, "UPDATE sess_cs_upd SET val = 'new' WHERE id = 1", [])

      assert {:ok, changeset} = NIF.session_changeset(session)
      assert byte_size(changeset) > 0

      NIF.session_delete(session)
    end

    test "changeset captures DELETE", %{conn: conn} do
      :ok =
        NIF.execute_batch(
          conn,
          "CREATE TABLE sess_cs_del (id INTEGER PRIMARY KEY, val TEXT);"
        )

      {:ok, 1} = NIF.execute(conn, "INSERT INTO sess_cs_del VALUES (1, 'doomed')", [])

      {:ok, session} = NIF.session_new(conn)
      :ok = NIF.session_attach(session, :all)

      {:ok, 1} = NIF.execute(conn, "DELETE FROM sess_cs_del WHERE id = 1", [])

      assert {:ok, changeset} = NIF.session_changeset(session)
      assert byte_size(changeset) > 0

      NIF.session_delete(session)
    end

    test "empty changeset when no changes", %{conn: conn} do
      :ok = NIF.execute_batch(conn, "CREATE TABLE sess_cs_empty (id INTEGER PRIMARY KEY);")

      {:ok, session} = NIF.session_new(conn)
      :ok = NIF.session_attach(session, :all)

      assert {:ok, changeset} = NIF.session_changeset(session)
      assert byte_size(changeset) == 0

      NIF.session_delete(session)
    end

    test "patchset captures changes", %{conn: conn} do
      :ok =
        NIF.execute_batch(conn, "CREATE TABLE sess_ps (id INTEGER PRIMARY KEY, val TEXT);")

      {:ok, session} = NIF.session_new(conn)
      :ok = NIF.session_attach(session, :all)

      {:ok, 1} = NIF.execute(conn, "INSERT INTO sess_ps VALUES (1, 'patch')", [])

      assert {:ok, patchset} = NIF.session_patchset(session)
      assert is_binary(patchset)
      assert byte_size(patchset) > 0

      NIF.session_delete(session)
    end

    test "apply changeset replicates INSERT to another connection", %{conn: conn} do
      :ok =
        NIF.execute_batch(conn, "CREATE TABLE sess_ap (id INTEGER PRIMARY KEY, val TEXT);")

      {:ok, session} = NIF.session_new(conn)
      :ok = NIF.session_attach(session, :all)

      {:ok, 1} = NIF.execute(conn, "INSERT INTO sess_ap VALUES (1, 'replicated')", [])
      {:ok, 1} = NIF.execute(conn, "INSERT INTO sess_ap VALUES (2, 'also')", [])

      {:ok, changeset} = NIF.session_changeset(session)
      NIF.session_delete(session)

      {:ok, conn2} = NIF.open_in_memory(":memory:")

      :ok =
        NIF.execute_batch(conn2, "CREATE TABLE sess_ap (id INTEGER PRIMARY KEY, val TEXT);")

      assert :ok = NIF.changeset_apply(conn2, changeset, :omit)

      assert {:ok, %{rows: rows, num_rows: 2}} =
               NIF.query(conn2, "SELECT * FROM sess_ap ORDER BY id", [])

      assert rows == [[1, "replicated"], [2, "also"]]
      NIF.close(conn2)
    end

    test "apply changeset replicates UPDATE", %{conn: conn} do
      :ok =
        NIF.execute_batch(conn, "CREATE TABLE sess_ap_u (id INTEGER PRIMARY KEY, val TEXT);")

      {:ok, 1} = NIF.execute(conn, "INSERT INTO sess_ap_u VALUES (1, 'before')", [])

      {:ok, session} = NIF.session_new(conn)
      :ok = NIF.session_attach(session, :all)

      {:ok, 1} = NIF.execute(conn, "UPDATE sess_ap_u SET val = 'after' WHERE id = 1", [])

      {:ok, changeset} = NIF.session_changeset(session)
      NIF.session_delete(session)

      {:ok, conn2} = NIF.open_in_memory(":memory:")

      :ok =
        NIF.execute_batch(conn2, """
        CREATE TABLE sess_ap_u (id INTEGER PRIMARY KEY, val TEXT);
        INSERT INTO sess_ap_u VALUES (1, 'before');
        """)

      :ok = NIF.changeset_apply(conn2, changeset, :omit)

      assert {:ok, %{rows: [[1, "after"]]}} =
               NIF.query(conn2, "SELECT * FROM sess_ap_u", [])

      NIF.close(conn2)
    end

    test "apply changeset replicates DELETE", %{conn: conn} do
      :ok =
        NIF.execute_batch(conn, "CREATE TABLE sess_ap_d (id INTEGER PRIMARY KEY, val TEXT);")

      {:ok, 1} = NIF.execute(conn, "INSERT INTO sess_ap_d VALUES (1, 'doomed')", [])
      {:ok, 1} = NIF.execute(conn, "INSERT INTO sess_ap_d VALUES (2, 'safe')", [])

      {:ok, session} = NIF.session_new(conn)
      :ok = NIF.session_attach(session, :all)

      {:ok, 1} = NIF.execute(conn, "DELETE FROM sess_ap_d WHERE id = 1", [])

      {:ok, changeset} = NIF.session_changeset(session)
      NIF.session_delete(session)

      {:ok, conn2} = NIF.open_in_memory(":memory:")

      :ok =
        NIF.execute_batch(conn2, """
        CREATE TABLE sess_ap_d (id INTEGER PRIMARY KEY, val TEXT);
        INSERT INTO sess_ap_d VALUES (1, 'doomed');
        INSERT INTO sess_ap_d VALUES (2, 'safe');
        """)

      :ok = NIF.changeset_apply(conn2, changeset, :omit)

      assert {:ok, %{rows: [[2, "safe"]], num_rows: 1}} =
               NIF.query(conn2, "SELECT * FROM sess_ap_d", [])

      NIF.close(conn2)
    end

    test "inverted changeset undoes changes", %{conn: conn} do
      :ok =
        NIF.execute_batch(conn, "CREATE TABLE sess_inv (id INTEGER PRIMARY KEY, val TEXT);")

      {:ok, session} = NIF.session_new(conn)
      :ok = NIF.session_attach(session, :all)

      {:ok, 1} = NIF.execute(conn, "INSERT INTO sess_inv VALUES (1, 'hello')", [])

      {:ok, changeset} = NIF.session_changeset(session)
      NIF.session_delete(session)

      {:ok, inverted} = NIF.changeset_invert(changeset)
      assert is_binary(inverted)
      assert byte_size(inverted) > 0

      :ok = NIF.changeset_apply(conn, inverted, :omit)

      assert {:ok, %{rows: [], num_rows: 0}} =
               NIF.query(conn, "SELECT * FROM sess_inv", [])
    end

    test "double invert produces equivalent changeset", %{conn: conn} do
      :ok =
        NIF.execute_batch(conn, "CREATE TABLE sess_dinv (id INTEGER PRIMARY KEY, val TEXT);")

      {:ok, session} = NIF.session_new(conn)
      :ok = NIF.session_attach(session, :all)

      {:ok, 1} = NIF.execute(conn, "INSERT INTO sess_dinv VALUES (1, 'test')", [])

      {:ok, changeset} = NIF.session_changeset(session)
      NIF.session_delete(session)

      {:ok, inv1} = NIF.changeset_invert(changeset)
      {:ok, inv2} = NIF.changeset_invert(inv1)

      {:ok, conn2} = NIF.open_in_memory(":memory:")

      :ok =
        NIF.execute_batch(
          conn2,
          "CREATE TABLE sess_dinv (id INTEGER PRIMARY KEY, val TEXT);"
        )

      :ok = NIF.changeset_apply(conn2, inv2, :omit)

      assert {:ok, %{rows: [[1, "test"]], num_rows: 1}} =
               NIF.query(conn2, "SELECT * FROM sess_dinv", [])

      NIF.close(conn2)
    end

    test "concatenated changesets apply as one", %{conn: conn} do
      :ok =
        NIF.execute_batch(conn, "CREATE TABLE sess_cat (id INTEGER PRIMARY KEY, val TEXT);")

      {:ok, s1} = NIF.session_new(conn)
      :ok = NIF.session_attach(s1, :all)
      {:ok, 1} = NIF.execute(conn, "INSERT INTO sess_cat VALUES (1, 'first')", [])
      {:ok, cs1} = NIF.session_changeset(s1)
      NIF.session_delete(s1)

      {:ok, s2} = NIF.session_new(conn)
      :ok = NIF.session_attach(s2, :all)
      {:ok, 1} = NIF.execute(conn, "INSERT INTO sess_cat VALUES (2, 'second')", [])
      {:ok, cs2} = NIF.session_changeset(s2)
      NIF.session_delete(s2)

      {:ok, combined} = NIF.changeset_concat(cs1, cs2)
      assert byte_size(combined) > 0

      {:ok, conn2} = NIF.open_in_memory(":memory:")

      :ok =
        NIF.execute_batch(conn2, "CREATE TABLE sess_cat (id INTEGER PRIMARY KEY, val TEXT);")

      :ok = NIF.changeset_apply(conn2, combined, :omit)

      assert {:ok, %{rows: [[1, "first"], [2, "second"]], num_rows: 2}} =
               NIF.query(conn2, "SELECT * FROM sess_cat ORDER BY id", [])

      NIF.close(conn2)
    end

    test "conflict :omit skips conflicting rows", %{conn: conn} do
      :ok =
        NIF.execute_batch(conn, "CREATE TABLE sess_omit (id INTEGER PRIMARY KEY, val TEXT);")

      {:ok, session} = NIF.session_new(conn)
      :ok = NIF.session_attach(session, :all)
      {:ok, 1} = NIF.execute(conn, "INSERT INTO sess_omit VALUES (1, 'from_source')", [])
      {:ok, changeset} = NIF.session_changeset(session)
      NIF.session_delete(session)

      {:ok, conn2} = NIF.open_in_memory(":memory:")

      :ok =
        NIF.execute_batch(conn2, """
        CREATE TABLE sess_omit (id INTEGER PRIMARY KEY, val TEXT);
        INSERT INTO sess_omit VALUES (1, 'existing');
        """)

      :ok = NIF.changeset_apply(conn2, changeset, :omit)

      assert {:ok, %{rows: [[1, "existing"]]}} =
               NIF.query(conn2, "SELECT * FROM sess_omit", [])

      NIF.close(conn2)
    end

    test "conflict :replace overwrites conflicting rows", %{conn: conn} do
      :ok =
        NIF.execute_batch(conn, "CREATE TABLE sess_repl (id INTEGER PRIMARY KEY, val TEXT);")

      {:ok, session} = NIF.session_new(conn)
      :ok = NIF.session_attach(session, :all)
      {:ok, 1} = NIF.execute(conn, "INSERT INTO sess_repl VALUES (1, 'from_source')", [])
      {:ok, changeset} = NIF.session_changeset(session)
      NIF.session_delete(session)

      {:ok, conn2} = NIF.open_in_memory(":memory:")

      :ok =
        NIF.execute_batch(conn2, """
        CREATE TABLE sess_repl (id INTEGER PRIMARY KEY, val TEXT);
        INSERT INTO sess_repl VALUES (1, 'existing');
        """)

      :ok = NIF.changeset_apply(conn2, changeset, :replace)

      assert {:ok, %{rows: [[1, "from_source"]]}} =
               NIF.query(conn2, "SELECT * FROM sess_repl", [])

      NIF.close(conn2)
    end

    test "conflict :abort returns error on conflict", %{conn: conn} do
      :ok =
        NIF.execute_batch(conn, "CREATE TABLE sess_abrt (id INTEGER PRIMARY KEY, val TEXT);")

      {:ok, session} = NIF.session_new(conn)
      :ok = NIF.session_attach(session, :all)
      {:ok, 1} = NIF.execute(conn, "INSERT INTO sess_abrt VALUES (1, 'from_source')", [])
      {:ok, changeset} = NIF.session_changeset(session)
      NIF.session_delete(session)

      {:ok, conn2} = NIF.open_in_memory(":memory:")

      :ok =
        NIF.execute_batch(conn2, """
        CREATE TABLE sess_abrt (id INTEGER PRIMARY KEY, val TEXT);
        INSERT INTO sess_abrt VALUES (1, 'existing');
        """)

      assert {:error, _} = NIF.changeset_apply(conn2, changeset, :abort)

      assert {:ok, %{rows: [[1, "existing"]]}} =
               NIF.query(conn2, "SELECT * FROM sess_abrt", [])

      NIF.close(conn2)
    end

    # SQLITE_CHANGESET_REPLACE is a legal conflict resolution ONLY for DATA and
    # CONFLICT conflicts. Returning it for a CONSTRAINT (e.g. a non-PK UNIQUE)
    # or NOTFOUND conflict is a C-API misuse: sqlite3changeset_apply then fails
    # with SQLITE_MISUSE (21), an opaque error. xqlite's :replace handler must
    # instead abort cleanly with SQLITE_ABORT (4), rolling the whole apply back
    # with no data change — never surface a bare misuse.
    test "replace on a CONSTRAINT conflict aborts cleanly, not misuse", %{conn: conn} do
      :ok =
        NIF.execute_batch(
          conn,
          "CREATE TABLE sess_repl_c (id INTEGER PRIMARY KEY, val TEXT UNIQUE);"
        )

      {:ok, session} = NIF.session_new(conn)
      :ok = NIF.session_attach(session, :all)
      {:ok, 1} = NIF.execute(conn, "INSERT INTO sess_repl_c VALUES (1, 'x')", [])
      {:ok, changeset} = NIF.session_changeset(session)
      NIF.session_delete(session)

      {:ok, conn2} = NIF.open_in_memory(":memory:")

      # A DIFFERENT row already owns val='x', so applying the source INSERT hits
      # the UNIQUE(val) constraint (not the PK): a CHANGESET_CONSTRAINT conflict.
      :ok =
        NIF.execute_batch(conn2, """
        CREATE TABLE sess_repl_c (id INTEGER PRIMARY KEY, val TEXT UNIQUE);
        INSERT INTO sess_repl_c VALUES (2, 'x');
        """)

      assert {:error, {:sqlite_failure, %{code: code}}} =
               NIF.changeset_apply(conn2, changeset, :replace)

      # SQLITE_ABORT (4), never SQLITE_MISUSE (21).
      assert code == 4
      refute code == 21

      # Clean rollback: the target is unchanged, no partial apply.
      assert {:ok, %{rows: [[2, "x"]], num_rows: 1}} =
               NIF.query(conn2, "SELECT * FROM sess_repl_c ORDER BY id", [])

      NIF.close(conn2)
    end

    test "replace on a NOTFOUND conflict aborts cleanly, not misuse", %{conn: conn} do
      :ok =
        NIF.execute_batch(
          conn,
          "CREATE TABLE sess_repl_nf (id INTEGER PRIMARY KEY, val TEXT);"
        )

      {:ok, 1} = NIF.execute(conn, "INSERT INTO sess_repl_nf VALUES (1, 'a')", [])
      {:ok, session} = NIF.session_new(conn)
      :ok = NIF.session_attach(session, :all)
      {:ok, 1} = NIF.execute(conn, "UPDATE sess_repl_nf SET val = 'b' WHERE id = 1", [])
      {:ok, changeset} = NIF.session_changeset(session)
      NIF.session_delete(session)

      # The target has no id=1, so the UPDATE finds nothing: CHANGESET_NOTFOUND.
      {:ok, conn2} = NIF.open_in_memory(":memory:")

      :ok =
        NIF.execute_batch(
          conn2,
          "CREATE TABLE sess_repl_nf (id INTEGER PRIMARY KEY, val TEXT);"
        )

      assert {:error, {:sqlite_failure, %{code: 4}}} =
               NIF.changeset_apply(conn2, changeset, :replace)

      assert {:ok, %{rows: [], num_rows: 0}} =
               NIF.query(conn2, "SELECT * FROM sess_repl_nf", [])

      NIF.close(conn2)
    end

    test "invalid conflict strategy returns error", %{conn: conn} do
      :ok = NIF.execute_batch(conn, "CREATE TABLE sess_bad (id INTEGER PRIMARY KEY);")

      {:ok, session} = NIF.session_new(conn)
      :ok = NIF.session_attach(session, :all)
      {:ok, 1} = NIF.execute(conn, "INSERT INTO sess_bad VALUES (1)", [])
      {:ok, changeset} = NIF.session_changeset(session)
      NIF.session_delete(session)

      assert {:error, {:invalid_conflict_strategy, :invalid}} =
               NIF.changeset_apply(conn, changeset, :invalid)
    end

    test "changeset with INSERT + UPDATE + DELETE", %{conn: conn} do
      :ok =
        NIF.execute_batch(conn, "CREATE TABLE sess_mix (id INTEGER PRIMARY KEY, val TEXT);")

      {:ok, 1} = NIF.execute(conn, "INSERT INTO sess_mix VALUES (1, 'keep')", [])
      {:ok, 1} = NIF.execute(conn, "INSERT INTO sess_mix VALUES (2, 'update_me')", [])
      {:ok, 1} = NIF.execute(conn, "INSERT INTO sess_mix VALUES (3, 'delete_me')", [])

      {:ok, session} = NIF.session_new(conn)
      :ok = NIF.session_attach(session, :all)

      {:ok, 1} = NIF.execute(conn, "INSERT INTO sess_mix VALUES (4, 'new')", [])
      {:ok, 1} = NIF.execute(conn, "UPDATE sess_mix SET val = 'updated' WHERE id = 2", [])
      {:ok, 1} = NIF.execute(conn, "DELETE FROM sess_mix WHERE id = 3", [])

      {:ok, changeset} = NIF.session_changeset(session)
      NIF.session_delete(session)

      {:ok, conn2} = NIF.open_in_memory(":memory:")

      :ok =
        NIF.execute_batch(conn2, """
        CREATE TABLE sess_mix (id INTEGER PRIMARY KEY, val TEXT);
        INSERT INTO sess_mix VALUES (1, 'keep');
        INSERT INTO sess_mix VALUES (2, 'update_me');
        INSERT INTO sess_mix VALUES (3, 'delete_me');
        """)

      :ok = NIF.changeset_apply(conn2, changeset, :omit)

      assert {:ok, %{rows: rows}} =
               NIF.query(conn2, "SELECT * FROM sess_mix ORDER BY id", [])

      assert rows == [[1, "keep"], [2, "updated"], [4, "new"]]
      NIF.close(conn2)
    end

    test "changeset with NULL values", %{conn: conn} do
      :ok =
        NIF.execute_batch(conn, "CREATE TABLE sess_null (id INTEGER PRIMARY KEY, val TEXT);")

      {:ok, session} = NIF.session_new(conn)
      :ok = NIF.session_attach(session, :all)

      {:ok, 1} = NIF.execute(conn, "INSERT INTO sess_null VALUES (1, NULL)", [])

      {:ok, changeset} = NIF.session_changeset(session)
      NIF.session_delete(session)

      {:ok, conn2} = NIF.open_in_memory(":memory:")

      :ok =
        NIF.execute_batch(
          conn2,
          "CREATE TABLE sess_null (id INTEGER PRIMARY KEY, val TEXT);"
        )

      :ok = NIF.changeset_apply(conn2, changeset, :omit)

      assert {:ok, %{rows: [[1, nil]]}} =
               NIF.query(conn2, "SELECT * FROM sess_null", [])

      NIF.close(conn2)
    end

    test "changeset with all SQLite types", %{conn: conn} do
      :ok =
        NIF.execute_batch(
          conn,
          "CREATE TABLE sess_types (id INTEGER PRIMARY KEY, i INTEGER, r REAL, t TEXT, b BLOB);"
        )

      {:ok, session} = NIF.session_new(conn)
      :ok = NIF.session_attach(session, :all)

      {:ok, 1} =
        NIF.execute(
          conn,
          "INSERT INTO sess_types VALUES (1, 42, 3.14, 'hello', X'DEADBEEF')",
          []
        )

      {:ok, changeset} = NIF.session_changeset(session)
      NIF.session_delete(session)

      {:ok, conn2} = NIF.open_in_memory(":memory:")

      :ok =
        NIF.execute_batch(
          conn2,
          "CREATE TABLE sess_types (id INTEGER PRIMARY KEY, i INTEGER, r REAL, t TEXT, b BLOB);"
        )

      :ok = NIF.changeset_apply(conn2, changeset, :omit)

      assert {:ok, %{rows: [[1, 42, pi, "hello", blob]]}} =
               NIF.query(conn2, "SELECT * FROM sess_types", [])

      assert_in_delta pi, 3.14, 0.001
      assert blob == <<0xDE, 0xAD, 0xBE, 0xEF>>
      NIF.close(conn2)
    end

    test "large batch of changes in one session", %{conn: conn} do
      :ok =
        NIF.execute_batch(conn, "CREATE TABLE sess_bulk (id INTEGER PRIMARY KEY, val TEXT);")

      {:ok, session} = NIF.session_new(conn)
      :ok = NIF.session_attach(session, :all)

      for i <- 1..500 do
        {:ok, 1} =
          NIF.execute(conn, "INSERT INTO sess_bulk VALUES (?1, ?2)", [i, "row_#{i}"])
      end

      {:ok, changeset} = NIF.session_changeset(session)
      NIF.session_delete(session)

      assert byte_size(changeset) > 0

      {:ok, conn2} = NIF.open_in_memory(":memory:")

      :ok =
        NIF.execute_batch(
          conn2,
          "CREATE TABLE sess_bulk (id INTEGER PRIMARY KEY, val TEXT);"
        )

      :ok = NIF.changeset_apply(conn2, changeset, :omit)

      assert {:ok, %{rows: [[500]]}} =
               NIF.query(conn2, "SELECT COUNT(*) FROM sess_bulk", [])

      assert {:ok, %{rows: [[1, "row_1"]]}} =
               NIF.query(conn2, "SELECT * FROM sess_bulk WHERE id = 1", [])

      assert {:ok, %{rows: [[500, "row_500"]]}} =
               NIF.query(conn2, "SELECT * FROM sess_bulk WHERE id = 500", [])

      NIF.close(conn2)
    end

    test "a later capture holds the net change since the attach", %{conn: conn} do
      {:ok, source} = NIF.open_in_memory(":memory:")
      ddl = "CREATE TABLE r (id INTEGER PRIMARY KEY, v TEXT);"
      for db <- [source, conn], do: :ok = NIF.execute_batch(db, ddl)
      {:ok, session} = NIF.session_new(source)
      :ok = NIF.session_attach(session, "r")
      :ok = NIF.execute_batch(source, "INSERT INTO r VALUES (9, 'z'); DELETE FROM r;")
      assert {:ok, ""} = NIF.session_changeset(session)
      assert {:ok, false} = NIF.session_is_empty(session)
      :ok = NIF.execute_batch(source, "INSERT INTO r VALUES (1, 'a'), (2, 'b');")
      {:ok, first} = NIF.session_changeset(session)
      :ok = NIF.execute_batch(source, "UPDATE r SET v = 'a2' WHERE id = 1;")
      :ok = NIF.execute_batch(source, "DELETE FROM r WHERE id = 2;")
      :ok = NIF.execute_batch(source, "INSERT INTO r VALUES (3, 'c');")
      {:ok, second} = NIF.session_changeset(session)
      assert {:ok, false} = NIF.session_is_empty(session)
      :ok = NIF.session_delete(session)
      :ok = NIF.close(source)
      for changeset <- [first, second], do: :ok = NIF.changeset_apply(conn, changeset, :omit)
      read = fn -> NIF.query(conn, "SELECT * FROM r ORDER BY id", []) end
      assert {:ok, %{rows: [[1, "a"], [2, "b"], [3, "c"]]}} = read.()
      :ok = NIF.execute_batch(conn, "DELETE FROM r;")
      :ok = NIF.changeset_apply(conn, second, :omit)
      assert {:ok, %{rows: [[1, "a2"], [3, "c"]]}} = read.()
    end

    test "a patchset updates and deletes rows that differ, where a changeset conflicts",
         %{conn: conn} do
      {:ok, source} = NIF.open_in_memory(":memory:")
      ddl = "CREATE TABLE r (id INTEGER PRIMARY KEY, v); INSERT INTO r VALUES (1, 1), (2, 2);"
      for db <- [source, conn], do: :ok = NIF.execute_batch(db, ddl)
      {:ok, session} = NIF.session_new(source)
      :ok = NIF.session_attach(session, "r")
      :ok = NIF.execute_batch(source, "DELETE FROM r WHERE v = 2; UPDATE r SET v = 5;")
      {:ok, full} = NIF.session_changeset(session)
      {:ok, patch} = NIF.session_patchset(session)

      for _update_shipped_again <- 1..2 do
        :ok = NIF.execute_batch(conn, "INSERT OR REPLACE INTO r VALUES (2, 9);")

        assert {:error, {:sqlite_failure, %{code: 4, extended_code: 4}}} =
                 NIF.changeset_apply(conn, full, :abort)

        assert :ok = NIF.changeset_apply(conn, patch, :abort)
        assert {:ok, %{rows: [[1, 5]]}} = NIF.query(conn, "SELECT * FROM r", [])
      end

      assert {:error, {:sqlite_failure, %{code: 4, extended_code: 4}}} =
               NIF.changeset_apply(conn, patch, :abort)
    end

    test "every strategy skips a table the target lacks or keys differently and answers :ok",
         %{conn: conn} do
      for {table, cols} <- [gone: "id", r: "id INTEGER PRIMARY KEY", r: "id, pid PRIMARY KEY"],
          strategy <- [:omit, :replace, :abort] do
        :ok = NIF.execute_batch(conn, "DROP TABLE IF EXISTS r; CREATE TABLE r (#{cols});")
        assert :ok = NIF.changeset_apply(conn, changeset_for("#{table}", [[1, 1]]), strategy)
        assert {:ok, %{rows: []}} = NIF.query(conn, "SELECT * FROM r", [])
      end
    end

    property "no strategy commits a changeset that leaves a foreign key broken", %{conn: conn} do
      assert {:ok, _} = NIF.set_pragma(conn, "journal_mode", "MEMORY")
      assert {:ok, _} = NIF.set_pragma(conn, "synchronous", "OFF")

      check all(
              parents <- list_of(integer(1..4), max_length: 8),
              present <- list_of(integer(1..4), max_length: 4),
              deferral <- member_of(["", "DEFERRABLE INITIALLY DEFERRED"]),
              checks <- boolean(),
              strategy <- member_of([:omit, :replace, :abort]),
              max_runs: 2_000
            ) do
        children = Enum.with_index(parents, &[&2, &1])
        :ok = fk_target(conn, deferral, present)
        assert {:ok, _} = NIF.set_pragma(conn, "foreign_keys", checks)
        answer = NIF.changeset_apply(conn, changeset_for("sess_fk_c", children), strategy)
        assert {:ok, true} = NIF.autocommit(conn)
        {:ok, %{rows: rows}} = NIF.query(conn, "SELECT * FROM sess_fk_c ORDER BY id", [])
        kind = with {:error, {:constraint_violation, %{kind: kind}}} <- answer, do: kind
        holds = not checks or Enum.all?(parents, &(&1 in present))
        expected = if holds, do: {:ok, children}, else: {:constraint_foreign_key, []}
        assert {kind, rows} == expected
      end
    end

    test "no strategy commits a broken key, a caller's pending one included", %{conn: conn} do
      :ok = fk_target(conn, "DEFERRABLE INITIALLY DEFERRED", [])
      answer = NIF.changeset_apply(conn, changeset_for("sess_fk_c", [[10, 1]]), :omit)
      assert {:error, {:constraint_violation, %{kind: :constraint_foreign_key}}} = answer
      assert {:ok, true} = NIF.autocommit(conn)
      assert {:ok, %{rows: []}} = NIF.query(conn, "SELECT * FROM sess_fk_c", [])
      :ok = NIF.execute_batch(conn, "BEGIN; INSERT INTO sess_fk_c VALUES (5, 99);")

      for strategy <- [:omit, :replace, :abort] do
        answer = NIF.changeset_apply(conn, changeset_for("sess_fk_u", [[1, 1]]), strategy)
        assert {:error, {:constraint_violation, %{kind: :constraint_foreign_key}}} = answer
      end

      commit = NIF.execute_batch(conn, "COMMIT;")
      assert {:error, {:constraint_violation, %{kind: :constraint_foreign_key}}} = commit
      :ok = NIF.execute_batch(conn, "ROLLBACK;")
    end

    test "an apply outside a transaction answers :statement_mid_run beside a write mid-run and runs beside a read",
         %{conn: conn} do
      tables = "CREATE TABLE r (id INTEGER PRIMARY KEY, pid); CREATE TABLE w (n);"
      :ok = NIF.execute_batch(conn, tables <> "INSERT INTO w VALUES (zeroblob(4));")
      run = fn -> NIF.changeset_apply(conn, changeset_for("r", [[1, 1]]), :omit) end
      {:ok, insert} = NIF.stmt_prepare(conn, "INSERT INTO w VALUES (1), (2) RETURNING n")
      {:row, [1]} = NIF.stmt_step(insert)
      {:ok, blob} = NIF.blob_open(conn, "main", "w", "n", 1, false)
      assert {:error, :statement_mid_run} = run.()
      assert {:ok, %{rows: [[2]], done: true}} = NIF.stmt_multi_step(insert, 10)
      assert [:ok, {:error, :statement_mid_run}] = [NIF.stmt_finalize(insert), run.()]
      assert :ok = NIF.blob_close(blob)
      {:ok, read} = NIF.stmt_prepare(conn, "SELECT n FROM w")
      {:row, _} = NIF.stmt_step(read)
      assert :ok = run.()
      assert {:ok, %{rows: [[1], [2]], done: true}} = NIF.stmt_multi_step(read, 10)
      assert :ok = NIF.stmt_finalize(read)
      assert {:ok, %{rows: [[1, 1]]}} = NIF.query(conn, "SELECT * FROM r", [])
    end
  end

  defp fk_target(conn, deferral, parents) do
    NIF.execute_batch(conn, """
    DROP TABLE IF EXISTS sess_fk_c; DROP TABLE IF EXISTS sess_fk_p; DROP TABLE IF EXISTS sess_fk_u;
    CREATE TABLE sess_fk_p (id INTEGER PRIMARY KEY); CREATE TABLE sess_fk_u (id INTEGER PRIMARY KEY, pid);
    CREATE TABLE sess_fk_c (id INTEGER PRIMARY KEY, pid INTEGER REFERENCES sess_fk_p(id) #{deferral});
    INSERT OR IGNORE INTO sess_fk_p SELECT value FROM json_each('[#{Enum.join(parents, ",")}]');
    """)
  end

  defp changeset_for(table, rows) do
    {:ok, src} = NIF.open_in_memory(":memory:")
    :ok = NIF.execute_batch(src, "CREATE TABLE #{table} (id INTEGER PRIMARY KEY, pid);")
    {:ok, session} = NIF.session_new(src)
    :ok = NIF.session_attach(session, table)
    for row <- rows, do: {:ok, 1} = NIF.execute(src, "INSERT INTO #{table} VALUES (?, ?)", row)
    {:ok, changeset} = NIF.session_changeset(session)
    :ok = NIF.session_delete(session)
    :ok = NIF.close(src)
    changeset
  end

  test "session_new on closed connection returns error" do
    {:ok, conn} = NIF.open_in_memory(":memory:")
    NIF.close(conn)

    assert {:error, _} = NIF.session_new(conn)
  end

  test "changeset_apply on closed connection returns error" do
    {:ok, conn} = NIF.open_in_memory(":memory:")
    NIF.close(conn)

    assert {:error, _} = NIF.changeset_apply(conn, <<>>, :omit)
  end

  test "a :transaction deny stops an apply on a connection that can write, not on a read-only one or one with query_only on" do
    {:ok, read_only} = Xqlite.open_in_memory_readonly()
    [{:ok, writable}, {:ok, query_only}] = for _ <- 1..2, do: NIF.open_in_memory(":memory:")
    :ok = NIF.execute_batch(query_only, "PRAGMA query_only = 1;")
    conns = [writable, read_only, query_only]
    for conn <- conns, do: :ok = Xqlite.set_authorizer(conn, [:transaction])
    answers = Enum.map(conns, &NIF.changeset_apply(&1, "", :omit))
    assert [{:error, {:authorization_denied, %{code: 23}}}, :ok, :ok] = answers
    for conn <- conns, do: :ok = NIF.close(conn)
  end

  # Regression: a session whose *connection* is closed while the session is
  # still live. Ops must hold the connection Mutex, see it closed, and fail
  # cleanly. Explicit delete after the fact must not crash the VM: a session
  # registers no internal Vdbe, so sqlite3_close already freed the db —
  # session_delete must detect the closed connection and leak the session
  # object rather than call sqlite3session_delete on freed memory. Guards the
  # A2 close-order use-after-free fix.
  test "session ops on a connection closed after open fail cleanly and delete is safe" do
    {:ok, conn} = NIF.open_in_memory(":memory:")
    {:ok, session} = NIF.session_new(conn)
    :ok = NIF.close(conn)

    assert {:error, _} = NIF.session_attach(session, :all)
    assert {:error, _} = NIF.session_changeset(session)
    assert {:error, _} = NIF.session_patchset(session)

    assert :ok = NIF.session_delete(session)
  end
end
