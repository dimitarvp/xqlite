defmodule Xqlite.NIF.BackupProgressTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  import Xqlite.TestUtil, only: [connection_openers: 0, find_opener_mfa!: 1, tmp_db_path: 1]

  alias XqliteNIF, as: NIF

  for {type_tag, prefix, _opener_mfa} <- connection_openers() do
    describe "backup_with_progress using #{prefix}" do
      @describetag type_tag

      setup context do
        {mod, fun, args} = find_opener_mfa!(context)
        assert {:ok, conn} = apply(mod, fun, args)

        backup_path = tmp_db_path("bkp")

        on_exit(fn -> NIF.close(conn) end)

        {:ok, conn: conn, backup_path: backup_path}
      end

      test "sends progress messages to pid", %{conn: conn, backup_path: path} do
        :ok =
          NIF.execute_batch(conn, "CREATE TABLE bkp_prog (id INTEGER PRIMARY KEY, data TEXT);")

        for i <- 1..100 do
          {:ok, 1} =
            NIF.execute(conn, "INSERT INTO bkp_prog VALUES (?1, ?2)", [
              i,
              String.duplicate("x", 200)
            ])
        end

        {:ok, token} = NIF.create_cancel_token()
        assert :ok = NIF.backup_with_progress(conn, "main", path, self(), 5, [token], nil)

        assert_received {:xqlite_backup_progress, %{status: :copied, total: total} = progress}
        assert is_integer(progress.remaining) and total > 0
      end

      test "final progress message has remaining == 0", %{conn: conn, backup_path: path} do
        :ok =
          NIF.execute_batch(conn, "CREATE TABLE bkp_fin (id INTEGER PRIMARY KEY, data TEXT);")

        for i <- 1..50 do
          {:ok, 1} =
            NIF.execute(conn, "INSERT INTO bkp_fin VALUES (?1, ?2)", [
              i,
              String.duplicate("y", 100)
            ])
        end

        {:ok, token} = NIF.create_cancel_token()
        :ok = NIF.backup_with_progress(conn, "main", path, self(), 5, [token], nil)

        messages = drain_progress_messages()
        assert length(messages) >= 1

        {last_remaining, last_pagecount} = List.last(messages)
        assert last_remaining == 0
        assert last_pagecount > 0
      end

      test "progress remaining decreases over time", %{conn: conn, backup_path: path} do
        :ok =
          NIF.execute_batch(conn, "CREATE TABLE bkp_dec (id INTEGER PRIMARY KEY, data TEXT);")

        for i <- 1..200 do
          {:ok, 1} =
            NIF.execute(conn, "INSERT INTO bkp_dec VALUES (?1, ?2)", [
              i,
              String.duplicate("z", 500)
            ])
        end

        {:ok, token} = NIF.create_cancel_token()
        :ok = NIF.backup_with_progress(conn, "main", path, self(), 2, [token], nil)

        messages = drain_progress_messages()
        assert length(messages) >= 2

        remaining_values = Enum.map(messages, fn {r, _} -> r end)
        pairs = Enum.zip(remaining_values, tl(remaining_values))
        assert Enum.all?(pairs, fn {a, b} -> a >= b end)
      end

      test "pagecount is consistent across progress messages", %{conn: conn, backup_path: path} do
        :ok =
          NIF.execute_batch(conn, "CREATE TABLE bkp_pc (id INTEGER PRIMARY KEY, data TEXT);")

        for i <- 1..100 do
          {:ok, 1} =
            NIF.execute(conn, "INSERT INTO bkp_pc VALUES (?1, ?2)", [
              i,
              String.duplicate("w", 300)
            ])
        end

        {:ok, token} = NIF.create_cancel_token()
        :ok = NIF.backup_with_progress(conn, "main", path, self(), 3, [token], nil)

        messages = drain_progress_messages()
        pagecounts = messages |> Enum.map(fn {_, pc} -> pc end) |> Enum.uniq()

        assert length(pagecounts) == 1
      end

      test "backup file contains correct data", %{conn: conn, backup_path: path} do
        :ok =
          NIF.execute_batch(conn, "CREATE TABLE bkp_data (id INTEGER PRIMARY KEY, val TEXT);")

        {:ok, 1} = NIF.execute(conn, "INSERT INTO bkp_data VALUES (1, 'alpha')", [])
        {:ok, 1} = NIF.execute(conn, "INSERT INTO bkp_data VALUES (2, 'beta')", [])
        {:ok, 1} = NIF.execute(conn, "INSERT INTO bkp_data VALUES (3, 'gamma')", [])

        {:ok, token} = NIF.create_cancel_token()
        :ok = NIF.backup_with_progress(conn, "main", path, self(), 10, [token], nil)

        {:ok, verify_conn} = NIF.open_readonly(path)

        assert {:ok, %{rows: [[1, "alpha"], [2, "beta"], [3, "gamma"]], num_rows: 3}} =
                 NIF.query(verify_conn, "SELECT * FROM bkp_data ORDER BY id", [])

        NIF.close(verify_conn)
      end

      test "large backup preserves all rows", %{conn: conn, backup_path: path} do
        :ok =
          NIF.execute_batch(
            conn,
            "CREATE TABLE bkp_large (id INTEGER PRIMARY KEY, data TEXT);"
          )

        for i <- 1..1000 do
          {:ok, 1} =
            NIF.execute(conn, "INSERT INTO bkp_large VALUES (?1, ?2)", [i, "row_#{i}"])
        end

        {:ok, token} = NIF.create_cancel_token()
        :ok = NIF.backup_with_progress(conn, "main", path, self(), 10, [token], nil)

        {:ok, verify_conn} = NIF.open_readonly(path)

        assert {:ok, %{rows: [[1000]]}} =
                 NIF.query(verify_conn, "SELECT COUNT(*) FROM bkp_large", [])

        assert {:ok, %{rows: [[1, "row_1"]]}} =
                 NIF.query(verify_conn, "SELECT * FROM bkp_large WHERE id = 1", [])

        assert {:ok, %{rows: [[1000, "row_1000"]]}} =
                 NIF.query(verify_conn, "SELECT * FROM bkp_large WHERE id = 1000", [])

        NIF.close(verify_conn)
      end

      test "cancellation returns :operation_cancelled", %{conn: conn, backup_path: path} do
        :ok =
          NIF.execute_batch(
            conn,
            "CREATE TABLE bkp_cancel (id INTEGER PRIMARY KEY, data TEXT);"
          )

        for i <- 1..500 do
          {:ok, 1} =
            NIF.execute(conn, "INSERT INTO bkp_cancel VALUES (?1, ?2)", [
              i,
              String.duplicate("c", 1000)
            ])
        end

        {:ok, token} = NIF.create_cancel_token()

        :ok = NIF.cancel_operation(token)

        assert {:error, :operation_cancelled} =
                 NIF.backup_with_progress(conn, "main", path, self(), 1, [token], nil)

        refute File.exists?(path)
      end

      test "cancellation mid-backup via async cancel", %{conn: conn, backup_path: path} do
        :ok = NIF.execute_batch(conn, "CREATE TABLE bkp_async AS SELECT zeroblob(12e6) AS v;")
        {:ok, token} = NIF.create_cancel_token()
        args = [conn, "main", path, self(), 1, [token], nil]
        task = Task.async(NIF, :backup_with_progress, args)
        assert_receive {:xqlite_backup_progress, %{status: :copied}}, 5_000
        :ok = NIF.cancel_operation(token)
        assert {:error, :operation_cancelled} = Task.await(task, 5000)
        assert {:error, :no_pages} = NIF.restore(conn, "main", path)
      end

      test "a blocked step says :busy and answers what backup/3 answers",
           %{conn: conn, backup_path: path} do
        :ok = NIF.execute_batch(conn, "BEGIN IMMEDIATE")
        {:ok, token} = NIF.create_cancel_token()

        spawn(fn ->
          Process.sleep(2_000)
          NIF.cancel_operation(token)
        end)

        assert {:error, {:database_busy, %{code: code}}} = NIF.backup(conn, "main", path)

        assert {:error, {:database_busy, %{code: ^code}}} =
                 NIF.backup_with_progress(conn, "main", path, self(), 1, [token], :blocked)

        assert_received {:xqlite_backup_progress, busy}

        assert busy ==
                 %{db_name: "main", remaining: nil, total: nil, status: :busy, tag: :blocked}

        assert :ok = NIF.rollback(conn)
      end

      test "a :busy after a copied step carries that step's counts", %{backup_path: path} do
        src_path = tmp_db_path("bkp_busy_source")
        {:ok, src} = Xqlite.open(src_path, journal_mode: :delete, busy_timeout: 0)
        :ok = NIF.execute_batch(src, "CREATE TABLE t AS SELECT zeroblob(12e6) AS v;")
        me = self()
        # A reserved lock lets the first step copy; the commit after it keeps the
        # pending lock between its attempts and, in exclusive locking mode, the
        # exclusive lock after it, so the next step meets a lock either way.
        {:ok, holder} = NIF.open(src_path)

        hold =
          "PRAGMA locking_mode = EXCLUSIVE; BEGIN IMMEDIATE; INSERT INTO t VALUES (zeroblob(1))"

        :ok = NIF.execute_batch(holder, hold)

        backup =
          Task.async(fn -> NIF.backup_with_progress(src, "main", path, me, 1, [], nil) end)

        assert_receive {:xqlite_backup_progress, %{status: :copied}}, 5_000
        :ok = Xqlite.commit(holder)
        assert {:error, {:database_busy, _}} = Task.await(backup)
        assert_receive {:xqlite_backup_progress, %{status: :busy, remaining: n, total: total}}
        assert is_integer(n) and n > 0 and total > n
        Enum.each([holder, src], &NIF.close/1)
      end

      test "an extended lock code says :busy", %{conn: conn, backup_path: path} do
        dest = "file:#{path}?cache=shared"
        {:ok, writer} = NIF.open(dest)
        :ok = NIF.execute_batch(writer, "BEGIN IMMEDIATE")
        answer = NIF.backup_with_progress(conn, "main", dest, self(), 1, [], nil)
        assert {:error, {:database_locked, %{code: 262}}} = answer
        assert_received {:xqlite_backup_progress, %{status: :busy, remaining: nil, total: nil}}
        NIF.close(writer)
      end

      property "step counts outside 1..2^31-1 are rejected", %{conn: conn, backup_path: path} do
        assert :ok =
                 Xqlite.backup_with_progress(conn, path, self(), pages_per_step: 2_147_483_647)

        File.rm!(path)

        big = map(integer(0..300), &(2_147_483_647 + 2 ** &1))
        small = map(integer(0..300), &(1 - 2 ** &1))
        halves = map(integer(), &(&1 / 2))

        check all(pages <- one_of([big, small, halves, atom(:alphanumeric)]), max_runs: 2000) do
          assert {:error, {:invalid_pages_per_step, ^pages}} =
                   Xqlite.backup_with_progress(conn, path, self(), pages_per_step: pages)

          refute File.exists?(path)
        end
      end

      test "pages_per_step 1 produces many progress messages", %{conn: conn, backup_path: path} do
        :ok =
          NIF.execute_batch(conn, "CREATE TABLE bkp_pps1 (id INTEGER PRIMARY KEY, data TEXT);")

        for i <- 1..100 do
          {:ok, 1} =
            NIF.execute(conn, "INSERT INTO bkp_pps1 VALUES (?1, ?2)", [
              i,
              String.duplicate("e", 200)
            ])
        end

        {:ok, token} = NIF.create_cancel_token()
        :ok = NIF.backup_with_progress(conn, "main", path, self(), 1, [token], nil)

        message_count = length(drain_progress_messages())
        assert message_count >= 3 and message_count <= 20
      end

      test "large pages_per_step completes in fewer messages", %{conn: conn, backup_path: path} do
        :ok =
          NIF.execute_batch(
            conn,
            "CREATE TABLE bkp_pps100 (id INTEGER PRIMARY KEY, data TEXT);"
          )

        for i <- 1..50 do
          {:ok, 1} = NIF.execute(conn, "INSERT INTO bkp_pps100 VALUES (?1, ?2)", [i, "small"])
        end

        {:ok, token} = NIF.create_cancel_token()
        :ok = NIF.backup_with_progress(conn, "main", path, self(), 1000, [token], nil)

        messages = drain_progress_messages()
        assert length(messages) >= 1
        assert length(messages) <= 3
      end

      test "with no pages_per_step a step copies 100 pages", %{conn: conn, backup_path: path} do
        :ok =
          NIF.execute_batch(
            conn,
            "CREATE TABLE bd (d); INSERT INTO bd VALUES (zeroblob(1000000));"
          )

        assert {:ok, %{rows: [[pages]]}} = NIF.query(conn, "PRAGMA page_count", [])
        assert :ok = Xqlite.backup_with_progress(conn, path, self())
        assert length(drain_progress_messages()) == div(pages + 99, 100)
      end

      test "invalid dest_path returns error", %{conn: conn} do
        {:ok, token} = NIF.create_cancel_token()

        assert {:error, _} =
                 NIF.backup_with_progress(
                   conn,
                   "main",
                   "/no/such/dir/backup.db",
                   self(),
                   10,
                   [token],
                   nil
                 )
      end

      test "invalid db_name returns error", %{conn: conn, backup_path: path} do
        {:ok, token} = NIF.create_cancel_token()

        assert {:error, _} =
                 NIF.backup_with_progress(
                   conn,
                   "nonexistent_database",
                   path,
                   self(),
                   10,
                   [token],
                   nil
                 )
      end

      test "empty database backup succeeds", %{conn: conn, backup_path: path} do
        {:ok, token} = NIF.create_cancel_token()
        assert :ok = NIF.backup_with_progress(conn, "main", path, self(), 10, [token], nil)

        assert File.exists?(path)
        assert File.stat!(path).size > 0

        message_count = length(drain_progress_messages())
        assert message_count >= 1 and message_count <= 3
      end

      # A non-positive pages_per_step is out of the `pos_integer()` contract.
      # `sqlite3_backup_step(0)` copies nothing yet reports "more", so an
      # unguarded loop would spin forever, pin the connection, and flood the
      # pid. The NIF must reject it at the boundary with a structured error
      # BEFORE the loop — not hang. (This test returns instantly; if the guard
      # regressed, the pages_per_step: 0 call would never return.)
      test "non-positive pages_per_step is rejected, not spun on", %{
        conn: conn,
        backup_path: path
      } do
        :ok =
          NIF.execute_batch(conn, "CREATE TABLE bkp_pps0 (id INTEGER PRIMARY KEY, v TEXT);")

        for i <- 1..50 do
          {:ok, 1} = NIF.execute(conn, "INSERT INTO bkp_pps0 VALUES (?1, ?2)", [i, "row"])
        end

        {:ok, token} = NIF.create_cancel_token()

        assert {:error, {:invalid_pages_per_step, 0}} =
                 NIF.backup_with_progress(conn, "main", path, self(), 0, [token], nil)

        assert {:error, {:invalid_pages_per_step, -1}} =
                 NIF.backup_with_progress(conn, "main", path, self(), -1, [token], nil)

        refute_received {:xqlite_backup_progress, _}
      end
    end
  end

  test "backup_with_progress on closed connection returns error" do
    {:ok, conn} = NIF.open_in_memory(":memory:")
    NIF.close(conn)
    {:ok, token} = NIF.create_cancel_token()

    assert {:error, _} =
             NIF.backup_with_progress(
               conn,
               "main",
               "/tmp/xqlite_closed.db",
               self(),
               10,
               [token],
               nil
             )
  end

  test "dead subscriber pid does not crash the NIF mid-backup" do
    {:ok, conn} = NIF.open_in_memory(":memory:")

    on_exit(fn ->
      NIF.close(conn)
    end)

    :ok =
      NIF.execute_batch(
        conn,
        "CREATE TABLE bkp_dead (id INTEGER PRIMARY KEY, data TEXT);"
      )

    for i <- 1..200 do
      {:ok, 1} =
        NIF.execute(conn, "INSERT INTO bkp_dead VALUES (?1, ?2)", [
          i,
          String.duplicate("z", 400)
        ])
    end

    dest = tmp_db_path("bkp_dead")

    dead = spawn(fn -> :ok end)
    ref = Process.monitor(dead)
    receive do: ({:DOWN, ^ref, :process, ^dead, _} -> :ok)

    {:ok, token} = NIF.create_cancel_token()

    # Tiny pages_per_step so we fire the send repeatedly against a dead pid.
    # Every send must be a no-op; the backup must complete.
    assert :ok = NIF.backup_with_progress(conn, "main", dest, dead, 1, [token], nil)

    assert File.exists?(dest)
    assert File.stat!(dest).size > 0
  end

  test "GenServer-like process forwards backup_progress events" do
    {:ok, conn} = NIF.open_in_memory(":memory:")

    on_exit(fn ->
      NIF.close(conn)
    end)

    :ok =
      NIF.execute_batch(
        conn,
        "CREATE TABLE bkp_fwd (id INTEGER PRIMARY KEY, data TEXT);"
      )

    for i <- 1..50 do
      {:ok, 1} =
        NIF.execute(conn, "INSERT INTO bkp_fwd VALUES (?1, ?2)", [i, "row_#{i}"])
    end

    dest = tmp_db_path("bkp_fwd")

    test_pid = self()

    forwarder =
      spawn(fn ->
        forwarder_loop(test_pid)
      end)

    {:ok, token} = NIF.create_cancel_token()
    :ok = NIF.backup_with_progress(conn, "main", dest, forwarder, 5, [token], nil)

    assert_receive {:forwarded_backup_progress,
                    {:xqlite_backup_progress, %{remaining: remaining, total: pagecount}}},
                   2_000

    assert is_integer(remaining) and remaining >= 0
    assert is_integer(pagecount) and pagecount > 0
  end

  defp forwarder_loop(target) do
    receive do
      {:xqlite_backup_progress, _} = event ->
        send(target, {:forwarded_backup_progress, event})
        forwarder_loop(target)
    end
  end

  defp drain_progress_messages do
    drain_progress_messages([])
  end

  defp drain_progress_messages(acc) do
    receive do
      {:xqlite_backup_progress, %{remaining: remaining, total: pagecount}} ->
        drain_progress_messages([{remaining, pagecount} | acc])
    after
      2000 ->
        Enum.reverse(acc)
    end
  end
end
