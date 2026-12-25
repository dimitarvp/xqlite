# The refusal has to come from the system, and only Linux lets one process lower the
# memory limit of another while it runs.
if :os.type() == {:unix, :linux} do
  defmodule Xqlite.NIF.LargeStackRefusedTest do
    @moduledoc """
    A thread asks the system for its large stack on the first call it runs. A
    limit on the writable memory of the OS process makes the system refuse it.
    The limit holds for the whole process, so this file sets it for itself alone
    and leaves the virtual machine 100 MB below it. The connection comes from the
    raw open: `Xqlite.open/2` runs PRAGMAs, and their thread keeps its stack.
    """

    use ExUnit.Case, async: true

    @stack_bytes 268_435_456
    @room 100_000_000

    test "a refused stack is an error that keeps no memory, and the next call asks again" do
      assert {:ok, conn} = XqliteNIF.open_in_memory(":memory:")
      limit_writable_memory(status_bytes("VmData") + @room)
      mapped = status_bytes("VmSize")

      for _ <- 1..50 do
        assert {:error, {:cannot_allocate_stack, details}} =
                 XqliteNIF.query(conn, "SELECT 1", [])

        assert %{byte_size: @stack_bytes, os_code: 12, message: message} = details
        assert is_binary(message)
        assert map_size(details) == 3
      end

      assert status_bytes("VmSize") - mapped < @stack_bytes
      limit_writable_memory("unlimited")
      assert {:ok, %{rows: [[1]]}} = XqliteNIF.query(conn, "SELECT 1", [])
      assert :ok = XqliteNIF.close(conn)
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
