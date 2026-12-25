# The refusal has to come from the system, and only Linux lets one process lower the
# memory limit of another while it runs.
if :os.type() == {:unix, :linux} do
  defmodule Xqlite.NIF.LargeStackRefusedTest do
    @moduledoc """
    A thread asks the system for its large stack on the first call it runs. A
    limit on the writable memory of the OS process makes the system refuse it.
    The limit holds for the whole process, so this file sets it for itself alone
    and leaves the virtual machine 100 MB below it. A thread that has a stack keeps
    it, so many processes make each call at once: more threads run it than the few
    that had their stack before the limit.
    """

    use ExUnit.Case, async: true

    import Xqlite.TestUtil, only: [tmp_db_path: 1]

    @stack_bytes 268_435_456
    @room 100_000_000
    @missing "/no/such/folder/a.db"
    @fill """
    CREATE TABLE t (n INTEGER PRIMARY KEY, x);
    INSERT INTO t VALUES (10, 'a'), (11, 'a');
    INSERT INTO t VALUES (12, 'a'), (13, 'a'), (14, 'a');
    BEGIN IMMEDIATE
    """

    test "a refused stack is an error, a release, a reset or a counter needs none, and the next call asks again" do
      callers = for _ <- 1..(4 * :erlang.system_info(:dirty_io_schedulers)), do: caller()
      mapped = large_mappings()
      limit_writable_memory(status_bytes("VmData") + @room)

      not_refused =
        for {call, args, own?} <- [
              {:open, [:path], &match?({:ok, _}, &1)},
              {:open_readonly, [@missing], &match?({:error, {:cannot_open_database, _}}, &1)},
              {:open_in_memory, [":memory:"], &match?({:ok, _}, &1)},
              {:open_in_memory_readonly, [":memory:"], &match?({:ok, _}, &1)},
              {:open_temporary, [], &match?({:ok, _}, &1)},
              {:query, [:conn, "SELECT 1", []], &match?({:ok, %{rows: [[1]]}}, &1)},
              {:restore, [:conn, "main", @missing],
               &match?({:error, {:cannot_open_database, _}}, &1)},
              {:stmt_step, [:stmt], &(&1 == :done or match?({:row, [_]}, &1))},
              {:stream_fetch, [:stream, 1],
               &(&1 == :done or match?({:ok, %{rows: [[_]]}}, &1))},
              {:blob_size, [:blob], &(&1 == {:ok, 1})},
              {:session_is_empty, [:session], &(&1 == {:ok, true})},
              {:session_changeset, [:session], &(&1 == {:ok, ""})}
            ],
            caller <- until_refused(callers, call, args, own?),
            do: {call, caller.path}

      opened = for {:open, path} <- not_refused, do: path
      assert for(%{path: path} <- callers, File.exists?(path), do: path) -- opened == []

      assert [] ==
               wrong_answers(callers, [
                 {:changes, [:conn], {:ok, 3}},
                 {:total_changes, [:conn], {:ok, 5}},
                 {:last_insert_rowid, [:conn], {:ok, 14}},
                 {:autocommit, [:conn], {:ok, false}},
                 {:transaction_status, [:conn], {:ok, true}},
                 {:transaction_status, [:closed], {:ok, false}},
                 {:txn_state, [:conn, "main"], {:ok, :write}},
                 {:txn_state, [:conn, :all], {:ok, :write}},
                 {:stmt_column_names, [:stmt], {:ok, ["n"]}},
                 {:stmt_reset, [:stmt], :ok},
                 {:stmt_clear_bindings, [:stmt], :ok},
                 {:stmt_finalize, [:ended], :ok},
                 {:stmt_column_names, [:ended], {:ok, ["n"]}},
                 {:stream_close, [:stream], :ok},
                 {:blob_close, [:blob], :ok},
                 {:session_delete, [:session], :ok},
                 {:close, [:closed], :ok}
               ])

      assert large_mappings() == mapped
      limit_writable_memory("unlimited")

      assert [] ==
               wrong_answers(callers, [
                 {:stmt_multi_step, [:stmt, 9],
                  {:ok, %{rows: [[10], [11], [12], [13], [14]], done: true}}},
                 {:stmt_step, [:ended], {:error, :statement_finalized}},
                 {:stream_fetch, [:stream, 1], :done},
                 {:blob_size, [:blob], {:error, :blob_closed}},
                 {:session_is_empty, [:session], {:error, :connection_closed}},
                 {:query, [:closed, "SELECT 1", []], {:error, :connection_closed}},
                 {:close, [:conn], :ok},
                 {:stmt_reset, [:stmt], {:error, :connection_closed}},
                 {:stmt_clear_bindings, [:stmt], {:error, :connection_closed}}
               ])
    end

    defp caller do
      assert {:ok, conn} = XqliteNIF.open_in_memory(":memory:")
      assert {:ok, closed} = XqliteNIF.open_in_memory(":memory:")
      assert :ok = XqliteNIF.execute_batch(conn, @fill)
      sql = "SELECT n FROM t WHERE n IS NOT ? ORDER BY n"
      assert {:ok, stmt} = XqliteNIF.stmt_prepare(conn, sql)
      assert :ok = XqliteNIF.stmt_bind(stmt, [10])
      assert {:row, [11]} = XqliteNIF.stmt_step(stmt)
      assert {:ok, ended} = XqliteNIF.stmt_prepare(conn, "SELECT n FROM t")
      assert {:ok, stream} = XqliteNIF.stream_open(conn, "SELECT n FROM t", [])
      assert {:ok, blob} = XqliteNIF.blob_open(conn, "main", "t", "x", 10, true)
      assert {:ok, session} = XqliteNIF.session_new(conn)
      handles = %{stmt: stmt, ended: ended, stream: stream, blob: blob, session: session}
      Map.merge(handles, %{conn: conn, closed: closed, path: tmp_db_path("refused_stack")})
    end

    # The callers whose call had a stack, once at least one call had none.
    defp until_refused(callers, call, args, own?, rounds \\ 500) do
      answers = at_once(callers, call, args)
      {refused, given} = Enum.split_with(answers, fn {_caller, answer} -> refused?(answer) end)
      assert for({_caller, answer} <- given, not own?.(answer), do: {call, answer}) == []
      assert rounds > 0, "#{call}: no call was refused in 500 rounds of #{length(callers)}"
      given = for {caller, _answer} <- given, do: caller

      case refused do
        [] -> given ++ until_refused(callers, call, args, own?, rounds - 1)
        [_ | _] -> given
      end
    end

    defp wrong_answers(callers, calls) do
      for {call, args, expected} <- calls,
          {_caller, answer} <- at_once(callers, call, args),
          answer != expected,
          uniq: true,
          do: {call, answer}
    end

    # An atom among `args` that names one of the caller's own handles stands for it.
    defp at_once(callers, call, args) do
      tasks =
        for caller <- callers do
          args = Enum.map(args, &Map.get(caller, &1, &1))
          Task.async(fn -> receive do: (:go -> {caller, apply(XqliteNIF, call, args)}) end)
        end

      for task <- tasks, do: send(task.pid, :go)
      results = Task.yield_many(tasks, timeout: 10_000, on_timeout: :kill_task)
      answers = for {_task, {:ok, answer}} <- results, do: answer
      assert length(answers) == length(callers), "#{call}: #{length(answers)} calls answered"
      answers
    end

    defp refused?({:error, {:cannot_allocate_stack, details}}) do
      assert %{byte_size: @stack_bytes, os_code: 12, message: message} = details
      assert is_binary(message)
      assert map_size(details) == 3
    end

    defp refused?(_answer), do: false

    defp large_mappings do
      assert {:ok, maps} = File.read("/proc/self/maps")

      for [from, to] <- Regex.scan(~r/^(\w+)-(\w+) /m, maps, capture: :all_but_first),
          size = String.to_integer(to, 16) - String.to_integer(from, 16),
          size >= @stack_bytes,
          do: size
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
