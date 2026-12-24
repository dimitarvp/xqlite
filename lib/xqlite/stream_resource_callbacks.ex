defmodule Xqlite.StreamResourceCallbacks do
  @moduledoc false

  import Xqlite.Telemetry, only: [emit: 3]

  alias XqliteNIF, as: NIF

  require Logger

  @type acc :: %{
          handle: reference() | nil,
          conn: Xqlite.conn(),
          columns: [String.t()],
          batch_size: pos_integer(),
          cancel_tokens: [reference()],
          type_extensions: [module()],
          original_opts: keyword(),
          opened_at: integer(),
          on_error: Xqlite.stream_on_error(),
          outcome: :atomics.atomics_ref(),
          decode_error: Xqlite.error_reason() | nil,
          claim: :atomics.atomics_ref(),
          first_pass: acc() | nil
        }

  @valid_on_error [:raise, :halt, :emit_error]

  @default_batch_size 500

  # The fetch function decodes the caller's number as a signed 64-bit integer,
  # so a bigger one never reaches it at all.
  @max_batch_size 9_223_372_036_854_775_807

  @doc false
  @spec default_batch_size() :: pos_integer()
  def default_batch_size, do: @default_batch_size

  @spec start_fun({Xqlite.conn(), String.t(), list() | keyword(), keyword()}) ::
          {:ok, acc()} | {:error, Xqlite.error_reason()}
  def start_fun({conn, sql, params, opts}) do
    with {:ok, on_error} <- validate_on_error(opts),
         :ok <- validate_batch_size(opts),
         :ok <- validate_cancel_tokens(opts) do
      open_stream(conn, sql, params, opts, on_error)
    end
  end

  defp validate_on_error(opts) do
    case Keyword.get(opts, :on_error, :raise) do
      mode when mode in @valid_on_error -> {:ok, mode}
      other -> {:error, {:invalid_on_error, other}}
    end
  end

  # The fetch function answers this for its own argument; judging it here means
  # a stream that cannot fetch is refused where the caller asked for it, rather
  # than on the first element it takes out of the stream.
  defp validate_batch_size(opts) do
    case Keyword.get(opts, :batch_size, @default_batch_size) do
      size when is_integer(size) and size >= 1 and size <= @max_batch_size -> :ok
      other -> {:error, {:invalid_batch_size, %{provided: other, minimum: 1}}}
    end
  end

  defp validate_cancel_tokens(opts) do
    opts
    |> Keyword.get(:cancel_tokens, [])
    |> Xqlite.validate_cancel_tokens()
  end

  defp open_stream(conn, sql, params, opts, on_error) do
    open = fn -> NIF.stream_open(conn, sql, params) end

    case Xqlite.retry_busy(conn, open, cancel_tokens: Keyword.get(opts, :cancel_tokens)) do
      {:ok, handle} ->
        case NIF.stream_get_columns(handle) do
          {:ok, columns} ->
            judge_columns(conn, handle, columns, opts, on_error)

          {:error, _reason} = error ->
            # Nothing else owns the handle yet — close it or it leaks.
            NIF.stream_close(handle)
            error
        end

      {:error, _reason} = error ->
        error
    end
  end

  defp judge_columns(conn, handle, columns, opts, on_error) do
    case repeated_column(columns) do
      nil ->
        {:ok, build_acc(conn, handle, columns, opts, on_error)}

      name ->
        NIF.stream_close(handle)
        {:error, {:duplicate_column_name, name}}
    end
  end

  # Naming the repeat costs about twice what counting the distinct names
  # does, so that walk runs only once the two counts disagree.
  defp repeated_column(columns) do
    distinct = columns |> Map.from_keys(nil) |> map_size()

    case distinct == length(columns) do
      true -> nil
      false -> first_repeat(columns, %{})
    end
  end

  defp first_repeat([], _seen), do: nil

  defp first_repeat([name | rest], seen) do
    case Map.has_key?(seen, name) do
      true -> name
      false -> first_repeat(rest, Map.put(seen, name, nil))
    end
  end

  defp build_acc(conn, handle, columns, opts, on_error) do
    cancel_tokens =
      opts
      |> Keyword.get(:cancel_tokens, [])
      |> List.wrap()

    %{
      handle: handle,
      conn: conn,
      columns: columns,
      batch_size: Keyword.get(opts, :batch_size, @default_batch_size),
      cancel_tokens: cancel_tokens,
      type_extensions: Keyword.get(opts, :type_extensions, []),
      original_opts: opts,
      opened_at: Xqlite.Telemetry.monotonic_time(),
      on_error: on_error,
      outcome: new_outcome(),
      decode_error: nil,
      claim: :atomics.new(2, signed: false),
      first_pass: nil
    }
  end

  # How the stream ended lives in a mutable cell rather than in the
  # accumulator: in `:raise` mode the failing fetch never returns an
  # accumulator at all, and `Stream.resource/3` then hands the after
  # function the one the last successful fetch returned.
  defp new_outcome do
    cell = :atomics.new(2, signed: false)
    :atomics.put(cell, 1, outcome_code(:halted))
    cell
  end

  defp put_outcome(acc, outcome) do
    :atomics.put(acc.outcome, 1, outcome_code(outcome))
  end

  defp outcome(acc) do
    acc.outcome
    |> :atomics.get(1)
    |> code_outcome()
  end

  defp outcome_code(:halted), do: 0
  defp outcome_code(:drained), do: 1
  defp outcome_code(:errored), do: 2

  defp code_outcome(0), do: :halted
  defp code_outcome(1), do: :drained
  defp code_outcome(2), do: :errored

  # Stream.zip, cleaning up after a raise, halts a fresh start instead of the pass it read,
  # so a later pass halted unread in the first pass's process closes that pass for it.
  @spec claim(acc()) :: acc()
  def claim(acc) do
    case :atomics.compare_exchange(acc.claim, 1, 0, 1) do
      :ok ->
        Process.put({__MODULE__, acc.claim}, true)
        acc

      1 ->
        %{acc | handle: nil, outcome: new_outcome(), first_pass: acc}
    end
  end

  @spec next_fun(acc()) ::
          {[map() | {:ok, map()} | {:error, Xqlite.error_reason()}], acc()} | {:halt, acc()}
  def next_fun(acc) do
    case {acc.on_error, outcome(acc), acc.decode_error} do
      # The terminal {:error, reason} element was already emitted; stop
      # without touching the (now errored) statement again.
      {:emit_error, :errored, _decode_error} -> {:halt, acc}
      {_on_error, _outcome, nil} -> fetch_batch(acc)
      {_on_error, _outcome, reason} -> handle_fetch_error(reason, acc)
    end
  end

  defp fetch_batch(%{handle: nil} = acc), do: handle_fetch_error(:stream_consumed, acc)

  defp fetch_batch(acc) do
    case :atomics.get(acc.claim, 2) do
      0 -> fetch_rows(acc)
      1 -> handle_fetch_error(:stream_consumed, acc)
    end
  end

  defp fetch_rows(acc) do
    fetch_started_at = Xqlite.Telemetry.monotonic_time()

    fetch = fn ->
      NIF.stream_fetch_cancellable(acc.handle, acc.batch_size, acc.cancel_tokens)
    end

    case Xqlite.retry_busy(acc.handle, fetch, cancel_tokens: acc.cancel_tokens) do
      {:ok, %{rows: rows}} ->
        {mapped_rows, decode_error} =
          map_rows_to_maps(rows, acc.columns, acc.type_extensions, [])

        rows_count = length(mapped_rows)
        :atomics.add(acc.outcome, 2, rows_count)
        new_acc = %{acc | decode_error: decode_error}
        emit_fetch_telemetry(fetch_started_at, rows_count, acc.handle, false)
        {shape_rows(mapped_rows, acc.on_error), new_acc}

      :done ->
        emit_fetch_telemetry(fetch_started_at, 0, acc.handle, true)
        put_outcome(acc, :drained)
        {:halt, acc}

      {:error, :operation_cancelled} ->
        emit_fetch_telemetry(fetch_started_at, 0, acc.handle, true)
        Xqlite.emit_cancel_honored(acc.conn, :stream_fetch, acc.cancel_tokens)
        handle_fetch_error(:operation_cancelled, acc)

      {:error, reason} ->
        emit_fetch_telemetry(fetch_started_at, 0, acc.handle, true)
        handle_fetch_error(reason, acc)
    end
  end

  defp shape_rows(mapped_rows, :emit_error), do: Enum.map(mapped_rows, &{:ok, &1})
  defp shape_rows(mapped_rows, _on_error), do: mapped_rows

  defp handle_fetch_error(reason, acc) do
    put_outcome(acc, :errored)
    apply_on_error(reason, acc)
  end

  defp apply_on_error(reason, %{on_error: :raise}) do
    raise Xqlite.StreamError, reason: reason
  end

  defp apply_on_error(reason, %{on_error: :halt} = acc) do
    Logger.error("Error fetching from Xqlite stream: #{inspect(reason)}")
    {:halt, acc}
  end

  defp apply_on_error(reason, %{on_error: :emit_error} = acc) do
    {[{:error, reason}], acc}
  end

  defp emit_fetch_telemetry(started_at, rows_returned, handle, done?) do
    now = Xqlite.Telemetry.monotonic_time()

    emit(
      [:xqlite, :stream, :fetch],
      %{monotonic_time: now, duration: now - started_at, rows_returned: rows_returned},
      %{stream_handle: handle, done?: done?}
    )
  end

  @spec after_fun(acc()) :: :ok
  def after_fun(%{handle: nil} = acc) do
    case outcome(acc) == :halted and Process.get({__MODULE__, acc.claim}, false) do
      true -> close_once(acc.first_pass)
      false -> :ok
    end
  end

  def after_fun(acc), do: close_once(acc)

  defp close_once(acc) do
    case :atomics.compare_exchange(acc.claim, 2, 0, 1) do
      :ok -> close(acc)
      1 -> :ok
    end
  end

  defp close(acc) do
    Process.delete({__MODULE__, acc.claim})

    metadata =
      case NIF.stream_close(acc.handle) do
        :ok ->
          %{stream_handle: acc.handle, reason: outcome(acc)}

        {:error, close_err} ->
          Logger.error("Error closing Xqlite stream handle: #{inspect(close_err)}")
          %{stream_handle: acc.handle, reason: outcome(acc), close_error: close_err}
      end

    now = Xqlite.Telemetry.monotonic_time()

    emit(
      [:xqlite, :stream, :close],
      %{
        monotonic_time: now,
        total_duration: now - acc.opened_at,
        total_rows: :atomics.get(acc.outcome, 2)
      },
      metadata
    )

    :ok
  end

  defp map_rows_to_maps([], _columns, _extensions, mapped), do: {Enum.reverse(mapped), nil}

  defp map_rows_to_maps([row | rest], columns, extensions, mapped) do
    case Xqlite.TypeExtension.decode_row_checked(row, extensions) do
      {:ok, decoded} ->
        row_map = columns |> Enum.zip(decoded) |> Map.new()
        map_rows_to_maps(rest, columns, extensions, [row_map | mapped])

      {:error, reason} ->
        {Enum.reverse(mapped), reason}
    end
  end
end
