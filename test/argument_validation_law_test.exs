defmodule Xqlite.ArgumentValidationLawTest do
  @moduledoc """
  Wrappers that name a fixed set of accepted values reject everything
  else with a structured error, never with a raise.

  `begin/2`, `wal_checkpoint/3` and `txn_state/2` used to carry the
  accepted values in a function-head guard, so a typo — a string mode,
  an atom db_name — came back as a `FunctionClauseError`. Each property
  below generates terms of every type outside the accepted set and
  pins the error shape; the plain tests beside them pin the accepted
  values, including the transaction state each `begin/2` mode leaves
  behind. A raw `XqliteNIF` row generates only terms its decoding takes.
  """

  use ExUnit.Case, async: true
  use ExUnitProperties

  import Xqlite.ConnCase

  alias XqliteNIF, as: NIF

  @begin_modes [:deferred, :immediate, :exclusive]
  @checkpoint_modes [:passive, :full, :restart, :truncate]
  @raw_atoms_taken @begin_modes ++ @checkpoint_modes ++ [:omit, :replace, :abort]
  @usize_max 2 ** 64 - 1

  # Every term type a caller can put in an argument position, kept small
  # so 2000 runs stay in the sub-second range.
  defp any_term do
    StreamData.scale(
      StreamData.one_of([
        StreamData.atom(:alphanumeric),
        StreamData.boolean(),
        StreamData.constant(nil),
        StreamData.binary(),
        StreamData.string(:printable),
        StreamData.integer(),
        StreamData.list_of(StreamData.integer(), max_length: 3),
        StreamData.map_of(StreamData.atom(:alphanumeric), StreamData.integer(), max_length: 3),
        StreamData.tuple({StreamData.atom(:alphanumeric), StreamData.integer()})
      ]),
      fn size -> min(size, 8) end
    )
  end

  defp term_other_than(accepted) do
    StreamData.filter(any_term(), fn term -> term not in accepted end)
  end

  defp non_db_name_term do
    StreamData.filter(any_term(), fn term -> not (is_binary(term) or term == :all) end)
  end

  defp non_timeout_term do
    StreamData.one_of([
      StreamData.filter(any_term(), &(&1 not in 0..2_147_483_647 and &1 != :infinity)),
      StreamData.integer(2_147_483_648..(2 ** 70)),
      StreamData.integer(-(2 ** 70)..-1)
    ])
  end

  defp atom_other_than(accepted) do
    StreamData.filter(StreamData.atom(:alphanumeric), fn atom -> atom not in accepted end)
  end

  # The raw stream function takes the connection, the SQL and the parameters,
  # and nothing else: an argument no code reads cannot be judged, so it is not
  # there to be passed.
  test "the raw stream function takes three arguments and no more" do
    assert {:module, XqliteNIF} = Code.ensure_loaded(XqliteNIF)
    assert function_exported?(XqliteNIF, :stream_open, 3)
    refute function_exported?(XqliteNIF, :stream_open, 4)
  end

  for_each_opener do
    property "begin/2 refuses every term that is not a transaction mode", %{conn: conn} do
      check all(mode <- term_other_than(@begin_modes), max_runs: 2000) do
        assert {:error, {:invalid_transaction_mode, ^mode}} = Xqlite.begin(conn, mode)
        assert {:ok, true} == Xqlite.autocommit(conn)
      end
    end

    # The atoms any of the three takes are left out of all three: one atom serves all.
    property "the raw functions reject every atom that is not a mode or a strategy",
             %{conn: conn} do
      check all(a <- atom_other_than(@raw_atoms_taken), max_runs: 2000) do
        assert {:error, {:invalid_transaction_mode, ^a}} = NIF.begin(conn, a)
        assert {:error, {:invalid_checkpoint_mode, ^a}} = NIF.wal_checkpoint(conn, a, "main")
        assert {:error, {:invalid_conflict_strategy, ^a}} = NIF.changeset_apply(conn, <<>>, a)
      end
    end

    # Every function prepares the SQL before it reads the parameters, so a call
    # that is wrong in both ways reports the SQL. One example per function keeps
    # that order visible: a change to it shows up here, not in a user's code.
    test "a bad SQL and a bad parameter together answer the SQL error", %{conn: conn} do
      sql = "this is not sql"
      params = [<<1::1>>]

      answers = [
        {:nif_query, NIF.query(conn, sql, params)},
        {:nif_execute, NIF.execute(conn, sql, params)},
        {:nif_query_with_changes, NIF.query_with_changes(conn, sql, params)},
        {:nif_explain_analyze, NIF.explain_analyze(conn, sql, params)},
        {:nif_stream_open, NIF.stream_open(conn, sql, params)},
        {:query, Xqlite.query(conn, sql, params)},
        {:stream, Xqlite.stream(conn, sql, params)}
      ]

      for {function, answer} <- answers do
        assert {^function, {:error, {:sql_input_error, %{code: 1}}}} = {function, answer}
      end

      assert :ok = Xqlite.close(conn)
    end

    test "begin/2 accepts its three modes and leaves the measured state", %{conn: conn} do
      for {mode, expected_state} <- [deferred: :none, immediate: :write, exclusive: :write] do
        assert :ok == Xqlite.begin(conn, mode)
        assert {:ok, false} == Xqlite.autocommit(conn)
        assert {:ok, expected_state} == Xqlite.txn_state(conn)
        assert :ok == Xqlite.rollback(conn)
      end
    end

    property "wal_checkpoint/3 refuses every term that is not a mode", %{conn: conn} do
      check all(mode <- term_other_than(@checkpoint_modes), max_runs: 2000) do
        assert {:error, {:invalid_checkpoint_mode, ^mode}} =
                 Xqlite.wal_checkpoint(conn, mode, "main")
      end
    end

    property "wal_checkpoint/3 refuses a db_name that is not a string", %{conn: conn} do
      check all(
              db_name <- StreamData.filter(any_term(), &(not is_binary(&1))),
              max_runs: 2000
            ) do
        assert {:error, {:invalid_db_name, ^db_name}} =
                 Xqlite.wal_checkpoint(conn, :passive, db_name)
      end
    end

    property "txn_state/2 rejects a db_name that is neither a string nor :all", %{conn: conn} do
      check all(db_name <- non_db_name_term(), max_runs: 2000) do
        assert {:error, {:invalid_db_name, ^db_name}} = Xqlite.txn_state(conn, db_name)
      end
    end

    test "txn_state/2 accepts a string db_name and :all", %{conn: conn} do
      assert {:ok, :none} == Xqlite.txn_state(conn, "main")
      assert {:ok, :none} == Xqlite.txn_state(conn, :all)
      assert {:ok, :none} == Xqlite.txn_state(conn)
    end

    test "put_busy_timeout/2 rejects a negative integer, a string and 2^64", %{conn: conn} do
      for ms <- [-1, "5", 2 ** 64] do
        assert {:error, {:invalid_pragma_value, %{pragma: :busy_timeout, value: ^ms}}} =
                 Xqlite.put_busy_timeout(conn, ms)
      end
    end

    property "put_busy_timeout/2 and the raw set_pragma/3 reject every term that is neither :infinity nor an integer from 0 to 2^31 - 1",
             %{conn: conn} do
      check all(
              ms <- non_timeout_term(),
              name <- StreamData.member_of(["busy_timeout", "BUSY_TIMEOUT", "Busy_Timeout"]),
              max_runs: 2000
            ) do
        rejected = {:error, {:invalid_pragma_value, %{pragma: :busy_timeout, value: ms}}}
        assert {:ok, before} = Xqlite.get_busy_timeout(conn)
        assert ^rejected = Xqlite.put_busy_timeout(conn, ms)
        assert ^rejected = NIF.set_pragma(conn, name, ms)
        assert {:ok, ^before} = Xqlite.get_busy_timeout(conn)
      end
    end

    test "the raw set_pragma/3 takes for busy_timeout what put_busy_timeout/2 takes, :infinity aside",
         %{conn: conn} do
      :ok = Xqlite.put_busy_timeout(conn, 1234)
      refused = [-1, -(2 ** 31), 2 ** 31, 2 ** 64, -(2 ** 70), :infinity, true, nil, "abc"]

      for v <- refused ++ ["5000", 1.5] do
        assert {:error, {:invalid_pragma_value, %{pragma: :busy_timeout, value: ^v}}} =
                 NIF.set_pragma(conn, "busy_timeout", v)

        assert {:ok, 1234} = NIF.get_pragma(conn, "busy_timeout")
      end

      assert {:ok, _} = NIF.set_pragma(conn, "busy_timeout", 0)
      assert {:ok, _} = NIF.set_pragma(conn, "busy_timeout", 2_147_483_647)
      assert {:ok, 100} = NIF.set_pragma(conn, "busy_timeout", 100)
      assert {:ok, 100} = NIF.get_pragma(conn, "busy_timeout")
      assert {:ok, size} = NIF.get_pragma(conn, "cache_size")
      assert {:error, {:cannot_execute_pragma, %{}}} = NIF.set_pragma(conn, "cache_size", nil)
      assert {:ok, ^size} = NIF.get_pragma(conn, "cache_size")
    end

    property "the raw setters reject every integer outside 0 to 2^31 - 1 as a busy timeout and keep the wait",
             %{conn: conn} do
      above = [2_147_483_648..@usize_max, (@usize_max + 1)..(2 ** 300)]
      below = [-(2 ** 63)..-1, -(2 ** 300)..(-(2 ** 63) - 1)]
      outside = Enum.map(above ++ below, &StreamData.integer/1)

      check all(ms <- StreamData.one_of(outside), max_runs: 2000) do
        rejected = {:error, {:invalid_pragma_value, %{pragma: :busy_timeout, value: ms}}}
        assert {:ok, before} = NIF.get_pragma(conn, "busy_timeout")
        assert ^rejected = NIF.set_busy_timeout(conn, ms)
        assert ^rejected = NIF.set_pragma(conn, "busy_timeout", ms)
        assert {:ok, ^before} = NIF.get_pragma(conn, "busy_timeout")
      end
    end

    test "the raw set_busy_timeout/2 rejects -1 and 2^64 and keeps the wait", %{conn: conn} do
      :ok = NIF.set_busy_timeout(conn, 1234)

      for ms <- [-1, 2 ** 64] do
        assert {:error, {:invalid_pragma_value, %{pragma: :busy_timeout, value: ^ms}}} =
                 NIF.set_busy_timeout(conn, ms)

        assert {:ok, 1234} = NIF.get_pragma(conn, "busy_timeout")
      end
    end

    property "blob_write/3 rejects every write that runs past the end and writes nothing",
             %{conn: conn} do
      :ok = NIF.execute_batch(conn, "CREATE TABLE b(d); INSERT INTO b VALUES (zeroblob(67))")
      {:ok, blob} = NIF.blob_open(conn, "main", "b", "d", 1, false)
      bytes = StreamData.binary(max_length: 80)

      check all(data <- bytes, past <- StreamData.integer(0..12), max_runs: 2000) do
        for at <- [max(68 - byte_size(data), 0) + past, @usize_max - past] do
          bounds = %{offset: at, byte_size: byte_size(data), blob_size: 67}

          assert {:error, {:blob_write_out_of_bounds, ^bounds}} =
                   NIF.blob_write(blob, at, data)
        end
      end

      assert NIF.blob_read(blob, 0, 67) == {:ok, :binary.copy(<<0>>, 67)}
      assert :ok = NIF.blob_close(blob)
    end

    test "put_busy_timeout/2 accepts zero and a positive integer", %{conn: conn} do
      assert :ok = Xqlite.put_busy_timeout(conn, 0)
      assert {:ok, 0} = Xqlite.get_busy_timeout(conn)
      assert :ok = Xqlite.put_busy_timeout(conn, 250)
      assert {:ok, 250} = Xqlite.get_busy_timeout(conn)
    end
  end
end
