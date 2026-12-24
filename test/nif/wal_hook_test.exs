defmodule Xqlite.NIF.WalHookTest do
  # File-backed DB required — WAL mode is a no-op for in-memory / temp
  # anonymous databases, so no wal_hook would ever fire there.
  use ExUnit.Case, async: true

  import Xqlite.TestUtil, only: [tmp_db_path: 1]

  alias XqliteNIF, as: NIF

  setup do
    path = tmp_db_path("walhook")

    {:ok, conn} = NIF.open(path)
    {:ok, _} = NIF.set_pragma(conn, "journal_mode", "WAL")

    {:ok, path: path, conn: conn}
  end

  test "register / unregister returns handle and is idempotent", %{conn: conn} do
    assert {:ok, h} = NIF.register_wal_hook(conn, self(), nil)
    assert is_integer(h) and h > 0
    assert :ok = NIF.unregister_wal_hook(conn, h)
    # Idempotent: same handle, second unregister still :ok.
    assert :ok = NIF.unregister_wal_hook(conn, h)
    # Unknown handle: also :ok.
    assert :ok = NIF.unregister_wal_hook(conn, 999_999)
  end

  test "single subscriber: hook fires after commit with db name and page count",
       %{conn: conn} do
    {:ok, h} = NIF.register_wal_hook(conn, self(), nil)
    :ok = NIF.execute_batch(conn, "CREATE TABLE t(id INTEGER PRIMARY KEY, v TEXT);")
    {:ok, 1} = NIF.execute(conn, "INSERT INTO t(v) VALUES (?1)", ["a"])

    assert_receive {:xqlite_wal, %{db_name: db_name, wal_pages: wal_pages}}, 500
    assert db_name == "main"
    assert is_integer(wal_pages) and wal_pages >= 0

    :ok = NIF.unregister_wal_hook(conn, h)
  end

  test "multiple commits produce multiple notifications", %{conn: conn} do
    {:ok, h} = NIF.register_wal_hook(conn, self(), nil)
    :ok = NIF.execute_batch(conn, "CREATE TABLE t(id INTEGER PRIMARY KEY);")

    # Drain the CREATE TABLE's commit notification.
    assert_receive {:xqlite_wal, %{}}, 500

    for _ <- 1..3 do
      {:ok, 1} = NIF.execute(conn, "INSERT INTO t DEFAULT VALUES", [])
    end

    for _ <- 1..3 do
      assert_receive {:xqlite_wal, %{db_name: "main"}}, 500
    end

    :ok = NIF.unregister_wal_hook(conn, h)
  end

  test "unregister stops delivery to that subscriber", %{conn: conn} do
    {:ok, h} = NIF.register_wal_hook(conn, self(), nil)
    :ok = NIF.execute_batch(conn, "CREATE TABLE t(id INTEGER PRIMARY KEY);")
    assert_receive {:xqlite_wal, %{}}, 500

    :ok = NIF.unregister_wal_hook(conn, h)

    {:ok, 1} = NIF.execute(conn, "INSERT INTO t DEFAULT VALUES", [])
    refute_receive {:xqlite_wal, _}, 100
  end

  test "two subscribers each receive every event", %{conn: conn} do
    listener_a = spawn_collector()
    listener_b = spawn_collector()

    {:ok, h_a} = NIF.register_wal_hook(conn, listener_a, nil)
    {:ok, h_b} = NIF.register_wal_hook(conn, listener_b, nil)

    :ok = NIF.execute_batch(conn, "CREATE TABLE t(id INTEGER PRIMARY KEY);")
    {:ok, 1} = NIF.execute(conn, "INSERT INTO t DEFAULT VALUES", [])
    Process.sleep(20)

    msgs_a = get_collected(listener_a)
    msgs_b = get_collected(listener_b)
    refute Enum.empty?(msgs_a)
    refute Enum.empty?(msgs_b)
    # Both should see the same number of events (each commit fans out to both).
    assert length(msgs_a) == length(msgs_b)

    :ok = NIF.unregister_wal_hook(conn, h_a)
    :ok = NIF.unregister_wal_hook(conn, h_b)
  end

  test "unregistering one subscriber leaves the other working", %{conn: conn} do
    listener_kept = spawn_collector()
    listener_removed = spawn_collector()

    {:ok, h_kept} = NIF.register_wal_hook(conn, listener_kept, nil)
    {:ok, h_removed} = NIF.register_wal_hook(conn, listener_removed, nil)

    :ok = NIF.unregister_wal_hook(conn, h_removed)

    :ok = NIF.execute_batch(conn, "CREATE TABLE t(id INTEGER PRIMARY KEY);")
    {:ok, 1} = NIF.execute(conn, "INSERT INTO t DEFAULT VALUES", [])
    Process.sleep(20)

    refute Enum.empty?(get_collected(listener_kept))
    assert get_collected(listener_removed) == []

    :ok = NIF.unregister_wal_hook(conn, h_kept)
  end

  test "dead subscriber pid does not crash the NIF or block siblings",
       %{conn: conn} do
    dead = spawn(fn -> :ok end)
    ref = Process.monitor(dead)
    receive do: ({:DOWN, ^ref, :process, ^dead, _} -> :ok)

    live = spawn_collector()

    {:ok, h_dead} = NIF.register_wal_hook(conn, dead, nil)
    {:ok, h_live} = NIF.register_wal_hook(conn, live, nil)

    :ok = NIF.execute_batch(conn, "CREATE TABLE t(id INTEGER PRIMARY KEY);")
    {:ok, 1} = NIF.execute(conn, "INSERT INTO t DEFAULT VALUES", [])
    Process.sleep(20)

    # Live subscriber must still receive its messages despite the dead
    # one in the same fan-out list.
    refute Enum.empty?(get_collected(live))

    :ok = NIF.unregister_wal_hook(conn, h_dead)
    :ok = NIF.unregister_wal_hook(conn, h_live)
  end

  test "register / unregister on a closed connection returns structured error",
       %{path: path} do
    {:ok, conn} = NIF.open(path)
    :ok = NIF.close(conn)

    assert {:error, :connection_closed} = NIF.register_wal_hook(conn, self(), nil)
    assert {:error, :connection_closed} = NIF.unregister_wal_hook(conn, 1)
  end

  test "per-connection isolation: a hook on conn A is not invoked by conn B commits",
       %{path: path} do
    {:ok, conn_b} = NIF.open(path)
    {:ok, _} = NIF.set_pragma(conn_b, "journal_mode", "WAL")
    on_exit(fn -> NIF.close(conn_b) end)

    collector_a = spawn_collector()
    {:ok, _h_b} = NIF.register_wal_hook(conn_b, self(), nil)

    :ok = NIF.execute_batch(conn_b, "CREATE TABLE t(id INTEGER PRIMARY KEY);")
    assert_receive {:xqlite_wal, %{db_name: "main"}}, 500

    assert get_collected(collector_a) == []
  end

  test "GenServer-like process forwards wal events", %{conn: conn} do
    test_pid = self()

    forwarder =
      spawn(fn ->
        forwarder_loop(test_pid)
      end)

    {:ok, h} = NIF.register_wal_hook(conn, forwarder, nil)
    :ok = NIF.execute_batch(conn, "CREATE TABLE t(id INTEGER PRIMARY KEY);")

    assert_receive {:forwarded_wal, {:xqlite_wal, %{db_name: "main"}}}, 500

    :ok = NIF.unregister_wal_hook(conn, h)
  end

  test "survives 50 rapid register/unregister cycles", %{conn: conn} do
    for _ <- 1..50 do
      {:ok, h} = NIF.register_wal_hook(conn, self(), nil)
      :ok = NIF.unregister_wal_hook(conn, h)
    end

    {:ok, h} = NIF.register_wal_hook(conn, self(), nil)
    :ok = NIF.execute_batch(conn, "CREATE TABLE t(id INTEGER PRIMARY KEY);")
    assert_receive {:xqlite_wal, %{db_name: "main"}}, 500
    :ok = NIF.unregister_wal_hook(conn, h)
  end

  test "concurrent register/unregister from multiple tasks does not crash",
       %{conn: conn} do
    tasks =
      Enum.map(1..10, fn _ ->
        Task.async(fn ->
          for _ <- 1..20 do
            {:ok, h} = NIF.register_wal_hook(conn, self(), nil)
            NIF.unregister_wal_hook(conn, h)
          end
        end)
      end)

    Task.await_many(tasks, 10_000)

    # Sanity: register one more, do a write, get an event, unregister.
    {:ok, h} = NIF.register_wal_hook(conn, self(), nil)
    :ok = NIF.execute_batch(conn, "CREATE TABLE t(id INTEGER PRIMARY KEY);")
    assert_receive {:xqlite_wal, %{db_name: "main"}}, 500
    :ok = NIF.unregister_wal_hook(conn, h)
  end

  # ---------------------------------------------------------------------------
  # wal_autocheckpoint slot conflict (see WalDispatch in wal_hook.rs)
  #
  # SQLite's wal_hook and its built-in autocheckpoint share one C-level
  # slot. Our master callback owns the slot and emulates the
  # autocheckpoint; the set_pragma NIF re-installs the master after the
  # wal_autocheckpoint PRAGMA steals the slot.
  # ---------------------------------------------------------------------------

  test "subscribers receive events on conns opened via Xqlite.open defaults" do
    # Regression: Xqlite.open applies wal_autocheckpoint in its default
    # pragmas, which used to silently evict the master wal callback.
    path = tmp_db_path("walhook_open")

    {:ok, conn} = Xqlite.open(path)
    on_exit(fn -> NIF.close(conn) end)

    {:ok, h} = NIF.register_wal_hook(conn, self(), nil)
    :ok = NIF.execute_batch(conn, "CREATE TABLE t(id INTEGER PRIMARY KEY);")
    assert_receive {:xqlite_wal, %{db_name: "main"}}, 500

    :ok = NIF.unregister_wal_hook(conn, h)
  end

  test "set_pragma(wal_autocheckpoint) after registration keeps subscribers alive",
       %{conn: conn} do
    {:ok, h} = NIF.register_wal_hook(conn, self(), nil)
    {:ok, 500} = NIF.set_pragma(conn, "wal_autocheckpoint", 500)
    {:ok, 500} = NIF.get_pragma(conn, "wal_autocheckpoint")

    :ok = NIF.execute_batch(conn, "CREATE TABLE t(id INTEGER PRIMARY KEY);")
    assert_receive {:xqlite_wal, %{db_name: "main"}}, 500

    :ok = NIF.unregister_wal_hook(conn, h)
  end

  test "a wal_autocheckpoint put naming a database is rejected, the slot kept", %{conn: conn} do
    {:ok, h} = NIF.register_wal_hook(conn, self(), nil)

    assert {:error, {:invalid_pragma_argument, %{reason: :invalid_options}}} =
             Xqlite.Pragma.put(conn, :wal_autocheckpoint, 50, db_name: "main")

    :ok = NIF.execute_batch(conn, "CREATE TABLE t(id INTEGER PRIMARY KEY);")
    assert_receive {:xqlite_wal, %{db_name: "main"}}, 500
    assert {:ok, 1000} = Xqlite.Pragma.get(conn, :wal_autocheckpoint)
    :ok = NIF.unregister_wal_hook(conn, h)
  end

  test "a rejected wal_autocheckpoint write keeps the subscribers", %{conn: conn} do
    {:ok, h} = NIF.register_wal_hook(conn, self(), nil)
    off = "SELECT 1; PRAGMA wal_autocheckpoint = 0"
    assert {:error, :multiple_statements} = NIF.query(conn, off, [])
    :ok = NIF.execute_batch(conn, "CREATE TABLE t(id INTEGER PRIMARY KEY);")
    assert_receive {:xqlite_wal, %{db_name: "main"}}, 500
    :ok = NIF.unregister_wal_hook(conn, h)
  end

  test "a raw wal_autocheckpoint statement silences subscribers until set_pragma writes it",
       %{conn: conn} do
    {:ok, h} = NIF.register_wal_hook(conn, self(), nil)
    :ok = NIF.execute_batch(conn, "PRAGMA wal_autocheckpoint = 50; CREATE TABLE t(id);")
    refute_receive {:xqlite_wal, _}, 100
    assert {:ok, 50} = NIF.set_pragma(conn, "wal_autocheckpoint", 50)
    {:ok, 1} = NIF.execute(conn, "INSERT INTO t VALUES (1)", [])
    assert_receive {:xqlite_wal, %{db_name: "main"}}, 500
    :ok = NIF.unregister_wal_hook(conn, h)
  end

  test "emulated autocheckpoint keeps the WAL bounded at the set threshold",
       %{conn: conn} do
    {:ok, h} = NIF.register_wal_hook(conn, self(), nil)
    {:ok, 2} = NIF.set_pragma(conn, "wal_autocheckpoint", 2)

    :ok = NIF.execute_batch(conn, "CREATE TABLE t(id INTEGER PRIMARY KEY);")
    assert_receive {:xqlite_wal, %{db_name: "main"}}, 500

    n = 12
    for _ <- 1..n, do: {:ok, 1} = NIF.execute(conn, "INSERT INTO t DEFAULT VALUES", [])

    pages_seen =
      for _ <- 1..n do
        assert_receive {:xqlite_wal, %{db_name: "main", wal_pages: p}}, 500
        p
      end

    # The sole connection's passive checkpoint always completes, so the
    # next commit restarts the WAL: the frame count oscillates near the
    # threshold instead of growing with every commit.
    assert Enum.max(pages_seen) < 8

    assert pages_seen
           |> Enum.chunk_every(2, 1, :discard)
           |> Enum.any?(fn [a, b] -> b < a end)

    :ok = NIF.unregister_wal_hook(conn, h)
  end

  test "wal_autocheckpoint 0 disables emulated autocheckpoint, events keep firing",
       %{conn: conn} do
    {:ok, h} = NIF.register_wal_hook(conn, self(), nil)
    {:ok, 0} = NIF.set_pragma(conn, "wal_autocheckpoint", 0)

    :ok = NIF.execute_batch(conn, "CREATE TABLE t(id INTEGER PRIMARY KEY);")
    assert_receive {:xqlite_wal, %{db_name: "main"}}, 500

    n = 6
    for _ <- 1..n, do: {:ok, 1} = NIF.execute(conn, "INSERT INTO t DEFAULT VALUES", [])

    pages_seen =
      for _ <- 1..n do
        assert_receive {:xqlite_wal, %{db_name: "main", wal_pages: p}}, 500
        p
      end

    # No checkpointing: the WAL only grows.
    assert pages_seen == Enum.sort(pages_seen)
    assert List.last(pages_seen) >= n

    :ok = NIF.unregister_wal_hook(conn, h)
  end

  test "emulated autocheckpoint defaults to SQLite's stock 1000 pages",
       %{conn: conn} do
    # get_pragma reports the emulated threshold: the real PRAGMA read
    # would always say 0 while our master callback holds the wal_hook
    # slot (SQLite only reports a threshold for its own internal hook).
    assert {:ok, 1000} = NIF.get_pragma(conn, "wal_autocheckpoint")
  end

  # ---------------------------------------------------------------------------
  # Helpers
  # ---------------------------------------------------------------------------

  defp spawn_collector do
    spawn(fn -> collector_loop([]) end)
  end

  defp collector_loop(acc) do
    receive do
      {:get, from} ->
        send(from, {:collected, Enum.reverse(acc)})
        collector_loop(acc)

      {:xqlite_wal, %{}} = event ->
        collector_loop([event | acc])
    end
  end

  defp get_collected(pid) do
    send(pid, {:get, self()})

    receive do
      {:collected, msgs} -> msgs
    after
      500 -> []
    end
  end

  defp forwarder_loop(target) do
    receive do
      {:xqlite_wal, %{}} = event ->
        send(target, {:forwarded_wal, event})
        forwarder_loop(target)
    end
  end
end
