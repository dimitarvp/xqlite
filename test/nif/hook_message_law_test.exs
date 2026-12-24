defmodule Xqlite.NIF.HookMessageLawTest do
  @moduledoc """
  Every message a hook sends is `{kind, map}`: the map holds the facts of its
  kind and the `:tag` its registration gave, and the telemetry bridge makes one
  event of each message.
  """

  use ExUnit.Case, async: true
  use ExUnitProperties

  import Xqlite.ConnCase
  import Xqlite.Telemetry.TestSupport, only: [attach_capture: 1, detach: 1]
  import Xqlite.TestUtil, only: [tmp_db_path: 1]

  alias XqliteNIF, as: NIF

  @moduletag timeout: 300_000

  @on_a_connection %{
    xqlite_busy: :register_busy_observer,
    xqlite_commit: :register_commit_hook,
    xqlite_rollback: :register_rollback_hook,
    xqlite_update: :register_update_hook,
    xqlite_wal: :register_wal_hook
  }

  @twins %{
    xqlite_busy: :unregister_busy_observer,
    xqlite_commit: :unregister_commit_hook,
    xqlite_log: :unregister_log_hook,
    xqlite_progress: :unregister_progress_hook,
    xqlite_rollback: :unregister_rollback_hook,
    xqlite_update: :unregister_update_hook,
    xqlite_wal: :unregister_wal_hook
  }

  @facts %{
    xqlite_busy: [:elapsed_ms, :retries],
    xqlite_commit: [],
    xqlite_log: [:code, :message],
    xqlite_progress: [:elapsed_ms, :ticks],
    xqlite_rollback: [],
    xqlite_update: [:action, :db_name, :rowid, :table],
    xqlite_wal: [:db_name, :wal_pages]
  }

  @counting "WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c WHERE x < 5) " <>
              "SELECT count(*) FROM c"

  for_each_opener "tags and handles" do
    property "the tag of a message is the atom the registration gave", %{conn: conn} do
      check all(tag <- tag(), max_runs: 2000) do
        assert {:ok, progress} =
                 Xqlite.register_progress_hook(conn, self(), every_n: 1, tag: tag)

        assert {:ok, rollback} = Xqlite.register_rollback_hook(conn, self(), tag: tag)

        :ok = NIF.begin(conn, :deferred)
        {:ok, _} = NIF.query(conn, @counting, [])
        :ok = NIF.rollback(conn)
        :ok = Xqlite.unregister_progress_hook(conn, progress)
        :ok = Xqlite.unregister_rollback_hook(conn, rollback)

        assert tags(received()) == [xqlite_progress: tag, xqlite_rollback: tag]
      end
    end

    property "the tag of a backup's messages is the atom the call gave, nil where it gave none",
             %{conn: conn} do
      :ok = NIF.execute_batch(conn, "CREATE TABLE t(v)")
      path = tmp_db_path("backup_tag")

      check all(given <- one_of([constant([]), map(tag(), &[tag: &1])]), max_runs: 2000) do
        opts = [pages_per_step: 1] ++ given
        assert :ok = Xqlite.backup_with_progress(conn, path, self(), opts)

        named = for {_kind, map} <- received(), do: Map.take(map, [:db_name, :tag])
        assert named == List.duplicate(%{db_name: "main", tag: given[:tag]}, 2)
      end
    end

    test "the anchor: a handle of 64 bits answers :ok, one past either end an error",
         %{conn: conn} do
      for {kind, _twin} <- @twins, {handle, past} <- [{0, -1}, {2 ** 64 - 1, 2 ** 64}] do
        assert :ok = unregister(kind, conn, handle)
        assert {:error, {:invalid_hook_handle, ^past}} = unregister(kind, conn, past)
      end
    end

    property "every twin answers :ok for a handle nothing issued, and an error past 64 bits",
             %{conn: conn} do
      wide =
        map({integer(0..200), integer(-1000..1000)}, fn {bits, off} -> 2 ** bits + off end)

      handles = one_of([wide, map(wide, &-/1), integer(0..(2 ** 64 - 1))])

      check all(handle <- handles, max_runs: 2000) do
        inside? = handle in 0..(2 ** 64 - 1)
        expected = if inside?, do: :ok, else: {:error, {:invalid_hook_handle, handle}}
        for {kind, _twin} <- @twins, do: assert(expected == unregister(kind, conn, handle))
      end
    end
  end

  test "a handle unregisters through its twin, and its messages alone stop" do
    {conn, holder} = open_two("hook_twins")
    kinds = @twins |> Map.keys() |> Enum.sort()

    for kind <- kinds do
      kept = register(kind, conn, :kept)
      assert :ok = unregister(kind, conn, register(kind, conn, :removed))
      assert {:error, {:invalid_hook_handle, _}} = unregister(kind, conn, kept + 2 ** 64)
    end

    fire_every_hook(conn, holder)
    assert tags(received()) == Enum.map(kinds, &{&1, :kept})
  end

  test "every kind sends its facts with the tag, and with nil where none was given" do
    {conn, holder} = open_two("hook_facts")
    for kind <- Map.keys(@facts), tag <- [:ear, nil], do: register(kind, conn, tag)

    fire_every_hook(conn, holder)

    shapes =
      for {kind, map} <- received(), uniq: true do
        {tag, facts} = Map.pop!(map, :tag)
        {kind, tag, facts |> Map.keys() |> Enum.sort()}
      end

    expected = for {kind, facts} <- @facts, tag <- [:ear, nil], do: {kind, tag, facts}
    assert Enum.sort(shapes) == Enum.sort(expected)
  end

  test "one process tells two connections apart by their tags" do
    {left, left_holder} = open_two("hook_left")
    {right, right_holder} = open_two("hook_right")
    kinds = @facts |> Map.delete(:xqlite_log) |> Map.keys() |> Enum.sort()

    for kind <- kinds do
      register(kind, left, :left)
      register(kind, right, :right)
    end

    fire_every_hook(left, left_holder)
    assert tags(received()) == Enum.map(kinds, &{&1, :left})

    fire_every_hook(right, right_holder)
    assert tags(received()) == Enum.map(kinds, &{&1, :right})
  end

  test "one process tells the messages of two backups apart" do
    {left, _holder} = open_two("backup_left")
    {right, _holder} = open_two("backup_right")
    :ok = NIF.execute_batch(right, "ATTACH ':memory:' AS side")
    :ok = NIF.execute_batch(right, "CREATE TABLE side.a(v); CREATE TABLE side.b(v)")
    left_args = [left, tmp_db_path("left_copy"), self(), [pages_per_step: 1, tag: :left]]
    right_opts = [pages_per_step: 1, tag: :right, db_name: "side"]
    right_args = [right, tmp_db_path("right_copy"), self(), right_opts]

    copies =
      for args <- [left_args, right_args], do: Task.async(Xqlite, :backup_with_progress, args)

    assert Task.await_many(copies) == [:ok, :ok]

    messages = for {:xqlite_backup_progress, map} <- received(), do: map

    assert Enum.group_by(messages, &{&1.tag, &1.db_name}, & &1.remaining) ==
             %{{:left, "main"} => [1, 0], {:right, "side"} => [2, 1, 0]}

    keys = messages |> Enum.map(&Map.keys/1) |> Enum.uniq()
    assert Enum.map(keys, &Enum.sort/1) == [[:db_name, :remaining, :status, :tag, :total]]
  end

  test "the telemetry bridge makes one event of every message" do
    {conn, holder} = open_two("hook_bridge")
    {:ok, bridge} = Xqlite.Telemetry.bridge(conn, progress: [every_n: 1])
    {:ok, log_bridge} = Xqlite.Telemetry.bridge_log()
    for kind <- Map.keys(@facts), do: register(kind, conn, nil)

    hooks = for {hook, _handle} <- bridge.hook_handles ++ log_bridge.hook_handles, do: hook
    handler_id = attach_capture(for hook <- hooks, do: [:xqlite, :hook, hook])

    fire_every_hook(conn, holder)
    # Each bridge answers once it has handled every message sent to it before.
    for %{pid: pid} <- [bridge, log_bridge], do: :sys.get_state(pid)

    messages = received()
    sent = for {kind, %{}} <- messages, do: "#{kind}"
    emitted = for {:telemetry_event, [_, _, hook], _, _} <- messages, do: "xqlite_#{hook}"

    assert Enum.sort(Enum.uniq(emitted)) == Enum.sort(for hook <- hooks, do: "xqlite_#{hook}")
    assert Enum.frequencies(emitted) == Enum.frequencies(sent)

    detach(handler_id)
    :ok = Xqlite.Telemetry.unbridge(bridge)
    :ok = Xqlite.Telemetry.unbridge(log_bridge)
  end

  # An atom holds at most 255 characters, so past 255 bytes some are not ASCII.
  defp tag do
    letters = [?a..?z, ?à..?ÿ, ?а..?я, 0x1F600..0x1F64F]

    one_of([
      atom(:alphanumeric),
      member_of([nil, true, :"", :café, :щ]),
      atom_of_bytes(255),
      atom_of_bytes(256),
      map(string(letters, max_length: 255), &String.to_atom/1)
    ])
  end

  defp atom_of_bytes(bytes) do
    map(integer((bytes - 255)..div(bytes, 2)), fn accented ->
      String.to_atom(
        String.duplicate("é", accented) <> String.duplicate("a", bytes - 2 * accented)
      )
    end)
  end

  # A connection to a WAL database and a second one that can hold its write lock.
  defp open_two(name) do
    path = tmp_db_path(name)
    {:ok, conn} = Xqlite.open(path)
    {:ok, holder} = Xqlite.open(path)
    :ok = NIF.execute_batch(conn, "CREATE TABLE t(v TEXT)")
    :ok = Xqlite.set_busy_policy(conn, max_retries: 2, sleep_ms: 0)
    on_exit(fn -> for c <- [conn, holder], do: assert(:ok = NIF.close(c)) end)
    {conn, holder}
  end

  defp register(:xqlite_log, _conn, tag) do
    assert {:ok, handle} = Xqlite.register_log_hook(self(), tag: tag)
    on_exit(fn -> Xqlite.unregister_log_hook(handle) end)
    handle
  end

  defp register(:xqlite_progress, conn, tag) do
    assert {:ok, handle} = Xqlite.register_progress_hook(conn, self(), every_n: 1, tag: tag)
    handle
  end

  defp register(kind, conn, tag) do
    assert {:ok, handle} = apply(Xqlite, @on_a_connection[kind], [conn, self(), [tag: tag]])
    handle
  end

  defp unregister(:xqlite_log, _conn, handle), do: Xqlite.unregister_log_hook(handle)
  defp unregister(kind, conn, handle), do: apply(Xqlite, @twins[kind], [conn, handle])

  # The write is an update, a commit, a WAL append and progress; the join on a
  # column without an index makes SQLite log the index it builds; the last write
  # meets the lock the other connection holds.
  defp fire_every_hook(conn, holder) do
    insert =
      "INSERT INTO t WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c " <>
        "WHERE x < 30) SELECT 'v' || x FROM c"

    {:ok, 30} = NIF.execute(conn, insert, [])
    :ok = NIF.begin(conn, :deferred)
    :ok = NIF.rollback(conn)
    {:ok, _} = NIF.query(conn, "SELECT count(*) FROM t AS a, t AS b WHERE a.v = b.v", [])
    :ok = NIF.begin(holder, :immediate)
    {:error, {:database_busy, _}} = Xqlite.execute(conn, "INSERT INTO t VALUES ('w')")
    :ok = NIF.rollback(holder)
  end

  defp tags(messages) do
    Enum.sort(for {kind, %{tag: tag}} <- messages, uniq: true, do: {kind, tag})
  end

  defp received do
    receive do
      message -> [message | received()]
    after
      0 -> []
    end
  end
end
