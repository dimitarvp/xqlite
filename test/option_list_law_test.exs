defmodule Xqlite.OptionListLawTest do
  @moduledoc """
  Every function that takes an option list walks it whole before it reads a
  value: an argument that is no list, an unknown key, a key given twice, an
  element that is no pair, a tail that is not `[]` and a value the option cannot
  take each answer
  `{:invalid_option, %{key, value, reason}}`, and nothing has changed.
  """

  use ExUnit.Case, async: true
  use ExUnitProperties

  import Xqlite.ConnCase
  import Xqlite.TestUtil, only: [tmp_db_path: 1]

  @moduletag timeout: 300_000

  @one_key ~w(explain_analyze bind)a
  @token_key ~w(execute_batch multi_step)a

  @keys Map.merge(Map.from_keys(@one_key, [:type_extensions]), %{
          query: [:cancel_tokens, :type_extensions],
          execute: [:cancel_tokens, :type_extensions],
          execute_batch: [:cancel_tokens],
          multi_step: [:cancel_tokens],
          load_extension: [:entry_point],
          deserialize: [:read_only],
          backup_with_progress: [:cancel_tokens, :db_name, :pages_per_step, :tag],
          open_in_memory:
            ~w(auto_vacuum busy_timeout cache_size foreign_keys journal_mode limits mmap_size
               synchronous temp_store trusted_schema wal_autocheckpoint)a,
          set_busy_policy: [:max_elapsed_ms, :max_retries, :sleep_ms],
          register_busy_observer: [:tag],
          register_commit_hook: [:tag],
          register_log_hook: [:tag],
          register_progress_hook: [:every_n, :tag],
          register_rollback_hook: [:tag],
          register_update_hook: [:tag],
          register_wal_hook: [:tag],
          stream: [:batch_size, :cancel_tokens, :on_error, :type_extensions],
          bridge: [:hooks, :progress, :tag],
          bridge_log: [:tag]
        })

  @harmless Map.merge(Map.from_keys(@one_key, type_extensions: []), %{
              query: [cancel_tokens: [], type_extensions: []],
              execute: [cancel_tokens: [], type_extensions: []],
              execute_batch: [cancel_tokens: []],
              multi_step: [cancel_tokens: []],
              load_extension: [entry_point: "init"],
              deserialize: [read_only: true],
              backup_with_progress: [
                db_name: "main",
                pages_per_step: 1,
                cancel_tokens: [],
                tag: :t
              ],
              open_in_memory: [foreign_keys: true, journal_mode: :memory],
              set_busy_policy: [max_retries: 0, sleep_ms: 0],
              register_busy_observer: [tag: :t],
              register_commit_hook: [tag: :t],
              register_log_hook: [tag: :t],
              register_progress_hook: [every_n: 1, tag: :t],
              register_rollback_hook: [tag: :t],
              register_update_hook: [tag: :t],
              register_wal_hook: [tag: :t],
              stream: [batch_size: 1, on_error: :halt],
              bridge: [tag: :t],
              bridge_log: [tag: :t]
            })

  # What the native decoders store: `u32`, `u64`, and `every_n` from 1.
  @bounds [
    {:set_busy_policy, :max_retries, 0..(2 ** 32 - 1)},
    {:set_busy_policy, :max_elapsed_ms, 0..(2 ** 64 - 1)},
    {:set_busy_policy, :sleep_ms, 0..(2 ** 64 - 1)},
    {:register_progress_hook, :every_n, 1..(2 ** 32 - 1)}
  ]

  @typed_faults [
    {:load_extension, :entry_point, nil},
    {:load_extension, :entry_point, 1},
    {:deserialize, :read_only, "yes"},
    {:open_in_memory, :limits, :expr_depth},
    {:open_in_memory, :limits, [expr_depth: "400"]},
    {:open_in_memory, :trusted_schema, "on"},
    {:backup_with_progress, :db_name, 1},
    {:backup_with_progress, :tag, "x"},
    {:register_busy_observer, :tag, "x"},
    {:register_commit_hook, :tag, "x"},
    {:register_log_hook, :tag, "x"},
    {:register_rollback_hook, :tag, "x"},
    {:register_update_hook, :tag, "x"},
    {:register_wal_hook, :tag, "x"}
  ]

  @bridge_faults [
    {[hooks: :commit], %{key: :hooks, value: :commit, reason: :invalid_value}},
    {[progress: [tag: "x"]], %{key: :tag, value: "x", reason: :invalid_value}},
    {[progress: [every_n: 5, every_n: 0]], %{key: :every_n, value: 0, reason: :duplicate_key}},
    {[hooks: [:commit], progress: [evry_n: 5]],
     %{key: :evry_n, value: 5, reason: :unknown_key, allowed: [:every_n, :tag]}}
  ]

  @ticking "WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c WHERE x < 5000) " <>
             "SELECT count(*) FROM c"

  test "the anchor: a :limits entry that is no pair, or a broken tail, opens no file" do
    path = tmp_db_path("broken_limits")

    for {limits, value} <- [
          {[{:expr_depth, 5} | :tail], :tail},
          {[{:expr_depth, 5} | nil], nil},
          {[:expr_depth], :expr_depth}
        ] do
      expected = {:error, {:invalid_option, %{key: nil, value: value, reason: :not_a_pair}}}
      assert expected == Xqlite.open(path, limits: limits)
      refute File.exists?(path)
    end
  end

  for_each_opener "option lists" do
    test "the anchor: a misspelled key and a key given twice answer on every function",
         %{conn: conn} do
      for {function, allowed} <- @keys do
        assert {:error,
                {:invalid_option, %{key: :typo, value: 1, reason: :unknown_key} = answer}} =
                 call(function, conn, typo: 1)

        assert {function, Enum.sort(answer.allowed)} == {function, allowed}

        [{key, value} | _] = @harmless[function]
        twice = {:error, {:invalid_option, %{key: key, value: value, reason: :duplicate_key}}}

        assert {function, twice} ==
                 {function, call(function, conn, [{key, value}, {key, value}])}
      end

      tops = [max_retries: 2 ** 32 - 1, max_elapsed_ms: 2 ** 64 - 1, sleep_ms: 2 ** 64 - 1]
      assert :ok = Xqlite.set_busy_policy(conn, tops)
      assert :ok = Xqlite.remove_busy_policy(conn)
      assert_nothing_changed(conn)
    end

    property "a fault anywhere in the list answers and changes nothing", %{conn: conn} do
      check all(
              {function, opts, expected} <- frequency([{3, pair_fault()}, {1, value_fault()}]),
              max_runs: 2000
            ) do
        assert {:error, {:invalid_option, answer}} = call(function, conn, opts)

        assert {function, Map.replace_lazy(answer, :allowed, &Enum.sort/1)} ==
                 {function, expected}
      end

      assert_nothing_changed(conn)
    end
  end

  defp pair_fault do
    gen all(
          function <- member_of(Map.keys(@keys)),
          taken <- integer(1..length(@harmless[function])),
          prefix = Enum.take(@harmless[function], taken),
          key <- filter(atom(:alphanumeric), &(&1 not in @keys[function])),
          value <- scale(term(), &min(&1, 6)),
          bad <- filter(scale(term(), &min(&1, 6)), &(not (is_list(&1) or match?({_, _}, &1)))),
          fault <-
            member_of(~w(unknown_key duplicate_key not_a_pair broken_tail bare_term
                         limits_not_a_pair limits_broken_tail)a)
        ) do
      case fault do
        :unknown_key ->
          unknown = %{key: key, value: value, reason: :unknown_key, allowed: @keys[function]}
          {function, prefix ++ [{key, value}], unknown}

        :duplicate_key ->
          [{twice, _first} | _] = prefix
          twice_again = %{key: twice, value: value, reason: :duplicate_key}
          {function, prefix ++ [{twice, value}], twice_again}

        :not_a_pair ->
          {function, prefix ++ [bad | prefix], %{key: nil, value: bad, reason: :not_a_pair}}

        :broken_tail ->
          {function, List.foldr(prefix, bad, &[&1 | &2]),
           %{key: nil, value: bad, reason: :not_a_pair}}

        :bare_term ->
          {function, bad, %{key: nil, value: bad, reason: :not_a_pair}}

        :limits_not_a_pair ->
          limits = List.duplicate({key, value}, taken) ++ [bad | prefix]
          {:open_in_memory, [limits: limits], %{key: nil, value: bad, reason: :not_a_pair}}

        :limits_broken_tail ->
          limits = {key, value} |> List.duplicate(taken) |> List.foldr(bad, &[&1 | &2])
          {:open_in_memory, [limits: limits], %{key: nil, value: bad, reason: :not_a_pair}}
      end
    end
  end

  defp value_fault do
    numbers =
      gen all(
            {function, key, first..last//_} <- member_of(@bounds),
            value <-
              one_of([integer((first - 99)..(first - 1)), integer((last + 1)..(last + 99))])
          ) do
        {function, [{key, value}], %{key: key, value: value, reason: :invalid_value}}
      end

    typed =
      map(member_of(@typed_faults), fn {function, key, value} ->
        {function, [{key, value}], %{key: key, value: value, reason: :invalid_value}}
      end)

    bridge = map(member_of(@bridge_faults), fn {opts, ex} -> {:bridge, opts, ex} end)

    limits =
      gen all(category <- atom(:alphanumeric), first <- integer(), second <- integer()) do
        twice = %{key: category, value: second, reason: :duplicate_key}
        {:open_in_memory, [limits: [{category, first}, {category, second}]], twice}
      end

    one_of([numbers, typed, bridge, limits])
  end

  defp call(:open_in_memory, _conn, opts), do: Xqlite.open_in_memory(opts)
  defp call(:set_busy_policy, conn, opts), do: Xqlite.set_busy_policy(conn, opts)

  defp call(:register_log_hook, _conn, opts), do: Xqlite.register_log_hook(self(), opts)

  defp call(function, conn, opts)
       when function in ~w(register_busy_observer register_commit_hook register_progress_hook
                           register_rollback_hook register_update_hook register_wal_hook)a,
       do: apply(Xqlite, function, [conn, self(), opts])

  defp call(:bridge, conn, opts), do: Xqlite.Telemetry.bridge(conn, opts)
  defp call(:bridge_log, _conn, opts), do: Xqlite.Telemetry.bridge_log(opts)

  defp call(:bind, conn, opts) do
    {:ok, stmt} = Xqlite.prepare(conn, "SELECT 1")
    answer = Xqlite.bind(stmt, [], opts)
    :ok = Xqlite.finalize(stmt)
    answer
  end

  defp call(:multi_step, conn, opts) do
    {:ok, stmt} = Xqlite.prepare(conn, "SELECT 1")
    answer = Xqlite.multi_step(stmt, 1, opts)
    :ok = Xqlite.finalize(stmt)
    answer
  end

  defp call(function, conn, opts) when function in @token_key,
    do: apply(Xqlite, function, [conn, "SELECT 1", opts])

  defp call(:load_extension, conn, opts), do: Xqlite.load_extension(conn, "no_such_lib", opts)
  defp call(:deserialize, conn, opts), do: Xqlite.deserialize(conn, "", "main", opts)

  defp call(:backup_with_progress, conn, opts) do
    dest = Path.join(System.tmp_dir!(), "xqlite_option_law_never_written.db")
    Xqlite.backup_with_progress(conn, dest, self(), opts)
  end

  defp call(function, conn, opts), do: apply(Xqlite, function, [conn, "SELECT 1", [], opts])

  defp assert_nothing_changed(conn) do
    assert {:ok, _} = XqliteNIF.set_pragma(conn, "busy_timeout", 1)
    assert {:ok, _} = Xqlite.query(conn, @ticking)
    refute_received {:xqlite_progress, _}
  end
end
