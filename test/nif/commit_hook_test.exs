defmodule Xqlite.NIF.CommitHookTest do
  use ExUnit.Case, async: true

  import Xqlite.TestUtil, only: [connection_openers: 0, find_opener_mfa!: 1]

  alias XqliteNIF, as: NIF

  for {type_tag, prefix, _opener_mfa} <- connection_openers() do
    describe "commit hook using #{prefix}" do
      @describetag type_tag

      setup context do
        {mod, fun, args} = find_opener_mfa!(context)
        assert {:ok, conn} = apply(mod, fun, args)
        on_exit(fn -> NIF.close(conn) end)
        {:ok, conn: conn}
      end

      test "register / unregister returns handle and is idempotent", %{conn: conn} do
        assert {:ok, h} = NIF.register_commit_hook(conn, self(), nil)
        assert is_integer(h) and h > 0
        assert :ok = NIF.unregister_commit_hook(conn, h)
        assert :ok = NIF.unregister_commit_hook(conn, h)
        assert :ok = NIF.unregister_commit_hook(conn, 999_999)
      end

      test "single subscriber fires on implicit commit", %{conn: conn} do
        {:ok, h} = NIF.register_commit_hook(conn, self(), nil)
        :ok = NIF.execute_batch(conn, "CREATE TABLE t(id INTEGER PRIMARY KEY);")
        assert_receive {:xqlite_commit, %{}}, 500
        :ok = NIF.unregister_commit_hook(conn, h)
      end

      test "single subscriber fires on explicit commit", %{conn: conn} do
        :ok = NIF.execute_batch(conn, "CREATE TABLE t(id INTEGER PRIMARY KEY);")

        {:ok, h} = NIF.register_commit_hook(conn, self(), nil)

        :ok = NIF.begin(conn, :deferred)
        {:ok, 1} = NIF.execute(conn, "INSERT INTO t DEFAULT VALUES", [])
        :ok = NIF.commit(conn)

        assert_receive {:xqlite_commit, %{}}, 500
        :ok = NIF.unregister_commit_hook(conn, h)
      end

      test "does not fire on rollback", %{conn: conn} do
        :ok = NIF.execute_batch(conn, "CREATE TABLE t(id INTEGER PRIMARY KEY);")

        {:ok, h} = NIF.register_commit_hook(conn, self(), nil)

        :ok = NIF.begin(conn, :deferred)
        {:ok, 1} = NIF.execute(conn, "INSERT INTO t DEFAULT VALUES", [])
        :ok = NIF.rollback(conn)

        refute_receive {:xqlite_commit, _}, 100

        :ok = NIF.unregister_commit_hook(conn, h)
      end

      test "unregister stops delivery to that subscriber", %{conn: conn} do
        {:ok, h} = NIF.register_commit_hook(conn, self(), nil)
        :ok = NIF.execute_batch(conn, "CREATE TABLE t(id INTEGER PRIMARY KEY);")
        assert_receive {:xqlite_commit, %{}}, 500

        :ok = NIF.unregister_commit_hook(conn, h)

        {:ok, 1} = NIF.execute(conn, "INSERT INTO t DEFAULT VALUES", [])
        refute_receive {:xqlite_commit, _}, 100
      end

      test "multiple sequential commits each fire exactly once per subscriber",
           %{conn: conn} do
        :ok = NIF.execute_batch(conn, "CREATE TABLE t(id INTEGER PRIMARY KEY);")

        collector = spawn_collector()
        {:ok, h} = NIF.register_commit_hook(conn, collector, nil)

        for i <- 1..5 do
          :ok = NIF.begin(conn, :deferred)
          {:ok, 1} = NIF.execute(conn, "INSERT INTO t VALUES (?1)", [i])
          :ok = NIF.commit(conn)
        end

        assert length(get_collected(collector)) == 5

        :ok = NIF.unregister_commit_hook(conn, h)
      end

      test "two subscribers each receive every commit", %{conn: conn} do
        listener_a = spawn_collector()
        listener_b = spawn_collector()

        {:ok, h_a} = NIF.register_commit_hook(conn, listener_a, nil)
        {:ok, h_b} = NIF.register_commit_hook(conn, listener_b, nil)

        :ok = NIF.execute_batch(conn, "CREATE TABLE t(id INTEGER PRIMARY KEY);")
        Process.sleep(20)

        msgs_a = get_collected(listener_a)
        msgs_b = get_collected(listener_b)
        refute Enum.empty?(msgs_a)
        refute Enum.empty?(msgs_b)
        assert length(msgs_a) == length(msgs_b)

        :ok = NIF.unregister_commit_hook(conn, h_a)
        :ok = NIF.unregister_commit_hook(conn, h_b)
      end

      test "unregistering one subscriber leaves the other working", %{conn: conn} do
        listener_kept = spawn_collector()
        listener_removed = spawn_collector()

        {:ok, h_kept} = NIF.register_commit_hook(conn, listener_kept, nil)
        {:ok, h_removed} = NIF.register_commit_hook(conn, listener_removed, nil)

        :ok = NIF.unregister_commit_hook(conn, h_removed)

        :ok = NIF.execute_batch(conn, "CREATE TABLE t(id INTEGER PRIMARY KEY);")
        Process.sleep(20)

        refute Enum.empty?(get_collected(listener_kept))
        assert get_collected(listener_removed) == []

        :ok = NIF.unregister_commit_hook(conn, h_kept)
      end

      test "dead subscriber pid does not crash or block siblings", %{conn: conn} do
        dead = spawn(fn -> :ok end)
        ref = Process.monitor(dead)
        receive do: ({:DOWN, ^ref, :process, ^dead, _} -> :ok)

        live = spawn_collector()

        {:ok, h_dead} = NIF.register_commit_hook(conn, dead, nil)
        {:ok, h_live} = NIF.register_commit_hook(conn, live, nil)

        :ok = NIF.execute_batch(conn, "CREATE TABLE t(id INTEGER PRIMARY KEY);")
        Process.sleep(20)

        refute Enum.empty?(get_collected(live))

        :ok = NIF.unregister_commit_hook(conn, h_dead)
        :ok = NIF.unregister_commit_hook(conn, h_live)
      end

      test "GenServer-like process forwards commit events", %{conn: conn} do
        test_pid = self()

        forwarder =
          spawn(fn ->
            forwarder_loop(test_pid)
          end)

        {:ok, h} = NIF.register_commit_hook(conn, forwarder, nil)
        :ok = NIF.execute_batch(conn, "CREATE TABLE t(id INTEGER PRIMARY KEY);")

        assert_receive {:forwarded_commit, {:xqlite_commit, %{}}}, 500

        :ok = NIF.unregister_commit_hook(conn, h)
      end

      test "survives 50 rapid register/unregister cycles", %{conn: conn} do
        for _ <- 1..50 do
          {:ok, h} = NIF.register_commit_hook(conn, self(), nil)
          :ok = NIF.unregister_commit_hook(conn, h)
        end

        {:ok, h} = NIF.register_commit_hook(conn, self(), nil)
        :ok = NIF.execute_batch(conn, "CREATE TABLE t(id INTEGER PRIMARY KEY);")
        assert_receive {:xqlite_commit, %{}}, 500

        :ok = NIF.unregister_commit_hook(conn, h)
      end

      test "concurrent register/unregister from multiple tasks does not crash",
           %{conn: conn} do
        tasks =
          Enum.map(1..10, fn _ ->
            Task.async(fn ->
              for _ <- 1..20 do
                {:ok, h} = NIF.register_commit_hook(conn, self(), nil)
                NIF.unregister_commit_hook(conn, h)
              end
            end)
          end)

        Task.await_many(tasks, 10_000)

        {:ok, h} = NIF.register_commit_hook(conn, self(), nil)
        :ok = NIF.execute_batch(conn, "CREATE TABLE t(id INTEGER PRIMARY KEY);")
        assert_receive {:xqlite_commit, %{}}, 500

        :ok = NIF.unregister_commit_hook(conn, h)
      end
    end
  end

  describe "closed connection" do
    test "register on closed connection returns error" do
      {:ok, conn} = XqliteNIF.open_in_memory(":memory:")
      :ok = XqliteNIF.close(conn)

      assert {:error, :connection_closed} =
               XqliteNIF.register_commit_hook(conn, self(), nil)
    end

    test "unregister on closed connection returns error" do
      {:ok, conn} = XqliteNIF.open_in_memory(":memory:")
      :ok = XqliteNIF.close(conn)
      assert {:error, :connection_closed} = XqliteNIF.unregister_commit_hook(conn, 1)
    end
  end

  describe "per-connection isolation" do
    test "subscriber on conn1 does not fire for conn2 commits" do
      {:ok, conn1} = XqliteNIF.open_in_memory(":memory:")
      {:ok, conn2} = XqliteNIF.open_in_memory(":memory:")

      on_exit(fn ->
        XqliteNIF.close(conn1)
        XqliteNIF.close(conn2)
      end)

      listener1 = spawn_collector()
      {:ok, _h1} = XqliteNIF.register_commit_hook(conn1, listener1, nil)

      :ok = XqliteNIF.execute_batch(conn2, "CREATE TABLE t(id INTEGER PRIMARY KEY);")

      assert get_collected(listener1) == []
    end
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

      {:xqlite_commit, %{}} = event ->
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
      {:xqlite_commit, %{}} = event ->
        send(target, {:forwarded_commit, event})
        forwarder_loop(target)
    end
  end
end
