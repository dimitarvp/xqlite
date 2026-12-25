# The refusal has to come from the system, and only Linux lets one process lower the
# memory limit of another while it runs.
if :os.type() == {:unix, :linux} do
  defmodule Xqlite.NIF.LargeStackRefusedTest do
    @moduledoc """
    A thread asks the system for its large stack on the first call it runs. A
    limit on the writable memory of the OS process makes the system refuse it.
    The limit holds for the whole process, so this file sets it for itself alone
    and leaves the virtual machine 100 MB below it. A thread that has a stack keeps
    it, so endless queries hold those threads while the limit is in force.
    """

    use ExUnit.Case, async: true

    import Xqlite.TestUtil, only: [tmp_db_path: 1]

    @stack_bytes 268_435_456
    @room 100_000_000
    @endless "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n) SELECT sum(i) FROM n"

    test "a refused stack is an error, a release needs none, and the next call asks again" do
      path = tmp_db_path("refused_stack")
      assert {:ok, closed} = XqliteNIF.open_in_memory(":memory:")
      assert {:ok, conn} = XqliteNIF.open_in_memory(":memory:")

      assert :ok =
               XqliteNIF.execute_batch(conn, "CREATE TABLE t (x); INSERT INTO t VALUES ('a')")

      assert {:ok, stmt} = XqliteNIF.stmt_prepare(conn, "SELECT x FROM t")
      assert {:ok, stream} = XqliteNIF.stream_open(conn, "SELECT x FROM t", [])
      assert {:ok, blob} = XqliteNIF.blob_open(conn, "main", "t", "x", 1, true)
      assert {:ok, session} = XqliteNIF.session_new(conn)

      assert {:ok, token} = XqliteNIF.create_cancel_token()
      held = hold_every_stack(token, [])
      limit_writable_memory(status_bytes("VmData") + @room)
      mapped = status_bytes("VmSize")

      for {call, args} <- [
            open: [path],
            open_readonly: [path],
            open_in_memory: [":memory:"],
            open_in_memory_readonly: [":memory:"],
            open_temporary: [],
            query: [conn, "SELECT 1", []],
            restore: [conn, "main", path],
            stmt_step: [stmt],
            stream_fetch: [stream, 1],
            blob_size: [blob],
            session_is_empty: [session],
            session_changeset: [session]
          ],
          _ <- 1..5 do
        assert {:error, {:cannot_allocate_stack, details}} = apply(XqliteNIF, call, args)
        assert %{byte_size: @stack_bytes, os_code: 12, message: message} = details
        assert is_binary(message)
        assert map_size(details) == 3
      end

      assert status_bytes("VmSize") - mapped < @stack_bytes
      refute File.exists?(path)
      assert :ok = XqliteNIF.stmt_finalize(stmt)
      assert :ok = XqliteNIF.stream_close(stream)
      assert :ok = XqliteNIF.blob_close(blob)
      assert :ok = XqliteNIF.session_delete(session)
      assert :ok = XqliteNIF.close(closed)

      limit_writable_memory("unlimited")
      assert {:error, :statement_finalized} = XqliteNIF.stmt_step(stmt)
      assert :done = XqliteNIF.stream_fetch(stream, 1)
      assert {:error, :blob_closed} = XqliteNIF.blob_size(blob)
      assert {:error, :connection_closed} = XqliteNIF.session_is_empty(session)
      assert {:error, :connection_closed} = XqliteNIF.query(closed, "SELECT 1", [])
      assert {:ok, %{rows: [[1]]}} = XqliteNIF.query(conn, "SELECT 1", [])
      assert :ok = XqliteNIF.close(conn)

      assert :ok = XqliteNIF.cancel_operation(token)
      for query <- held, do: assert({:error, :operation_cancelled} = Task.await(query, 30_000))
    end

    defp hold_every_stack(token, held) do
      if length(held) == stacks() do
        held
      else
        tag = :"held_#{length(held)}"
        assert {:ok, conn} = XqliteNIF.open_in_memory(":memory:")
        assert {:ok, _hook} = XqliteNIF.register_progress_hook(conn, self(), 1_000_000, tag)
        query = Task.async(fn -> XqliteNIF.query_cancellable(conn, @endless, [], [token]) end)
        assert_receive {:xqlite_progress, %{tag: ^tag}}, 30_000
        hold_every_stack(token, [query | held])
      end
    end

    defp stacks do
      assert {:ok, maps} = File.read("/proc/self/maps")

      ~r/^([0-9a-f]+)-([0-9a-f]+) rw/m
      |> Regex.scan(maps, capture: :all_but_first)
      |> Enum.count(fn [from, to] ->
        String.to_integer(to, 16) - String.to_integer(from, 16) == @stack_bytes
      end)
    end

    defp limit_writable_memory(limit) do
      assert {_, 0} = System.cmd("prlimit", ["--pid", System.pid(), "--data=#{limit}:"])
    end

    defp status_bytes(field) do
      assert {:ok, status} = File.read("/proc/self/status")
      assert [_line, kilobytes] = Regex.run(~r/^#{field}:\s+(\d+) kB$/m, status)
      String.to_integer(kilobytes) * 1024
    end
  end
end
