defmodule Xqlite.Pragma do
  @moduledoc ~S"""
  Deals with [Sqlite pragmas](https://www.sqlite.org/pragma.html).

  This module deliberately omits the PRAGMAs that are deprecated, or are used with non-standard
  sqlite compile options, or are intended for testing sqlite.

  Bad input is an answer here, not a raise. A key that is neither an atom nor
  a string answers `{:error, {:invalid_pragma_name, key}}`, a value a pragma
  cannot take `{:error, {:invalid_pragma_value, _}}`, and an argument a
  pragma cannot take `{:error, {:invalid_pragma_argument, _}}`. The one term
  these functions do not judge is the connection: a term that is not one
  raises `ArgumentError` from the native function it is handed to.

  Seven PRAGMAs take and answer a word or a tagged count where SQLite codes a
  mode into the number: `cache_size` is `{:pages, 0..2_147_483_647}` or
  `{:kib, 1..2_147_483_648}`, `wal_autocheckpoint` and `cache_spill` `:off` or
  a count from 1, `journal_size_limit` `:unlimited` or a count from 0, and
  `analysis_limit`, `soft_heap_limit` and `hard_heap_limit` `:unlimited` or a
  count from 1. The bare coded number is rejected. `Xqlite.open/2` uses these
  forms too. `journal_mode`, `locking_mode` and `encoding` answer their word
  as an atom (`:wal`, `:exclusive`, `:utf8`, `:utf16le`, `:utf16be`) and take
  it as an atom or as text in any case. `busy_timeout` takes `:infinity`, which
  is not forever: it stores 2_147_483_647 ms, about 24.8 days, the most SQLite
  takes, and a read answers that number.

  ## The two heap limits

  `soft_heap_limit` and `hard_heap_limit` belong to the operating-system
  process, not to the connection they are written through: every connection in
  the same process sees the same limit. SQLite applies a hard limit only when
  the value lowers the current one, and it never releases it — a write of 0
  answers the limit already in force and changes nothing. A small hard limit is
  therefore permanent for the life of the process, and everything that
  allocates after it fails with an out-of-memory error.

  Neither limit makes SQLite free the pages its connections have cached:

    * `soft_heap_limit` is stored and read back, and every cached page stays.
      What it does is stop the caches from growing: at the limit, a connection
      that needs a page reuses one of its own, if it can, instead of allocating.
    * At `hard_heap_limit` the allocation fails, and even a plain read answers
      `{:error, {:sqlite_failure, %{code: 7, extended_code: 7, message: message}}}`.
      `Xqlite.open/2` lets each connection cache 64 MB unless `:cache_size` says less, so
      the caches alone can reach a hard limit. A `soft_heap_limit` below the hard one
      stops them first.

  `Xqlite.shrink_memory/1` frees the cached pages one connection is not using.
  """

  alias Xqlite.PragmaSpec

  @type name :: String.t() | atom()
  @type pragma_opts :: keyword()
  @type pragma_key :: String.t() | atom()
  @type pragma_value ::
          String.t() | integer() | boolean() | atom() | {:pages | :kib, integer()}

  @typedoc """
  What a read function answers.

  `:no_value` is the answer whenever the connection has no row for the
  PRAGMA: `mmap_size` on a database that is not a file, and
  `legacy_file_format`, which answers it on every database. It is a reading,
  not a value — no write takes it back.
  """
  @type get_result ::
          {:ok,
           :no_value
           | integer()
           | float()
           | boolean()
           | atom()
           | String.t()
           | list()
           | {:pages | :kib, non_neg_integer()}
           | nil}
          | Xqlite.error()

  @type list_result :: {:ok, list()} | Xqlite.error()

  @type auto_vacuum_key :: 0 | 1 | 2
  @type auto_vacuum_value :: :none | :full | :incremental
  @type secure_delete_key :: 0 | 1 | 2
  @type secure_delete_value :: true | false | :fast
  @type synchronous_key :: 0 | 1 | 2 | 3
  @type synchronous_value :: :off | :normal | :full | :extra
  @type temp_store_key :: 0 | 1 | 2
  @type temp_store_value :: :default | :file | :memory

  @signed_i32 -2_147_483_648..0x7FFFFFFF
  @u32 0..0x7FFFFFFF
  @positive_i32 1..0x7FFFFFFF
  @bool 0..1

  @page_count 1..4_294_967_294
  @heap_limit 1..0x7FFFFFFFFFFFFFFF
  @worker_threads 0..8
  @journal_size 0..0x7FFFFFFFFFFFFFFF
  @mmap_size 0..0x1000000000

  @true_words ~w(on yes true)
  @false_words ~w(off no false)

  @coded %{
    {:analysis_limit, :unlimited} => 0,
    {:cache_spill, :off} => 0,
    {:hard_heap_limit, :unlimited} => 0,
    {:journal_size_limit, :unlimited} => -1,
    {:soft_heap_limit, :unlimited} => 0,
    {:wal_autocheckpoint, :off} => 0
  }

  @schema %{
    application_id: %PragmaSpec{
      return_type: :int,
      read_arities: [0],
      db_name_prefix: true,
      writable: true,
      valid_values: @signed_i32
    },
    analysis_limit: %PragmaSpec{
      return_type: :int,
      read_arities: [0],
      writable: true,
      valid_values: @positive_i32
    },
    busy_timeout: %PragmaSpec{
      return_type: :int,
      read_arities: [0],
      writable: true,
      valid_values: @u32
    },
    cache_size: %PragmaSpec{
      return_type: :int,
      read_arities: [0],
      db_name_prefix: true,
      writable: true
    },
    # A value between 1 and the cache's own page count is stored as written but
    # reads back as that page count, so a read after a write can differ.
    cache_spill: %PragmaSpec{
      return_type: :int,
      read_arities: [0],
      writable: true,
      valid_values: @positive_i32
    },
    data_version: %PragmaSpec{return_type: :int, read_arities: [0]},
    freelist_count: %PragmaSpec{
      return_type: :int,
      read_arities: [0],
      db_name_prefix: true
    },
    hard_heap_limit: %PragmaSpec{
      return_type: :int,
      read_arities: [0],
      writable: true,
      valid_values: @heap_limit
    },
    journal_size_limit: %PragmaSpec{
      return_type: :int,
      read_arities: [0],
      db_name_prefix: true,
      writable: true,
      valid_values: @journal_size
    },
    legacy_file_format: %PragmaSpec{return_type: :int, read_arities: [0]},
    max_page_count: %PragmaSpec{
      return_type: :int,
      read_arities: [0],
      db_name_prefix: true,
      writable: true,
      valid_values: @page_count
    },
    mmap_size: %PragmaSpec{
      return_type: :int,
      read_arities: [0],
      db_name_prefix: true,
      writable: true,
      valid_values: @mmap_size
    },
    page_count: %PragmaSpec{
      return_type: :int,
      read_arities: [0],
      db_name_prefix: true
    },
    page_size: %PragmaSpec{
      return_type: :int,
      read_arities: [0],
      db_name_prefix: true,
      writable: true,
      valid_values: [512, 1024, 2048, 4096, 8192, 16384, 32768, 65536]
    },
    soft_heap_limit: %PragmaSpec{
      return_type: :int,
      read_arities: [0],
      writable: true,
      valid_values: @heap_limit
    },
    threads: %PragmaSpec{
      return_type: :int,
      read_arities: [0],
      writable: true,
      valid_values: @worker_threads
    },
    user_version: %PragmaSpec{
      return_type: :int,
      read_arities: [0],
      db_name_prefix: true,
      writable: true,
      valid_values: @signed_i32
    },
    wal_autocheckpoint: %PragmaSpec{
      return_type: :int,
      read_arities: [0],
      writable: true,
      valid_values: @positive_i32
    },
    auto_vacuum: %PragmaSpec{
      return_type: :int,
      read_arities: [0],
      db_name_prefix: true,
      writable: true,
      valid_values: 0..2,
      int_mapping: %{0 => :none, 1 => :full, 2 => :incremental}
    },
    secure_delete: %PragmaSpec{
      return_type: :int,
      read_arities: [0],
      db_name_prefix: true,
      writable: true,
      # SQLite reads a non-zero integer here as the boolean "true", so 2 stores
      # 1: the "fast" mode is reachable by its word alone.
      valid_values: 0..1,
      int_mapping: %{0 => false, 1 => true, 2 => :fast}
    },
    synchronous: %PragmaSpec{
      return_type: :int,
      read_arities: [0],
      db_name_prefix: true,
      writable: true,
      valid_values: [0, 1, 2, 3, "OFF", "NORMAL", "FULL", "EXTRA"],
      int_mapping: %{0 => :off, 1 => :normal, 2 => :full, 3 => :extra}
    },
    temp_store: %PragmaSpec{
      return_type: :int,
      read_arities: [0],
      writable: true,
      valid_values: [0, 1, 2, "DEFAULT", "FILE", "MEMORY"],
      int_mapping: %{0 => :default, 1 => :file, 2 => :memory}
    },
    automatic_index: %PragmaSpec{
      return_type: :bool,
      read_arities: [0],
      writable: true,
      valid_values: @bool
    },
    cell_size_check: %PragmaSpec{
      return_type: :bool,
      read_arities: [0],
      writable: true,
      valid_values: @bool
    },
    checkpoint_fullfsync: %PragmaSpec{
      return_type: :bool,
      read_arities: [0],
      writable: true,
      valid_values: @bool
    },
    defer_foreign_keys: %PragmaSpec{
      return_type: :bool,
      read_arities: [0],
      writable: true,
      valid_values: @bool
    },
    foreign_keys: %PragmaSpec{
      return_type: :bool,
      read_arities: [0],
      writable: true,
      valid_values: @bool
    },
    fullfsync: %PragmaSpec{
      return_type: :bool,
      read_arities: [0],
      writable: true,
      valid_values: @bool
    },
    ignore_check_constraints: %PragmaSpec{
      return_type: :bool,
      read_arities: [0],
      writable: true,
      valid_values: @bool
    },
    legacy_alter_table: %PragmaSpec{
      return_type: :bool,
      read_arities: [0],
      writable: true,
      valid_values: @bool
    },
    query_only: %PragmaSpec{
      return_type: :bool,
      read_arities: [0],
      writable: true,
      valid_values: @bool
    },
    read_uncommitted: %PragmaSpec{
      return_type: :bool,
      read_arities: [0],
      writable: true,
      valid_values: @bool
    },
    recursive_triggers: %PragmaSpec{
      return_type: :bool,
      read_arities: [0],
      writable: true,
      valid_values: @bool
    },
    reverse_unordered_selects: %PragmaSpec{
      return_type: :bool,
      read_arities: [0],
      writable: true,
      valid_values: @bool
    },
    trusted_schema: %PragmaSpec{
      return_type: :bool,
      read_arities: [0],
      writable: true,
      valid_values: @bool
    },
    encoding: %PragmaSpec{
      return_type: :text,
      read_arities: [0],
      writable: true,
      valid_values: ~w(UTF-8 UTF-16 UTF-16le UTF-16be UTF8 UTF16 UTF16le UTF16be)
    },
    journal_mode: %PragmaSpec{
      return_type: :text,
      read_arities: [0],
      db_name_prefix: true,
      writable: true,
      valid_values: ~w(DELETE TRUNCATE PERSIST MEMORY WAL OFF)
    },
    locking_mode: %PragmaSpec{
      return_type: :text,
      read_arities: [0],
      db_name_prefix: true,
      writable: true,
      valid_values: ~w(NORMAL EXCLUSIVE)
    },
    integrity_check: %PragmaSpec{
      return_type: :list,
      read_arities: [0, 1],
      db_name_prefix: true
    },
    quick_check: %PragmaSpec{
      return_type: :list,
      read_arities: [0, 1],
      db_name_prefix: true
    },
    collation_list: %PragmaSpec{return_type: :list, read_arities: [0]},
    compile_options: %PragmaSpec{return_type: :list, read_arities: [0]},
    database_list: %PragmaSpec{return_type: :list, read_arities: [0]},
    foreign_key_check: %PragmaSpec{
      return_type: :list,
      read_arities: [0, 1],
      db_name_prefix: true
    },
    foreign_key_list: %PragmaSpec{return_type: :list, read_arities: [1]},
    function_list: %PragmaSpec{return_type: :list, read_arities: [0]},
    index_info: %PragmaSpec{
      return_type: :list,
      read_arities: [1],
      db_name_prefix: true
    },
    index_list: %PragmaSpec{
      return_type: :list,
      read_arities: [1],
      db_name_prefix: true
    },
    index_xinfo: %PragmaSpec{
      return_type: :list,
      read_arities: [1],
      db_name_prefix: true
    },
    module_list: %PragmaSpec{return_type: :list, read_arities: [0]},
    pragma_list: %PragmaSpec{return_type: :list, read_arities: [0]},
    table_info: %PragmaSpec{
      return_type: :list,
      read_arities: [1],
      db_name_prefix: true
    },
    table_xinfo: %PragmaSpec{
      return_type: :list,
      read_arities: [1],
      db_name_prefix: true
    }
  }

  @words @coded
         |> Map.new(fn {{name, word}, coded} -> {{Atom.to_string(name), coded}, word} end)
         |> Map.merge(
           for {name, %PragmaSpec{int_mapping: %{} = mapping}} <- @schema,
               {code, mapped} <- mapping,
               form <- [code, mapped |> to_string() |> String.upcase()],
               into: %{},
               do: {{Atom.to_string(name), form}, mapped}
         )
         |> Map.merge(
           for {name, %PragmaSpec{return_type: :text, writable: true} = spec} <- @schema,
               word <- spec.valid_values,
               form <- [word, String.downcase(word)],
               into: %{},
               do:
                 {{Atom.to_string(name), form},
                  word |> String.downcase() |> String.replace("-", "") |> String.to_atom()}
         )

  @all @schema |> Map.keys() |> Enum.sort()

  @string_to_atom_map Map.new(@all, fn key -> {Atom.to_string(key), key} end)

  @readable_with_zero_args @schema
                           |> Enum.filter(fn {_, s} -> 0 in s.read_arities end)
                           |> Enum.map(fn {name, _} -> name end)
                           |> Enum.sort()

  @readable_with_one_arg @schema
                         |> Enum.filter(fn {_, s} -> 1 in s.read_arities end)
                         |> Enum.map(fn {name, _} -> name end)
                         |> Enum.sort()

  @writable @schema
            |> Enum.filter(fn {_, s} -> s.writable end)
            |> Enum.map(fn {name, _} -> name end)
            |> Enum.sort()

  @returning_boolean @schema
                     |> Enum.filter(fn {_, s} -> s.return_type == :bool end)
                     |> Enum.map(fn {name, _} -> name end)
                     |> Enum.sort()

  @returning_int @schema
                 |> Enum.filter(fn {_, s} -> s.return_type == :int end)
                 |> Enum.map(fn {name, _} -> name end)
                 |> Enum.sort()

  @returning_text @schema
                  |> Enum.filter(fn {_, s} -> s.return_type == :text end)
                  |> Enum.map(fn {name, _} -> name end)
                  |> Enum.sort()

  @returning_list @schema
                  |> Enum.filter(fn {_, s} -> s.return_type == :list end)
                  |> Enum.map(fn {name, _} -> name end)
                  |> Enum.sort()

  @valid_write_arg_values @schema
                          |> Enum.filter(fn {_, s} -> s.writable and s.valid_values != nil end)
                          |> Map.new(fn {name, s} -> {name, s.valid_values} end)

  @doc ~S"""
  Returns a map of all supported PRAGMAs keyed by name, with `%PragmaSpec{}`
  structs describing each PRAGMA's capabilities.
  """
  @spec schema() :: %{atom() => PragmaSpec.t()}
  def schema, do: @schema

  @doc ~S"""
  Returns a map of writable PRAGMAs to their allowed value specs.
  """
  @spec valid_write_arg_values() :: %{atom() => Range.t() | list()}
  def valid_write_arg_values, do: @valid_write_arg_values

  @doc ~S"""
  Checks a value against a PRAGMA's spec and answers the form SQLite is given.

  This is the one rule `put/4` and the connection options of `Xqlite.open/2`
  both apply, so the two cannot drift apart.
  The name is matched without regard to case; the value is judged by what
  the pragma stores:

    * a true/false pragma takes `true`, `false`, `1`, `0`, and the words
      `on`, `off`, `yes`, `no`, `true` and `false` as atoms or strings in
      any case. It answers `1` or `0`.
    * a pragma that stores a number takes an integer inside the range its
      spec gives and nothing else — a boolean is rejected, because SQLite
      would write it as `ON` and store zero. `busy_timeout` alone also takes
      `:infinity` and answers 2_147_483_647 for it, about 24.8 days in ms.
    * a pragma that names a mode takes the words its spec lists, as atoms
      or strings in any case, and the integers its spec lists. It answers
      the spec's own upper-case spelling of the word.
    * a pragma whose number codes a mode takes its word or tagged count.

  Answers `{:ok, value_for_sqlite}`, or one of:

    * `{:error, {:invalid_pragma_value, %{pragma: name, value: value}}}` —
      including for `nil`, which no pragma takes.
    * `{:error, {:read_only_pragma, name}}` — the pragma cannot be written.
    * `{:error, {:unknown_pragma, name}}` for a name this module does not
      model, atom or string alike, and `{:error, {:invalid_pragma_name,
      key}}` for a key that is neither; `put/4` answers both.
  """
  @spec check_value(pragma_key(), term()) :: {:ok, pragma_value()} | Xqlite.error()
  def check_value(key, value) do
    with {:ok, name} <- resolve_name(key),
         {:ok, spec} <- writable_spec(name),
         :error <- Map.fetch(@coded, {name, value}) do
      check_spec_value(name, spec, value)
    end
  end

  @doc """
  Answers the name this module knows a key by, with its case folded the way
  `get/3,4` and `put/4` fold it: `{:ok, :foreign_keys}` for `"FOREIGN_KEYS"`.

  A name outside the typed schema answers `{:error, {:unknown_pragma, key}}`
  and a key that is neither an atom nor a string
  `{:error, {:invalid_pragma_name, key}}`, so a caller that hands SQLite the
  name itself can still do so, spelled as the caller wrote it.
  """
  @spec canonical_name(pragma_key()) :: {:ok, atom()} | Xqlite.error()
  def canonical_name(key), do: resolve_name(key)

  @doc false
  @spec reading(String.t(), term()) :: term()
  def reading("cache_size", count) when is_integer(count) do
    case count < 0 do
      true -> {:kib, -count}
      false -> {:pages, count}
    end
  end

  def reading(name, value), do: Map.get(@words, {name, value}, value)

  defp resolve_name(key) when is_atom(key) do
    case Map.fetch(@string_to_atom_map, downcased_name(key)) do
      {:ok, name} -> {:ok, name}
      :error -> {:error, {:unknown_pragma, key}}
    end
  end

  defp resolve_name(key) when is_binary(key) do
    case Map.fetch(@string_to_atom_map, String.downcase(key, :ascii)) do
      {:ok, name} -> {:ok, name}
      :error -> {:error, {:unknown_pragma, key}}
    end
  end

  defp resolve_name(key), do: {:error, {:invalid_pragma_name, key}}

  defp downcased_name(key) do
    key
    |> Atom.to_string()
    |> String.downcase(:ascii)
  end

  defp writable_spec(name) do
    case Map.get(@schema, name) do
      %PragmaSpec{writable: true} = spec -> {:ok, spec}
      %PragmaSpec{} -> {:error, {:read_only_pragma, name}}
      nil -> {:error, {:unknown_pragma, name}}
    end
  end

  defp check_spec_value(name, %PragmaSpec{return_type: :bool}, value) do
    case boolean_form(value) do
      {:ok, _} = ok -> ok
      :error -> invalid_value(name, value)
    end
  end

  # A spec that maps its integers to words takes those words too, as an atom or
  # a string, in any case, and answers the spec's own spelling of the word.
  # SQLite reads `secure_delete = 2` as the boolean "true", so the word is the
  # only form that reaches the third mode: the word is what gets written.
  defp check_spec_value(name, %PragmaSpec{int_mapping: mapping}, value)
       when is_map(mapping) and (is_atom(value) or is_binary(value)) do
    case mapped_word(mapping, value) do
      {:ok, _} = ok -> ok
      :error -> invalid_value(name, value)
    end
  end

  defp check_spec_value(name, %PragmaSpec{valid_values: values}, value) when is_list(values) do
    case listed_form(values, value) do
      {:ok, _} = ok -> ok
      :error -> invalid_value(name, value)
    end
  end

  defp check_spec_value(:cache_size, _spec, {:pages, count}) when count in 0..0x7FFFFFFF,
    do: {:ok, count}

  defp check_spec_value(:cache_size, _spec, {:kib, count}) when count in 1..0x80000000,
    do: {:ok, -count}

  defp check_spec_value(:busy_timeout, _spec, :infinity), do: {:ok, 0x7FFFFFFF}

  defp check_spec_value(name, %PragmaSpec{valid_values: range}, value)
       when is_struct(range, Range) and is_integer(value) do
    case value in range do
      true -> {:ok, value}
      false -> invalid_value(name, value)
    end
  end

  defp check_spec_value(name, _spec, value), do: invalid_value(name, value)

  defp invalid_value(name, value) do
    {:error, {:invalid_pragma_value, %{pragma: name, value: value}}}
  end

  defp mapped_word(mapping, value) do
    word = word_of(value)
    words = Map.values(mapping)

    case Enum.find(words, fn mapped -> word_of(mapped) == word end) do
      nil -> mapped_boolean(words, word)
      mapped -> canonical_word(mapped)
    end
  end

  # A mapping that gives both booleans a word of their own is a truth SQLite
  # spells in six ways, so the whole boolean vocabulary reaches it and lands
  # on the mapping's own word: `:on` writes the word that stores 1. A mapping
  # of three modes gives a boolean no meaning and keeps refusing it.
  defp mapped_boolean(words, word) do
    case boolean_word(word) do
      {:ok, 1} -> boolean_of(words, true)
      {:ok, 0} -> boolean_of(words, false)
      :error -> :error
    end
  end

  defp boolean_of(words, mapped) do
    case mapped in words do
      true -> canonical_word(mapped)
      false -> :error
    end
  end

  defp canonical_word(mapped) do
    word =
      mapped
      |> to_string()
      |> String.upcase(:ascii)

    {:ok, word}
  end

  defp boolean_form(true), do: {:ok, 1}
  defp boolean_form(false), do: {:ok, 0}
  defp boolean_form(1), do: {:ok, 1}
  defp boolean_form(0), do: {:ok, 0}

  defp boolean_form(value) when is_atom(value) or is_binary(value) do
    value
    |> word_of()
    |> boolean_word()
  end

  defp boolean_form(_value), do: :error

  defp boolean_word(word) when word in @true_words, do: {:ok, 1}
  defp boolean_word(word) when word in @false_words, do: {:ok, 0}
  defp boolean_word(_word), do: :error

  defp listed_form(values, value) when is_integer(value) do
    case value in values do
      true -> {:ok, value}
      false -> :error
    end
  end

  defp listed_form(values, value) when is_atom(value) or is_binary(value) do
    word = word_of(value)

    case Enum.find(values, fn listed ->
           is_binary(listed) and String.downcase(listed) == word
         end) do
      nil -> :error
      listed -> {:ok, listed}
    end
  end

  defp listed_form(_values, _value), do: :error

  defp word_of(value) when is_binary(value), do: String.downcase(value)

  defp word_of(value) when is_atom(value) do
    value
    |> Atom.to_string()
    |> String.downcase()
  end

  @doc "Returns the names of all PRAGMAs supported by this library."
  @spec all() :: [atom()]
  def all, do: @all

  @doc "Returns the names of all readable PRAGMAs that don't require an argument."
  @spec readable_with_zero_args() :: [atom()]
  def readable_with_zero_args, do: @readable_with_zero_args

  @doc "Returns the names of all readable PRAGMAs that require one argument."
  @spec readable_with_one_arg() :: [atom()]
  def readable_with_one_arg, do: @readable_with_one_arg

  @doc "Returns the names of all writable PRAGMAs."
  @spec writable() :: [atom()]
  def writable, do: @writable

  @doc "Returns the names of all pragmas that return a boolean."
  @spec returning_boolean() :: [atom()]
  def returning_boolean, do: @returning_boolean

  @doc "Integer pragmas; `get/4` answers a mapped or coded one as a value, word or tagged count."
  @spec returning_int() :: [atom()]
  def returning_int, do: @returning_int

  @doc "Returns the pragmas SQLite answers with a word, which `get/4` answers as an atom."
  @spec returning_text() :: [atom()]
  def returning_text, do: @returning_text

  @doc "Returns the names of all pragmas that return a list."
  @spec returning_list() :: [atom()]
  def returning_list, do: @returning_list

  @doc ~S"""
  Fetches a PRAGMA's value, optionally specifying an extra argument:
  - `get(db, :auto_vacuum)` is a PRAGMA that does _not_ require an extra argument.
  - `get(db, :table_info, :users)` is a PRAGMA that does require an extra argument.

  The last argument is a list of options, and so is the third when it is a
  keyword list — the two are merged and judged together:
  - `:db_name` - a string, an atom, or `nil`, which names no database: main is then
    read (for `:locking_mode` the connection's default), except that `:integrity_check`
    and `:quick_check` check every attached database, and the name of a table or an
    index is looked for in temp, main and the attached ones, in that order.
    The values `"main"` and `"temp"` are treated specially, as in
    instruct sqlite to use the main (originally opened) database or a temporary DB
    respectively. Any other value refers to a name of an ATTACH-ed database. A name
    SQLite's own lookup does not know answers `{:error, {:no_such_database, db_name}}`
    with the name as given. The lookup is a call of its own before the statement,
    a second hold of the connection lock: a database detached between the two
    answers SQLite's own error.

  `:db_name` is the only key these functions read. Options that are no keyword
  list, a key other than `:db_name`, and a `:db_name` that is neither a
  string nor an atom are all rejected with
  `{:error, {:invalid_pragma_argument, %{pragma: name, value: value,
  reason: :invalid_options}}}` before a statement is built — `value` being
  the whole term when it is no keyword list and the `{key, value}` pair that
  could not be read when it is one. A second `:db_name`, in one list or across the third
  and the last argument, answers `value: {:db_name, second}` with `reason: :duplicate_option`,
  after any pair that cannot be read. `busy_timeout` and `wal_autocheckpoint`,
  read from this library's own state, reject a `:db_name` other than `nil`.

  A PRAGMA the connection has no row for answers `{:ok, :no_value}`:
  `get(db, :mmap_size)` on an in-memory database is the plain case, memory
  mapped I/O not applying to one. `put/4` rejects the atom as a value like
  any other the PRAGMA cannot hold.

  A known name is matched with its case folded, so `:foreign_keys`,
  `:FOREIGN_KEYS`, `"foreign_keys"` and `"FOREIGN_KEYS"` all reach the same
  PRAGMA. A name this module does not know is rejected with
  `{:error, {:unknown_pragma, name}}` before any statement is built, with or
  without an extra argument, and a key that is neither an atom nor a string
  with `{:error, {:invalid_pragma_name, key}}`. SQLite parses an unknown
  PRAGMA and ignores it, so letting one through would answer with an empty
  result and no hint that the name was wrong. The four PRAGMAs that act
  rather than read are no names here either: `Xqlite.optimize/1`,
  `Xqlite.shrink_memory/1` and `Xqlite.wal_checkpoint/3` run three of them,
  and `Xqlite.query/4` runs `incremental_vacuum` and `optimize` with a mask.
  `PRAGMA optimize` and `PRAGMA wal_checkpoint` sent without a `db_name` act on every
  attached database; `Xqlite.wal_checkpoint/3` acts on the one it is given, `"main"` by default.

  The name is resolved first, then the argument position. An extra argument
  is a scalar — a string, an atom other than `nil`, or an integer; a list
  there is the options and only when every element is a `{key, value}` pair,
  so `[]` is options too. Anything else in that position, `nil` and a plain
  list included, is rejected with `{:error, {:invalid_pragma_argument,
  %{pragma: name, value: value, reason: :not_a_scalar}}}`. What the PRAGMA
  reads with decides the rest:
  one that reads only with an argument (`:table_info` and its siblings)
  called without one answers the same shape with `reason: :missing`, and one
  with no one-argument form called with an argument answers
  `reason: :takes_no_argument` — SQLite reads `PRAGMA name(value)` on a
  writable pragma as a write, so a getter must not build it.

  Both the argument and a `:db_name` are written into the statement, so they
  have to be text: a binary whose bytes are not UTF-8 is rejected with
  `reason: :invalid_utf8`, carrying the bytes as they were given, before
  anything is built from them. One holding a NUL byte is rejected a step later,
  with `{:error, :null_byte_in_string}`, because SQLite's tokenizer would stop
  at the NUL and read a shorter statement than we built.

  An integer argument is written into the statement as a number and a string
  or an atom as a quoted name, which is what each PRAGMA reads:
  `:integrity_check` and `:quick_check` take the most errors to report, and
  the rest the name of a table or an index. For
  `:table_info`, `:table_xinfo`, `:index_list` and `:foreign_key_list`, a
  name no table or view carries answers `{:error, {:no_such_table, name}}`,
  and for `:index_info` and `:index_xinfo` one no index carries
  `{:error, {:no_such_index, name}}`, the name as given; a table without
  indexes or foreign keys still answers `{:ok, []}`. `:foreign_key_check`,
  `:integrity_check` and `:quick_check` answer SQLite's own
  `{:error, {:no_such_table, name}}`, and a number handed to
  `:foreign_key_check`, which reads a table name, is one of those names.
  Every read of `:integrity_check` and `:quick_check` answers `{:ok, findings}`, SQLite's
  rows as strings, `["ok"]` for a clean database, with or without a number or a `:db_name`.
  """
  @spec get(Xqlite.conn(), pragma_key(), term(), pragma_opts()) :: get_result()
  def get(db, key, arg_or_opts \\ [], opts \\ [])

  def get(db, key, arg_or_opts, opts) do
    with {:ok, name} <- resolve_name(key),
         {:ok, spec} <- known_spec(name),
         {:ok, options} <- merged_options(name, arg_or_opts, opts),
         :ok <- known_db_name(db, options[:db_name]) do
      read_pragma(db, name, spec, arg_or_opts, options)
    end
  end

  defp known_db_name(_db, nil), do: :ok

  defp known_db_name(db, name),
    do: db |> XqliteNIF.txn_state(to_string(name)) |> db_name_answer(name)

  defp db_name_answer({:ok, _state}, _name), do: :ok

  defp db_name_answer({:error, {:no_such_database, _text}}, name),
    do: {:error, {:no_such_database, name}}

  defp db_name_answer(error, _name), do: error

  # The third argument is options too when it is a keyword list, so both are
  # judged and merged before the argument position is sorted out.
  defp merged_options(name, arg_or_opts, opts) when is_list(arg_or_opts) do
    case Keyword.keyword?(arg_or_opts) do
      true -> check_options(name, arg_or_opts, opts)
      false -> check_options(name, [], opts)
    end
  end

  defp merged_options(name, _arg, opts), do: check_options(name, [], opts)

  defp check_options(name, head, opts) do
    case Keyword.keyword?(opts) do
      true -> judge_options(name, head ++ opts)
      false -> {:error, invalid_argument(name, opts, :invalid_options)}
    end
  end

  defp judge_options(name, options) do
    case {Enum.find(options, &unreadable_option?/1), Keyword.get_values(options, :db_name)} do
      {nil, [_first, second | _rest]} ->
        {:error, invalid_argument(name, {:db_name, second}, :duplicate_option)}

      {nil, _once} ->
        judge_option_text(name, options)

      {pair, _values} ->
        {:error, invalid_argument(name, pair, :invalid_options)}
    end
  end

  # A `:db_name` becomes part of the statement, so bytes that are no UTF-8 are
  # no name: they are refused here, before anything is built from them.
  defp judge_option_text(name, options) do
    case Enum.find(options, &unreadable_text?/1) do
      {_key, value} -> {:error, invalid_argument(name, value, :invalid_utf8)}
      _no_pair -> {:ok, options}
    end
  end

  defp unreadable_text?({_key, value}), do: not_utf8?(value)
  defp unreadable_text?(_pair), do: false

  defp not_utf8?(value) when is_binary(value), do: not String.valid?(value)
  defp not_utf8?(_value), do: false

  defp unreadable_option?({:db_name, value}), do: not (is_binary(value) or is_atom(value))
  defp unreadable_option?(_pair), do: true

  defp read_pragma(db, name, spec, arg_or_opts, opts) when is_list(arg_or_opts) do
    case Keyword.keyword?(arg_or_opts) do
      true -> read_without_arg(db, name, spec, opts)
      false -> {:error, invalid_argument(name, arg_or_opts, :not_a_scalar)}
    end
  end

  # The argument is quoted into the statement, so a binary that is no UTF-8 is
  # refused before the statement is built, the way a `:db_name` is.
  defp read_pragma(db, name, _spec, arg, opts) when is_binary(arg) do
    case String.valid?(arg) do
      true -> read_with_arg(db, name, arg, opts)
      false -> {:error, invalid_argument(name, arg, :invalid_utf8)}
    end
  end

  defp read_pragma(db, name, _spec, arg, opts)
       when (is_atom(arg) or is_integer(arg)) and not is_nil(arg) do
    read_with_arg(db, name, arg, opts)
  end

  defp read_pragma(_db, name, _spec, arg, _opts) do
    {:error, invalid_argument(name, arg, :not_a_scalar)}
  end

  defp read_with_arg(db, name, arg, opts) do
    case name in @readable_with_one_arg do
      true -> query_with_arg(db, name, arg, opts)
      false -> {:error, invalid_argument(name, arg, :takes_no_argument)}
    end
  end

  defp read_without_arg(db, name, spec, opts) do
    case name in @readable_with_zero_args do
      true ->
        with {:ok, value} <- dispatch_get(db, name, spec, opts),
             do: {:ok, name |> Atom.to_string() |> reading(value)}

      false ->
        {:error, invalid_argument(name, nil, :missing)}
    end
  end

  defp invalid_argument(name, value, reason) do
    {:invalid_pragma_argument, %{pragma: name, value: value, reason: reason}}
  end

  defp known_spec(name) do
    case Map.fetch(@schema, name) do
      {:ok, spec} -> {:ok, spec}
      :error -> {:error, {:unknown_pragma, name}}
    end
  end

  # int_mapping wins over return_type: this clause must stay first.
  defp dispatch_get(db, key, %PragmaSpec{int_mapping: mapping}, opts) when is_map(mapping) do
    with {:ok, value} <- do_pragma_read(db, key, opts) do
      case Map.get(mapping, value) do
        nil -> {:error, {:unexpected_value, value}}
        mapped -> {:ok, mapped}
      end
    end
  end

  defp dispatch_get(db, key, %PragmaSpec{return_type: :bool}, opts) do
    with {:ok, value} <- do_pragma_read(db, key, opts) do
      {:ok, int2bool(value)}
    end
  end

  defp dispatch_get(db, key, %PragmaSpec{return_type: type}, opts)
       when type in [:int, :text] do
    do_pragma_read(db, key, opts)
  end

  defp dispatch_get(db, key, %PragmaSpec{return_type: :list}, opts) do
    with {:ok, rows} <- do_query(db, key, nil, opts) do
      {:ok, process_list_result(key, rows)}
    end
  end

  defp query_with_arg(db, key, arg, opts) do
    with {:ok, rows} <- do_query(db, key, arg, opts),
         :ok <- named_object(db, key, arg, opts, rows) do
      {:ok, process_list_result(key, rows)}
    end
  end

  defp named_object(db, key, arg, opts, [])
       when key in [:foreign_key_list, :index_list, :table_info] do
    with {:ok, rows} <- do_query(db, :table_xinfo, arg, opts) do
      named_object(db, :table_xinfo, arg, opts, rows)
    end
  end

  defp named_object(_db, key, arg, _opts, [])
       when key in [:table_xinfo, :index_info, :index_xinfo],
       do: {:error, {missing_tag(key), arg}}

  defp named_object(_db, _key, _arg, _opts, _rows), do: :ok

  defp missing_tag(:table_xinfo), do: :no_such_table
  defp missing_tag(_index_pragma), do: :no_such_index

  @doc """
  Returns the list of indexes for the given table.

  A table without indexes answers `{:ok, []}`, and a name no table or view
  carries `{:error, {:no_such_table, name}}`.
  """
  @spec index_list(Xqlite.conn(), name(), pragma_opts()) :: list_result()
  def index_list(db, name, opts \\ []), do: get(db, :index_list, name, opts)

  @doc """
  Returns column information for the given index.

  A name no index carries answers `{:error, {:no_such_index, name}}`.
  """
  @spec index_info(Xqlite.conn(), name(), pragma_opts()) :: list_result()
  def index_info(db, name, opts \\ []), do: get(db, :index_info, name, opts)

  @doc """
  Returns extended column information for the given index, including key vs
  auxiliary columns.

  A name no index carries answers `{:error, {:no_such_index, name}}`.
  """
  @spec index_xinfo(Xqlite.conn(), name(), pragma_opts()) :: list_result()
  def index_xinfo(db, name, opts \\ []), do: get(db, :index_xinfo, name, opts)

  @doc """
  Returns column information for the given table.

  A name no table or view carries answers `{:error, {:no_such_table, name}}`.
  """
  @spec table_info(Xqlite.conn(), name(), pragma_opts()) :: list_result()
  def table_info(db, name, opts \\ []), do: get(db, :table_info, name, opts)

  @doc """
  Returns extended column information for the given table, including hidden
  and generated columns.

  A name no table or view carries answers `{:error, {:no_such_table, name}}`.
  """
  @spec table_xinfo(Xqlite.conn(), name(), pragma_opts()) :: list_result()
  def table_xinfo(db, name, opts \\ []), do: get(db, :table_xinfo, name, opts)

  @doc ~S"""
  Changes a PRAGMA's value.

  A known name is matched with its case folded, the same way `get/3,4` match
  it. A name this module does not know is rejected with
  `{:error, {:unknown_pragma, name}}` before any statement is built, and a
  key that is neither an atom nor a string with
  `{:error, {:invalid_pragma_name, key}}`. SQLite parses an unknown PRAGMA
  and ignores it, so letting one through would report success while changing
  nothing.

  The value goes through `check_value/2`, so a value the PRAGMA cannot take
  is rejected with `{:error, {:invalid_pragma_value, %{pragma: name, value:
  value}}}` and a PRAGMA that can only be read is rejected with
  `{:error, {:read_only_pragma, name}}`. What SQLite is given is the form
  `check_value/2` answered, never the caller's spelling. `:infinity` as the
  `:busy_timeout` is not forever: it stores 2_147_483_647 ms, about 24.8 days,
  the most SQLite takes.

  `:foreign_keys` is one switch for the whole connection: it is written the
  same way whatever the `:db_name`, and inside a transaction answers
  `{:error, :transaction_in_progress}`.

  `:fullfsync`, `:checkpoint_fullfsync` and `:cache_spill` switched on or off inside a
  transaction read back as written but are not in force: SQLite hands them to its pager
  in autocommit alone. One of the three written outside a transaction puts all in force.

  A write answers `:ok`, or `{:error, {:pragma_not_applied, %{pragma: name,
  asked: value, in_force: in_force}}}` when SQLite's answer row names another
  value: `journal_mode: :wal` in memory answers `in_force: :memory`. `in_force`
  is what holds after the write, which may still have changed the setting:
  `max_page_count: 1` sets the limit to the page count, so the next insert that
  needs a page fails with "database or disk is full"; a `soft_heap_limit` above
  the hard one is set to the hard one; in memory, `locking_mode: :normal`
  answers `in_force: :exclusive`, which `get(db, :locking_mode, db_name:
  "main")` also reads, while a plain `get` answers `:normal`. A write SQLite
  answers with no row answers `:ok` even where SQLite kept the old setting
  (`page_size`, `auto_vacuum` and `encoding` on a database with content,
  `mmap_size` on one that is no file); `get/2` tells what holds.

  ## Options

    * `:db_name` (a string, an atom, or `nil`) - Target a specific attached
      database. `"main"` and `"temp"` are built-in; other values refer
      to ATTACH-ed databases. Without one, a write of `journal_mode`, `locking_mode`,
      `mmap_size` or `secure_delete` goes to main and every attached database, and the
      answer tells of main alone; any other write of one database's setting goes to
      main. It is the only key this function reads: options
      that are no keyword list, another key, and a `:db_name` that is neither
      a string nor an atom are rejected with
      `{:error, {:invalid_pragma_argument, %{pragma: name, value: value,
      reason: :invalid_options}}}`, as in `get/4`. A second `:db_name` is rejected the
      same way with `reason: :duplicate_option`, writing nothing. A `:db_name` whose bytes
      are not UTF-8 is rejected the same way with `reason: :invalid_utf8`, and
      one SQLite does not know with `{:error, {:no_such_database, db_name}}`,
      also as in `get/4`. `busy_timeout` and `wal_autocheckpoint`, which this
      library answers from its own state, reject a `:db_name` other than
      `nil`, as `get/4` does.
  """
  @spec put(Xqlite.conn(), pragma_key(), pragma_value(), pragma_opts()) ::
          :ok | Xqlite.error()
  def put(db, key, val, opts \\ [])

  def put(db, key, val, opts) do
    with {:ok, name} <- resolve_name(key) do
      do_put(db, name, val, opts)
    end
  end

  defp do_put(db, key_atom, val, opts) do
    with {:ok, checked} <- check_value(key_atom, val),
         {:ok, options} <- check_options(key_atom, [], opts),
         :ok <- known_db_name(db, options[:db_name]),
         {:ok, row} <-
           Xqlite.retry_busy(db, fn -> put_checked(db, key_atom, checked, options) end) do
      applied(key_atom, val, checked, row)
    end
  end

  defp put_checked(db, key_atom, val, opts) do
    case Keyword.get(opts, :db_name) do
      db_name when is_nil(db_name) or key_atom == :foreign_keys ->
        XqliteNIF.set_pragma(db, Atom.to_string(key_atom), val)

      db_name when key_atom in [:busy_timeout, :wal_autocheckpoint] ->
        {:error, invalid_argument(key_atom, {:db_name, db_name}, :invalid_options)}

      db_name ->
        sql = "PRAGMA #{quote_name(db_name)}.#{key_atom} = #{format_pragma_value(val)};"

        case XqliteNIF.query(db, sql, []) do
          {:ok, %{rows: [[row]]}} -> {:ok, row}
          {:ok, %{rows: []}} -> {:ok, nil}
          error -> error
        end
    end
  end

  # SQLite's row is the value in force; a read-back is not (cache_spill, in-memory locking_mode).
  defp applied(name, asked, checked, row) do
    name_str = Atom.to_string(name)
    held = reading(name_str, row)

    case row == nil or reading(name_str, checked) == held do
      true -> :ok
      false -> {:error, {:pragma_not_applied, %{pragma: name, asked: asked, in_force: held}}}
    end
  end

  defp do_pragma_read(db, key, opts) do
    case Keyword.get(opts, :db_name) do
      nil ->
        Xqlite.retry_busy(db, fn -> XqliteNIF.get_pragma(db, to_string(key)) end)

      db_name when key in [:busy_timeout, :wal_autocheckpoint] ->
        {:error, invalid_argument(key, {:db_name, db_name}, :invalid_options)}

      db_name ->
        sql = "PRAGMA #{quote_name(db_name)}.#{key};"

        case Xqlite.retry_busy(db, fn -> XqliteNIF.query(db, sql, []) end) do
          {:ok, %{rows: [[value]]}} -> {:ok, value}
          {:ok, %{rows: []}} -> {:ok, :no_value}
          {:error, _} = err -> err
        end
    end
  end

  defp do_query(db, key, arg, opts) do
    sql =
      opts
      |> pragma_prefix()
      |> pragma_sql(key, arg)

    db |> Xqlite.retry_busy(fn -> XqliteNIF.query(db, sql, []) end) |> query_to_pragma_result()
  end

  defp query_to_pragma_result({:ok, %{rows: rows}}), do: {:ok, rows}
  defp query_to_pragma_result({:error, _} = err), do: err

  defp pragma_sql(prefix, key, nil), do: "PRAGMA #{prefix}#{key};"

  defp pragma_sql(prefix, key, arg) when is_integer(arg), do: "PRAGMA #{prefix}#{key}(#{arg});"

  defp pragma_sql(prefix, key, arg),
    do: "PRAGMA #{prefix}#{key}(#{quote_name(to_string(arg))});"

  defp pragma_prefix(opts) do
    case Keyword.get(opts, :db_name) do
      nil -> ""
      db_name -> "#{quote_name(db_name)}."
    end
  end

  @doc false
  @spec quote_name(String.t() | atom()) :: String.t()
  def quote_name(name) do
    "\"#{String.replace(to_string(name), "\"", "\"\"")}\""
  end

  defp process_list_result(key, rows) do
    case key do
      :collation_list ->
        Enum.map(rows, fn
          [seq, name] -> %{seq: seq, name: name}
          other -> %{unknown: other}
        end)

      :integrity_check ->
        values_only(rows)

      :quick_check ->
        values_only(rows)

      _ when is_list(rows) ->
        rows
        |> single_column_rows?()
        |> maybe_flatten(rows)
    end
  end

  defp single_column_rows?([[_single] | _]), do: true
  defp single_column_rows?(_), do: false

  defp maybe_flatten(true, rows), do: values_only(rows)
  defp maybe_flatten(false, rows), do: rows

  defp values_only(r) do
    r
    |> Enum.map(fn
      [{_k, v}] -> v
      [v] -> v
      other -> other
    end)
  end

  # A PRAGMA takes no bound parameter, so a string value is quoted into the
  # statement text; the quote inside it has to be doubled or the value ends
  # the literal early.
  # Only what `check_value/2` answers reaches this: an integer or a word.
  defp format_pragma_value(val) when is_binary(val), do: "'#{String.replace(val, "'", "''")}'"
  defp format_pragma_value(val) when is_integer(val), do: Integer.to_string(val)

  @spec int2bool(0 | 1) :: boolean()
  defp int2bool(0), do: false
  defp int2bool(1), do: true
end
