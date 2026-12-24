defmodule Xqlite.NIF.TransactionTest do
  use ExUnit.Case, async: true

  import Xqlite.TestUtil, only: [connection_openers: 0, find_opener_mfa!: 1]

  alias XqliteNIF, as: NIF

  @simple_tx_table "CREATE TABLE tx_test (id INTEGER PRIMARY KEY, name TEXT);"

  @drop_name "ALTER TABLE tx_test DROP COLUMN name"
  @other_changes [
    "CREATE INDEX tx_id ON tx_test (id)",
    "ALTER TABLE tx_test ADD COLUMN extra",
    "ALTER TABLE tx_test ADD CONSTRAINT tx_id_set CHECK (id > 0)",
    "ALTER TABLE tx_test ALTER COLUMN id SET NOT NULL"
  ]

  @savepoint_table_setup ~S"""
  CREATE TABLE savepoint_test (
    id INTEGER PRIMARY KEY,
    val TEXT NOT NULL
  );
  INSERT INTO savepoint_test (id, val) VALUES (1, 'one');
  """

  # Defined at module level as they are used across iterations of the loop
  defp query_savepoint_test_row(conn, id) do
    sql = "SELECT id, val FROM savepoint_test WHERE id = ?1;"
    NIF.query(conn, sql, [id])
  end

  defp assert_savepoint_record_present(conn, id, expected_val) do
    expected_result = {:ok, %{columns: ["id", "val"], rows: [[id, expected_val]], num_rows: 1}}
    assert expected_result == query_savepoint_test_row(conn, id)
  end

  defp assert_savepoint_record_missing(conn, id) do
    expected_result = {:ok, %{columns: ["id", "val"], rows: [], num_rows: 0}}
    assert expected_result == query_savepoint_test_row(conn, id)
  end

  defp hold(conn, :read_blob), do: NIF.blob_open(conn, "main", "tx_test", "name", 1, true)
  defp hold(conn, :write_blob), do: NIF.blob_open(conn, "main", "tx_test", "name", 1, false)

  defp hold(conn, sql) do
    {:ok, stmt} = NIF.stmt_prepare(conn, sql)
    {:row, _} = NIF.stmt_step(stmt)
    {:ok, stmt}
  end

  # A bare match on the held tuple is dropped by the compiler as one that
  # cannot fail, and a garbage collection then finalizes the handle mid-test.
  defp release({:ok, blob}, kind) when kind in [:read_blob, :write_blob],
    do: NIF.blob_close(blob)

  defp release({:ok, stmt}, _sql), do: NIF.stmt_finalize(stmt)

  defp answer_kind({:ok, _}), do: :ok
  defp answer_kind({:error, {:database_locked, %{code: 6}}}), do: :database_locked
  defp answer_kind({:error, {:schema_changed, %{code: 17}}}), do: :schema_changed

  for {type_tag, prefix, _opener_mfa_ignored_here} <- connection_openers() do
    describe "using #{prefix}" do
      @describetag type_tag

      setup context do
        {mod, fun, args} = find_opener_mfa!(context)
        assert {:ok, conn} = apply(mod, fun, args)
        on_exit(fn -> NIF.close(conn) end)
        {:ok, conn: conn}
      end

      setup %{conn: conn} do
        assert {:ok, 0} = NIF.execute(conn, @simple_tx_table, [])
        :ok
      end

      test "insert a record and commit transaction", %{conn: conn} do
        assert :ok = NIF.begin(conn)

        assert {:ok, 1} =
                 NIF.execute(
                   conn,
                   "INSERT INTO tx_test (id, name) VALUES (100, 'Committed');",
                   []
                 )

        assert :ok = NIF.commit(conn)

        assert {:ok, %{rows: [[100, "Committed"]], num_rows: 1}} =
                 NIF.query(conn, "SELECT * FROM tx_test where id = 100;", [])
      end

      test "insert a record and rollback transaction", %{conn: conn} do
        assert :ok = NIF.begin(conn)

        assert {:ok, 1} =
                 NIF.execute(
                   conn,
                   "INSERT INTO tx_test (id, name) VALUES (101, 'Rolled Back');",
                   []
                 )

        assert :ok = NIF.rollback(conn)

        assert {:ok, %{rows: [], num_rows: 0}} =
                 NIF.query(conn, "SELECT * FROM tx_test where id = 101;", [])
      end

      test "commit and rollback with no transaction open answer :no_transaction", %{conn: conn} do
        for close <- [&NIF.commit/1, &NIF.rollback/1, &Xqlite.commit/1, &Xqlite.rollback/1],
            do: assert({:error, :no_transaction} = close.(conn))

        sql = "BEGIN; INSERT OR ROLLBACK INTO tx_test VALUES (1, 'a'), (1, 'b')"
        assert {:error, {:constraint_violation, %{}}} = NIF.execute_batch(conn, sql)
        assert {:error, :no_transaction} = Xqlite.commit(conn)
      end

      test "begin within begin fails", %{conn: conn} do
        assert :ok = NIF.begin(conn)
        assert {:error, {:sqlite_failure, %{code: 1, extended_code: 1}}} = NIF.begin(conn)
        assert :ok = NIF.rollback(conn)
      end

      test "a commit a deferred key fails leaves the transaction open", %{conn: conn} do
        {:ok, _} = NIF.register_rollback_hook(conn, self(), nil)
        ddl = "CREATE TABLE ch(p REFERENCES tx_test DEFERRABLE INITIALLY DEFERRED)"
        :ok = NIF.execute_batch(conn, ddl <> "; BEGIN; INSERT INTO ch VALUES (7)")

        assert {:error, {:constraint_violation, %{kind: :constraint_foreign_key}}} =
                 NIF.commit(conn)

        {:ok, 1} = NIF.execute(conn, "INSERT INTO tx_test VALUES (7, 'p')", [])
        assert :ok = NIF.commit(conn)
        assert {:ok, %{rows: [[1]]}} = NIF.query(conn, "SELECT count(*) FROM ch", [])
        refute_receive {:xqlite_rollback, _}, 100
      end

      for kind <- ["UPDATE tx_test SET id = 2 RETURNING 1", :write_blob] do
        test "a #{kind} mid-run is answered :statement_mid_run", %{conn: conn} do
          :ok = NIF.execute_batch(conn, "INSERT INTO tx_test VALUES (1, 'a'); SAVEPOINT sp")
          holder = hold(conn, unquote(kind))
          assert {:error, :statement_mid_run} = Xqlite.commit(conn)
          assert {:error, :statement_mid_run} = Xqlite.release_savepoint(conn, "sp")
          assert {:error, :statement_mid_run} = Xqlite.savepoint(conn, "next")
          assert :ok = Xqlite.rollback_to_savepoint(conn, "sp")
          assert :ok = Xqlite.rollback(conn)
          assert {:ok, true} = NIF.autocommit(conn)
          assert :ok = release(holder, unquote(kind))
        end
      end

      for kind <- ["SELECT id FROM tx_test", :read_blob] do
        test "a #{kind} mid-run lets commit run", %{conn: conn} do
          :ok = NIF.execute_batch(conn, "INSERT INTO tx_test VALUES (1, 'a'); BEGIN")
          holder = hold(conn, unquote(kind))
          assert :ok = Xqlite.commit(conn)
          assert :ok = release(holder, unquote(kind))
        end
      end

      # What the other changes answer, and what a read answers after the stopped DROP COLUMN.
      for {kind, change, read} <- [
            {"UPDATE tx_test SET id = 2 RETURNING 1", :database_locked, :schema_changed},
            {:write_blob, :database_locked, :schema_changed},
            {"INSERT INTO other VALUES (2), (3) RETURNING a", :ok, :schema_changed},
            {"SELECT id FROM tx_test", :ok, :ok},
            {:read_blob, :ok, :ok}
          ] do
        test "a #{kind} mid-run stops a schema change of a table it writes, and any DROP COLUMN",
             %{conn: conn} do
          :ok = NIF.execute_batch(conn, "CREATE TABLE other (a)")
          {:ok, 1} = NIF.execute(conn, "INSERT INTO tx_test VALUES (1, 'a')", [])
          holder = hold(conn, unquote(kind))

          for sql <- @other_changes do
            assert {sql, unquote(change)} == {sql, answer_kind(Xqlite.execute(conn, sql))}
          end

          assert :database_locked == answer_kind(Xqlite.execute(conn, @drop_name))
          assert unquote(read) == answer_kind(Xqlite.query(conn, "SELECT a FROM other"))
          assert :ok = release(holder, unquote(kind))
          assert :ok == answer_kind(Xqlite.execute(conn, @drop_name))
        end
      end

      test "begin with explicit :deferred mode", %{conn: conn} do
        assert :ok = NIF.begin(conn, :deferred)

        assert {:ok, 1} =
                 NIF.execute(
                   conn,
                   "INSERT INTO tx_test (id, name) VALUES (200, 'deferred');",
                   []
                 )

        assert :ok = NIF.commit(conn)

        assert {:ok, %{rows: [[200, "deferred"]], num_rows: 1}} =
                 NIF.query(conn, "SELECT * FROM tx_test WHERE id = 200;", [])
      end

      test "begin with :immediate mode", %{conn: conn} do
        assert :ok = NIF.begin(conn, :immediate)

        assert {:ok, 1} =
                 NIF.execute(
                   conn,
                   "INSERT INTO tx_test (id, name) VALUES (201, 'immediate');",
                   []
                 )

        assert :ok = NIF.commit(conn)

        assert {:ok, %{rows: [[201, "immediate"]], num_rows: 1}} =
                 NIF.query(conn, "SELECT * FROM tx_test WHERE id = 201;", [])
      end

      test "begin with :exclusive mode", %{conn: conn} do
        assert :ok = NIF.begin(conn, :exclusive)

        assert {:ok, 1} =
                 NIF.execute(
                   conn,
                   "INSERT INTO tx_test (id, name) VALUES (202, 'exclusive');",
                   []
                 )

        assert :ok = NIF.commit(conn)

        assert {:ok, %{rows: [[202, "exclusive"]], num_rows: 1}} =
                 NIF.query(conn, "SELECT * FROM tx_test WHERE id = 202;", [])
      end

      test "begin with :immediate mode and rollback", %{conn: conn} do
        assert :ok = NIF.begin(conn, :immediate)

        assert {:ok, 1} =
                 NIF.execute(
                   conn,
                   "INSERT INTO tx_test (id, name) VALUES (203, 'rollback_imm');",
                   []
                 )

        assert :ok = NIF.rollback(conn)

        assert {:ok, %{rows: [], num_rows: 0}} =
                 NIF.query(conn, "SELECT * FROM tx_test WHERE id = 203;", [])
      end

      test "begin with invalid mode returns error", %{conn: conn} do
        assert {:error, {:invalid_transaction_mode, :bogus}} = NIF.begin(conn, :bogus)
      end

      test "transaction_status returns false outside transaction", %{conn: conn} do
        assert {:ok, false} = NIF.transaction_status(conn)
      end

      test "transaction_status returns true inside transaction", %{conn: conn} do
        assert :ok = NIF.begin(conn)
        assert {:ok, true} = NIF.transaction_status(conn)
        assert :ok = NIF.rollback(conn)
      end

      test "a transaction outlives the process that began it", %{conn: conn} do
        {pid, ref} =
          spawn_monitor(fn ->
            :ok = Xqlite.begin(conn, :immediate)
            {:ok, _} = Xqlite.execute(conn, "INSERT INTO tx_test (id) VALUES (1)")
            Process.exit(self(), :kill)
          end)

        assert_receive {:DOWN, ^ref, :process, ^pid, :killed}, 5_000
        assert {:ok, false} = Xqlite.autocommit(conn)
        assert {:ok, %{changes: 1}} = Xqlite.execute(conn, "INSERT INTO tx_test VALUES (2, 0)")
        assert {:ok, false} = Xqlite.autocommit(conn)
        assert :ok = Xqlite.rollback(conn)
        assert {:ok, %{rows: []}} = NIF.query(conn, "SELECT id FROM tx_test", [])
      end

      test "transaction_status returns false after commit", %{conn: conn} do
        assert :ok = NIF.begin(conn)
        assert {:ok, true} = NIF.transaction_status(conn)
        assert :ok = NIF.commit(conn)
        assert {:ok, false} = NIF.transaction_status(conn)
      end

      test "transaction_status returns false after rollback", %{conn: conn} do
        assert :ok = NIF.begin(conn)
        assert {:ok, true} = NIF.transaction_status(conn)
        assert :ok = NIF.rollback(conn)
        assert {:ok, false} = NIF.transaction_status(conn)
      end

      setup %{conn: conn} do
        assert :ok = NIF.execute_batch(conn, @savepoint_table_setup)
        :ok
      end

      test "rollback_to_savepoint reverts changes", %{conn: conn} do
        assert_savepoint_record_present(conn, 1, "one")
        assert :ok = NIF.begin(conn)
        assert {:ok, 1} = NIF.execute(conn, "INSERT INTO savepoint_test VALUES (2, 'two')", [])
        assert_savepoint_record_present(conn, 2, "two")
        assert :ok = NIF.savepoint(conn, "sp1")

        assert {:ok, 1} =
                 NIF.execute(conn, "INSERT INTO savepoint_test VALUES (3, 'three')", [])

        assert_savepoint_record_present(conn, 3, "three")
        assert :ok = NIF.rollback_to_savepoint(conn, "sp1")
        assert_savepoint_record_missing(conn, 3)
        assert_savepoint_record_present(conn, 2, "two")
        assert :ok = NIF.commit(conn)
        assert_savepoint_record_present(conn, 1, "one")
        assert_savepoint_record_present(conn, 2, "two")
        assert_savepoint_record_missing(conn, 3)
      end

      test "release_savepoint incorporates changes", %{conn: conn} do
        assert_savepoint_record_present(conn, 1, "one")
        assert :ok = NIF.begin(conn)
        assert {:ok, 1} = NIF.execute(conn, "INSERT INTO savepoint_test VALUES (2, 'two')", [])
        assert_savepoint_record_present(conn, 2, "two")
        assert :ok = NIF.savepoint(conn, "sp1")

        assert {:ok, 1} =
                 NIF.execute(conn, "INSERT INTO savepoint_test VALUES (3, 'three')", [])

        assert_savepoint_record_present(conn, 3, "three")
        assert :ok = NIF.release_savepoint(conn, "sp1")
        assert_savepoint_record_present(conn, 3, "three")
        assert_savepoint_record_present(conn, 2, "two")
        assert :ok = NIF.commit(conn)
        assert_savepoint_record_present(conn, 1, "one")
        assert_savepoint_record_present(conn, 2, "two")
        assert_savepoint_record_present(conn, 3, "three")
      end

      test "rollback_to_savepoint after release fails", %{conn: conn} do
        assert :ok = NIF.begin(conn)
        assert :ok = NIF.savepoint(conn, "sp1")
        assert :ok = NIF.release_savepoint(conn, "sp1")

        assert {:error, {:sqlite_failure, %{code: 1, extended_code: 1}}} =
                 NIF.rollback_to_savepoint(conn, "sp1")

        assert :ok = NIF.rollback(conn)
      end
    end
  end

  test "isolated: savepoint without active transaction succeeds (implicitly starts one)" do
    {:ok, conn} = NIF.open_in_memory(":memory:")
    {:ok, 0} = NIF.execute(conn, "CREATE TABLE sp_no_tx (id INTEGER)", [])

    assert :ok = NIF.savepoint(conn, "sp_implicit")
    assert {:ok, 1} = NIF.execute(conn, "INSERT INTO sp_no_tx VALUES (1)", [])
    assert :ok = NIF.release_savepoint(conn, "sp_implicit")

    assert {:ok, %{rows: [[1]], num_rows: 1}} =
             NIF.query(conn, "SELECT id FROM sp_no_tx", [])

    NIF.close(conn)
  end

  test "isolated: savepoint with apostrophe in name" do
    {:ok, conn} = NIF.open_in_memory(":memory:")
    :ok = NIF.begin(conn)
    assert :ok = NIF.savepoint(conn, "it's a savepoint")
    assert :ok = NIF.release_savepoint(conn, "it's a savepoint")
    :ok = NIF.rollback(conn)
    NIF.close(conn)
  end

  test "isolated: savepoint with spaces in name" do
    {:ok, conn} = NIF.open_in_memory(":memory:")
    :ok = NIF.begin(conn)
    assert :ok = NIF.savepoint(conn, "my save point")
    assert :ok = NIF.release_savepoint(conn, "my save point")
    :ok = NIF.rollback(conn)
    NIF.close(conn)
  end

  test "isolated: savepoint with unicode in name" do
    {:ok, conn} = NIF.open_in_memory(":memory:")
    :ok = NIF.begin(conn)
    assert :ok = NIF.savepoint(conn, "savepoint_éàü")
    assert :ok = NIF.release_savepoint(conn, "savepoint_éàü")
    :ok = NIF.rollback(conn)
    NIF.close(conn)
  end

  test "isolated: savepoint with double quotes in name" do
    {:ok, conn} = NIF.open_in_memory(":memory:")
    :ok = NIF.begin(conn)
    assert :ok = NIF.savepoint(conn, "sp with \"quotes\"")
    assert :ok = NIF.release_savepoint(conn, "sp with \"quotes\"")
    :ok = NIF.rollback(conn)
    NIF.close(conn)
  end
end
