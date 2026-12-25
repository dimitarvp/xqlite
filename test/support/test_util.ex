defmodule Xqlite.TestUtil do
  import StreamData, only: [constant: 1, list_of: 2, member_of: 1, one_of: 1, tuple: 1]

  alias XqliteNIF, as: NIF

  # A list of: an ExUnit tag, a `describe` block prefix, and a MFA to open a connection.
  # This data structure is used to generate tests for different DB types.
  @connection_openers [
    {:memory_private, "private in-memory DB", {__MODULE__, :open_in_memory, []}},
    {:file_temp, "temporary file DB", {__MODULE__, :open_temporary, []}}
  ]

  @tag_to_mfa_map Map.new(@connection_openers, fn {tag, _prefix, mfa} -> {tag, mfa} end)

  # Unique tmp-file DB path with self-registered cleanup: the file and its
  # -wal/-shm/-journal siblings are removed on test exit. LIFO caveat: call
  # this BEFORE registering a conn-closing on_exit so removal runs after
  # the close.
  def tmp_db_path(kind) when is_binary(kind) do
    path =
      Path.join(
        System.tmp_dir!(),
        "xqlite_#{kind}_#{System.pid()}_#{:erlang.unique_integer([:positive])}.db"
      )

    ExUnit.Callbacks.on_exit(fn ->
      for ext <- ["", "-wal", "-shm", "-journal"], do: File.rm(path <> ext)
    end)

    path
  end

  defp open_and_configure({mod, fun, args}) do
    with {:ok, conn} <- apply(mod, fun, args),
         {:ok, _} <- NIF.set_pragma(conn, "journal_mode", "WAL"),
         {:ok, _} <- NIF.set_pragma(conn, "journal_size_limit", 0),
         {:ok, _} <- NIF.set_pragma(conn, "cache_size", -1000),
         {:ok, _} <- NIF.set_pragma(conn, "foreign_keys", true) do
      {:ok, conn}
    end
  end

  def open_in_memory, do: open_and_configure({NIF, :open_in_memory, [":memory:"]})
  def open_temporary, do: open_and_configure({NIF, :open_temporary, []})

  @doc """
  Returns a list of connection opener strategies for test generation.
  Each element is `{ex_unit_tag, description_prefix, opener_mfa}`.
  """
  def connection_openers, do: @connection_openers

  @doc """
  Finds the opener MFA tuple based on the tag present in the ExUnit context map.

  Raises an error if a known tag key isn't found in the context.
  """
  def find_opener_mfa!(context) when is_map(context) do
    # Find the first known tag that exists as a key in the context map
    # Get known tags from the source map keys directly
    found_tag = Enum.find(Map.keys(@tag_to_mfa_map), fn tag -> Map.has_key?(context, tag) end)

    # Raise an error if no known tag is found in the context
    if !found_tag do
      raise """
      Could not determine current test tag from context needed to find opener MFA.
      Expected one of #{inspect(Map.keys(@tag_to_mfa_map))} to be a key in context map.
      Context: #{inspect(context)}
      """
    end

    # Lookup and return the MFA using the found tag
    Map.fetch!(@tag_to_mfa_map, found_tag)
  end

  @action_kinds ~w(create_index create_table create_temp_index create_temp_table
    create_temp_trigger create_temp_view create_trigger create_view delete drop_index drop_table
    drop_temp_index drop_temp_table drop_temp_trigger drop_temp_view drop_trigger drop_view insert
    pragma read select transaction update attach detach alter_table reindex analyze create_vtable
    drop_vtable function savepoint recursive unknown)a

  @doc """
  Generates what puts an authorizer on a connection: what holds the busy slot (nothing, an
  observer or a policy) and a deny list (none, or any list of the kinds outside `excluded`).
  """
  def authorizer_draw(excluded) do
    kinds = @action_kinds -- excluded
    deny = kinds |> member_of() |> list_of(max_length: 6)
    tuple({member_of([:nothing, :observer, :policy]), one_of([constant(:none), deny])})
  end

  @doc "Installs a draw of `authorizer_draw/1` on `conn`, failing the test if a step fails."
  def install_draw(conn, {holder, deny}) do
    case holder do
      :nothing -> :ok
      :observer -> {:ok, _handle} = Xqlite.register_busy_observer(conn, self())
      :policy -> :ok = Xqlite.set_busy_policy(conn, max_retries: 1)
    end

    if deny == :none, do: :ok, else: Xqlite.set_authorizer(conn, deny)
  end

  @doc """
  Returns the absolute path to the compiled test SQLite extension (without file suffix).
  SQLite's load_extension strips/adds the platform suffix automatically.
  """
  def test_extension_path do
    Path.join([__DIR__, "ext", "xqlite_test_ext"])
  end

  @doc """
  Fills in the verify function a PRAGMA write-test row may leave out, so a
  row of two elements generates its tests like a row of three.
  """
  def write_case({name, values, verify_fun}), do: {name, values, verify_fun}
  def write_case({name, values}), do: {name, values, nil}

  def normalize_test_values(values) do
    Enum.map(values, fn
      {set, expected} -> {set, expected}
      value -> {value, value}
    end)
  end

  def default_verify_values(_context, _set_val, fetched_val, expected_val) do
    fetched_val in List.wrap(expected_val)
  end

  def verify_is_integer(_context, _set_val, fetched_val, _expected_val),
    do: is_integer(fetched_val)

  def verify_is_atom(_context, _set_val, fetched_val, _expected_val), do: is_atom(fetched_val)

  # Two journal modes SQLite will not leave a database in, measured: an
  # in-memory database keeps "memory" for every mode but "off", and a
  # temporary file database cannot use WAL, staying on "delete".
  def verify_journal_mode(:memory_private, "OFF", fetched, _expected), do: fetched == :off
  def verify_journal_mode(:memory_private, _set, fetched, _expected), do: fetched == :memory
  def verify_journal_mode(:file_temp, "WAL", fetched, _expected), do: fetched == :delete

  def verify_journal_mode(_context, _set, fetched, expected),
    do: fetched in List.wrap(expected)

  def verify_mmap_size_value(:memory_private, _set_val, actual, _expected_val),
    do: actual == :no_value

  def verify_mmap_size_value(:file_temp, _set_val, actual, _expected_val) do
    is_integer(actual) or actual == :no_value
  end
end
