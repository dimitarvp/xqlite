defmodule Xqlite do
  @moduledoc ~S"""
  This is the central module of this library. All SQLite operations can be performed from here.
  Note that they delegate to other modules which you can also use directly.

  Two kinds of bad input, two answers. An argument of the wrong type is a
  mistake in the calling code and raises at the call — from a guard
  (`FunctionClauseError`) or from the native function's argument decoding
  (`ArgumentError`), whichever the term reaches first. A value of the right
  type that this library or SQLite rejects is an answer instead —
  `{:error, reason}`, with the reason saying what was wrong. Three
  exceptions: a parameter list that is no list answers
  `{:error, {:expected_list, _}}`, on `bind/3` as on the functions that run
  SQL; `txn_state/2` and `wal_checkpoint/3` answer a `db_name` of the wrong
  type, `nil` included, with `{:error, {:invalid_db_name, db_name}}`; and
  `cancel_operation/1` answers a term that is no cancel token with
  `{:error, {:invalid_cancel_tokens, _}}`. How a `db_name` of the right
  type is judged is in `XqliteNIF`'s moduledoc.

  An option argument is judged whole before anything runs, and anything wrong in it is an
  answer whatever its type, a term that is no list included: `{:error, {:invalid_option, _}}`,
  unless the option has a reason of its own (see `t:error_reason/0`).
  """

  import Xqlite.Telemetry, only: [emit: 3, span_with_stop_metadata: 3]

  @type conn :: reference()
  @type stmt :: reference()

  @open_opts_schema NimbleOptions.new!(
                      journal_mode: [
                        type: {:in, [:wal, :delete, :truncate, :memory, :off]},
                        default: :wal,
                        doc:
                          "SQLite journal mode. `:wal` enables concurrent readers with a single writer."
                      ],
                      busy_timeout: [
                        type: :timeout,
                        default: 5_000,
                        doc:
                          "Milliseconds to wait when the database is locked. `:infinity` is not forever: it stores 2_147_483_647 ms, about 24.8 days, the most SQLite takes, here as in `Xqlite.Pragma.put/3` and `put_busy_timeout/2`. Every connection already starts at 5000 ms before this is applied, so a connection nobody configures still waits that long."
                      ],
                      foreign_keys: [
                        type: :boolean,
                        default: true,
                        doc:
                          "Enable foreign key constraint enforcement. SQLite's own default is OFF; the bundled build starts every connection with it ON."
                      ],
                      trusted_schema: [
                        type: :boolean,
                        default: false,
                        doc:
                          "Let a stored schema call functions not marked as safe there. SQLite's own default is ON; the bundled build starts every connection with it OFF. Turn it on only for a schema you trust; see \"A stored schema's functions\" above."
                      ],
                      synchronous: [
                        type: {:in, [:off, :normal, :full, :extra]},
                        default: :normal,
                        doc:
                          "Synchronous mode. `:normal` is safe with WAL and significantly faster than `:full`."
                      ],
                      cache_size: [
                        type: {:tuple, [{:in, [:pages, :kib]}, :integer]},
                        default: {:kib, 64_000},
                        doc:
                          "Page cache size, as `{:pages, n}` or `{:kib, n}` (`{:kib, 64_000}` is 64MB). SQLite default is 2MB."
                      ],
                      temp_store: [
                        type: {:in, [:default, :file, :memory]},
                        default: :memory,
                        doc: "Where to store temporary tables and indices."
                      ],
                      wal_autocheckpoint: [
                        type: {:or, [{:in, [:off]}, :pos_integer]},
                        default: 1000,
                        doc:
                          "WAL auto-checkpoint threshold in pages. `:off` disables auto-checkpoint."
                      ],
                      mmap_size: [
                        type: :non_neg_integer,
                        default: 0,
                        doc: "Memory-mapped I/O size in bytes. 0 disables mmap."
                      ],
                      auto_vacuum: [
                        type: {:in, [:none, :full, :incremental]},
                        default: :none,
                        doc: "Auto-vacuum mode. Must be set before creating any tables."
                      ],
                      limits: [
                        type: {:list, {:tuple, [:atom, :integer]}},
                        type_doc: "`t:keyword/0`",
                        doc:
                          "The limits to set, each a category and a value as `put_limit/3` takes them: `limits: [expr_depth: 300]`. They are set before the PRAGMAs above and before SQLite reads the file's schema. An entry `put_limit/3` refuses answers its error, a category given twice `:duplicate_key`, and no file is opened."
                      ]
                    )

  @pragma_order [
    :busy_timeout,
    :trusted_schema,
    :auto_vacuum,
    :journal_mode,
    :foreign_keys,
    :synchronous,
    :cache_size,
    :temp_store,
    :wal_autocheckpoint,
    :mmap_size
  ]

  @typedoc """
  A value a result row can hold.

  A REAL that is not finite reads back as `:positive_infinity` or
  `:negative_infinity`, and a REAL that is NaN reads back as `nil` — SQLite
  stores a computed NaN as NULL. Neither atom can be bound as a parameter:
  the binder answers `{:error, {:unsupported_atom, %{position: n, atom: atom}}}`
  for both. What a parameter can be is `t:param_value/0`.
  """
  @type sqlite_value ::
          integer() | float() | binary() | :positive_infinity | :negative_infinity | nil

  @typedoc """
  A value a parameter can be.

  `true` and `false` are stored as `1` and `0` and `nil` as NULL. A binary is
  stored as `TEXT` when its bytes are valid UTF-8 and as a `BLOB` otherwise,
  while `%Xqlite.Blob{}` forces `BLOB` storage whatever the bytes are —
  nothing reads back wrapped. A value a type extension encodes arrives here
  as one of these forms.

  An integer is a 64-bit signed one, SQLite having no room for more:
  `-9223372036854775808` up to `9223372036854775807`. Elixir's integers have
  no size, so one outside that range is rejected with
  `{:error, {:integer_out_of_range, %{position: n}}}` rather than wrapped or
  rounded.
  """
  @type param_value :: integer() | float() | binary() | boolean() | nil | Xqlite.Blob.t()

  @type query_result :: %{
          columns: [String.t()],
          rows: [[sqlite_value()]],
          num_rows: non_neg_integer()
        }

  @type constraint_kind ::
          :constraint_check
          | :constraint_commit_hook
          | :constraint_datatype
          | :constraint_foreign_key
          | :constraint_function
          | :constraint_not_null
          | :constraint_pinned
          | :constraint_primary_key
          | :constraint_rowid
          | :constraint_trigger
          | :constraint_unique
          | :constraint_vtab
          | :constraint_violation

  @type sql_input_error :: %{
          code: integer(),
          message: String.t(),
          sql: String.t(),
          offset: integer()
        }

  @type storage_class :: :integer | :real | :text | :blob | nil

  @type constraint_details :: %{
          kind: constraint_kind(),
          message: String.t(),
          table: String.t() | nil,
          columns: [String.t()],
          index_name: String.t() | nil,
          constraint_name: String.t() | nil,
          source_type: storage_class(),
          target_type: storage_class()
        }

  @typedoc """
  Every reason an xqlite call can fail with.

  A reason is an atom or a pair `{tag, payload}`, and a payload with several
  facts is a map whose keys name them. `:code` is SQLite's result code, in its
  extended form where SQLite has one; `:sqlite_failure`, an error this library
  does not classify, has the primary code there and the extended one in
  `:extended_code`. `:message` is for people to read: SQLite's own text, at times
  with this library's words around it, or this library's where SQLite gave none
  (`nil` in a `:sqlite_failure` of `connection_stats/1`); in `:cannot_allocate_stack` it
  is the operating system's.

  Four of them name a database object: `:no_such_table`, `:no_such_index`,
  `:table_exists` and `:index_exists` carry the name SQLite itself printed,
  not the sentence around it. SQLite writes that name in two ways and the
  payload keeps whichever one it chose: the "no such" pair print the
  resolved name with its quotes stripped and keep a database qualifier when
  the statement named one (`"main.people"`), while the "already exists" pair
  never carry a qualifier — `:table_exists` echoes the identifier exactly as
  the statement wrote it, quotes included, and `:index_exists` prints the
  resolved name. The quoting is SQLite's own, not this library's.

  Each connection keeps a copy of the schema. Before SQLite answers an error
  an old copy could cause, such as a table or column the copy lacks, it checks
  the real schema; when that check meets another connection's lock, the answer
  is `:database_busy` with `retry: :call`, never `:no_such_table`,
  `:schema_changed` or another error of the old copy, and the waiting functions
  run the statement again against the real schema.

  Three of them carry what could not be used as it was given.
  `:invalid_blob_bytes` names the term found in a wrapper's `bytes`, one of
  the atoms `Xqlite.Blob` lists. `:unknown_pragma` carries the caller's own
  atom or string for a PRAGMA the typed schema does not know.
  `:invalid_pragma_name` carries one of three things: the caller's key when
  it is neither an atom nor a string, `nil`, which is no name on the raw
  functions even though it is an atom, or the name itself when it holds a byte
  outside `A-Z`, `a-z`, `0-9` and `_`, which the native side rejects because
  it writes the name into the statement.

  Three more name the option, argument or path that was wrong and why.
  `:invalid_option` is a key the function does not take (`:unknown_key`, the
  keys it takes in `:allowed`), a key given twice (`:duplicate_key`, with the
  second value), a value it cannot take (`:invalid_value`), or an element or
  tail that is no `{key, value}` pair (`:not_a_pair`, no key).
  `:invalid_path` is `""` or `":memory:"` given to a function that opens a file.
  `:invalid_pragma_argument` carries
  the PRAGMA, the argument and one of `:not_a_scalar` (a term no PRAGMA
  argument can be, a list included), `:missing` (a PRAGMA that reads only
  with an argument, called without one), `:takes_no_argument` (a PRAGMA
  with no one-argument read form, called with one), `:invalid_options` (options that are
  no keyword list, or a pair they cannot read), `:duplicate_option` (a second `:db_name`,
  value `{:db_name, second}`) and `:invalid_utf8` (a
  binary whose bytes are not UTF-8, in the argument or in a `:db_name`).

  `:cannot_execute_pragma` carries in `:pragma` the name of the PRAGMA — the name alone,
  never the statement built around it — in `:message` why it could not run, and in `:code`
  SQLite's code, 11 for a schema it cannot read, when SQLite refused it. A PRAGMA
  that meets a lock answers `:database_busy` or `:database_locked` instead, as
  any statement does, so `open/2` applying its options, `Xqlite.Pragma.get/2`
  and `Xqlite.Pragma.put/3` wait for a busy database as the busy timeout or
  busy policy says.
  `:pragma_not_applied` is a PRAGMA write SQLite answered with another value,
  `in_force` in the form `Xqlite.Pragma.get/2` reads; `:unexpected_value` a
  number no mode of a mode PRAGMA names, and `:strict_violations` what
  `check_strict_violations/2` reports.

  `:cannot_allocate_stack` is the operating system refusing the large stack that a VM
  thread runs SQLite on (see "Limits" in `open/2`): `:byte_size` is the size asked for and
  `:os_code` the system's own error number. Every call that reaches a connection can answer
  it, even on a closed one, except the calls that only release something, such as `close/1`
  and `finalize/1`. The refused call never reached SQLite. The Known limitations guide says
  which systems refuse the stack and what helps.

  Two of them are about a binary handed in where text was meant, one byte
  apart. `:invalid_utf8_in_string` is a binary whose bytes are not UTF-8 —
  SQL text, a file path, a database or an object name — rejected on the way in,
  before SQLite is asked anything. `:null_byte_in_string` is text that is
  UTF-8 but holds a NUL byte: SQLite's tokenizer would stop at the NUL and
  read a shorter statement than we built.

  `:unsupported_data_type` names the kind of term handed to the binder when no
  SQLite value can hold it: `:bitstring`, `:function`, `:list`, `:map`, `:pid`,
  `:port`, `:reference` or `:tuple`. `:bitstring` is a value whose bit size is
  not a whole number of bytes — a binary is stored as TEXT or BLOB, so the atom
  is never `:binary` — and an atom other than `nil`, `true` and `false` has its
  own shape, `:unsupported_atom`, with the atom in `:atom` and its one-based place
  in the parameter list, where a keyword pair is one parameter, in `:position`.

  Four shapes are about the parameter list itself, all answered before a value
  is bound. `:invalid_parameter_count` is a positional list whose length is
  not the statement's own parameter count. The other three are a keyword
  list's: `:invalid_parameter_name` carries a name the statement does not
  have, `:duplicate_parameter_name` the second of two keys naming one
  parameter, and `:missing_parameter` the lowest-numbered parameter no key
  named. The first two carry the name the key resolved to, never the key
  itself: a key already starting `:`, `@` or `$` is used as written and every
  other key gets the `:` prefix, so `[c: 1]` answers `":c"` and
  `[{:"@b", 1}]` answers `"@b"`. `:missing_parameter` is about a parameter no
  key named, so it carries SQLite's own spelling of it, read from the
  statement; `:name` is `nil` only for a bare `?`, which no key can name.

  `:parameters_unbound` is a statement stepped before anything set its
  parameters, `:expected` being how many it takes. A bind the library rejected
  bound nothing, so it leaves the statement in whatever state it was already
  in — an earlier successful bind stays in force. A bind SQLite itself rejected
  after it had taken values is the other way round: the values before the
  failing one stayed bound, so the statement answers this error until a bind
  succeeds or `clear_bindings/1` runs, which is also how a caller asks for a
  run with NULL in every parameter.

  `:integer_out_of_range` is an integer with no room in SQLite's signed 64
  bits, with the value's one-based place in the parameter list in `:position`
  — and no `:position` at all where one value was judged on its own, as
  `XqliteNIF.set_pragma/3` does. `:value_too_large` is a TEXT or BLOB
  parameter longer than the connection's own length limit, which
  `Xqlite.put_limit/3` sets; every function judges every value against it
  before it binds anything, so the rejection binds nothing. `:too_big` is the
  other side of the same limit: SQLite met it while it ran — a row it was
  building, a concatenation, a column read. SQLite defines no extended code
  for this result today, so its `:code` is the plain one, 18.

  `:invalid_hook_handle` is an integer given to an `unregister_*` function that no
  hook handle can be: negative, or above 18_446_744_073_709_551_615.

  `:invalid_limit_category` is an atom naming none of the sixteen limits
  `Xqlite.get_limit/2` takes, and `:invalid_limit_value` a limit value outside
  `0..2_147_483_647`.

  `:too_many_named_parameters` is a keyword list on a statement of more than
  `:limit` (2 048) parameters, rejected before any value is read.

  `:invalid_batch_size` carries the caller's own term in `:provided`, whatever
  kind of term it was: the stream fetch functions take it and judge it, where the
  statement functions take an integer and raise for anything else. A stream's
  batch size must also fit in 64 signed bits, which is all the fetch function
  reads.

  `:invalid_type_extensions` is the `:type_extensions` option when it is not
  a proper list of extension modules, rejected before anything else happens
  on every function that takes the option, and the extension list of
  `Xqlite.TypeExtension.encode_params/2` and `Xqlite.TypeExtension.decode_rows/2`, which judge
  it the same way.

  Three come from the built-in extensions, for a value they cannot store; a function that
  takes `:type_extensions` answers them in the `:reason` of a `:type_extension_refused`.
  `:non_finite` is a `Decimal` that is NaN or infinite. `:too_many_digits` is one whose plain
  text needs more digits than the `:maximum` its extension writes. `:json_encode_failed` is a
  map or list Jason cannot encode, with Jason's exception in `:reason`.

  `:telemetry_disabled` is `Xqlite.Telemetry.bridge/2` or `Xqlite.Telemetry.bridge_log/1`
  called in a build compiled without telemetry, the default.

  `:cannot_allocate_stack` is the system refusing a call the large stack SQLite runs on; no
  close, finalize, session delete or statement reset answers it, nor do `clear_bindings/1`,
  `column_names/1`, `changes/1`, `total_changes/1`, `last_insert_rowid/1`, `autocommit/1`,
  `txn_state/2` and `XqliteNIF.transaction_status/1`.

  `:duplicate_column_name` is a statement `Xqlite.stream/4` cannot stream: a
  stream row is a map keyed by column name, and a map cannot hold two entries
  under one key, so two columns of one name would lose the first value. It
  carries the first name that repeats, in SQLite's own order, and is answered
  at open, before a row is read. Give each column an alias, or use `query/4`,
  whose rows are lists.

  `:column_name_not_utf8` is a result column whose name SQLite hands back as
  bytes that are not UTF-8: `:column` is its zero-based place and `:name`
  those bytes. Every function that reads result column names answers it for
  the first such column before anything is bound or stepped, with or without
  an authorizer on the connection; the schema readers answer it for a stored name, `:column`
  being its `PRAGMA table_xinfo` place. A statement the authorizer denies, such as
  a `SELECT` of that column under a deny of `:read` or `:select`, answers
  `{:authorization_denied, %{code: 23, message: message}}` first.
  `:columns_changed` is a statement whose result columns changed between the
  read of its names and its first step, because a schema change — by another
  connection, or for a stream by its own between the open and the first
  fetch — made SQLite prepare it again. `query/4` and `stream/4` answer it
  with both lists, or `:column_name_not_utf8` when a new name is not UTF-8,
  rather than put a value under another column's name; a write in the
  statement has run by then and, in autocommit mode, is committed: the error does not undo it.
  """
  @type error_reason ::
          :blob_closed
          | :connection_closed
          | :extension_loading_disabled
          | :invalid_utf8_in_string
          | :multiple_statements
          | :no_pages
          | :no_statement
          | :no_transaction
          | :not_in_wal_mode
          | :null_byte_in_string
          | :operation_cancelled
          | :statement_finalized
          | :statement_mid_run
          | :stream_consumed
          | :telemetry_disabled
          | :transaction_in_progress
          | {:authorization_denied, %{code: integer(), message: String.t()}}
          | {:blob_write_out_of_bounds,
             %{
               offset: non_neg_integer(),
               byte_size: non_neg_integer(),
               blob_size: non_neg_integer()
             }}
          | {:cannot_allocate_stack,
             %{byte_size: pos_integer(), os_code: integer(), message: String.t()}}
          | {:cannot_convert_atom_to_string, String.t()}
          | {:cannot_execute, String.t()}
          | {:cannot_execute_pragma,
             %{:pragma => String.t(), :message => String.t(), optional(:code) => integer()}}
          | {:cannot_open_database, %{path: String.t(), code: integer(), message: String.t()}}
          | {:cannot_restore, :read_only_connection}
          | {:column_name_not_utf8, %{column: non_neg_integer(), name: binary()}}
          | {:columns_changed, %{expected: [String.t()], live: [String.t()]}}
          | {:constraint_violation, constraint_details()}
          | {:database_busy,
             %{
               :code => integer(),
               :message => String.t(),
               :retry => :call | :transaction | :none,
               :retries => non_neg_integer(),
               :elapsed_ms => non_neg_integer(),
               optional(:sql) => String.t()
             }}
          | {:database_locked, %{code: integer(), message: String.t()}}
          | {:duplicate_column_name, String.t()}
          | {:duplicate_parameter_name, String.t()}
          | {:expected_keyword_list, list_refusal()}
          | {:expected_keyword_tuple, list_refusal()}
          | {:expected_list, list_refusal()}
          | {:from_sql_conversion_failure,
             %{column: non_neg_integer(), sqlite_type: atom(), message: String.t()}}
          | {:index_exists, String.t()}
          | {:integer_out_of_range, %{optional(:position) => pos_integer()}}
          | {:integral_value_out_of_range, %{column: non_neg_integer(), value: integer()}}
          | {:internal_encoding_error, String.t()}
          | {:invalid_authorizer_action, atom()}
          | {:invalid_batch_size, %{provided: term(), minimum: 1}}
          | {:invalid_blob_bytes, %{position: pos_integer(), type: atom()}}
          | {:invalid_busy_delay_argument, %{argument: atom(), value: term()}}
          | {:invalid_cancel_tokens, list_refusal()}
          | {:invalid_checkpoint_mode, term()}
          | {:invalid_column_index, non_neg_integer()}
          | {:invalid_column_name, String.t()}
          | {:invalid_column_type,
             %{column: non_neg_integer(), name: String.t(), sqlite_type: atom()}}
          | {:invalid_conflict_strategy, atom()}
          | {:invalid_hook_handle, integer()}
          | {:invalid_image,
             %{
               reason: :not_a_database | :malformed | :read_only_image | :encoding_mismatch,
               code: integer()
             }}
          | {:invalid_limit_category, atom()}
          | {:invalid_limit_value, %{category: atom(), value: integer()}}
          | {:invalid_on_error, term()}
          | {:invalid_option,
             %{key: term(), value: term(), reason: :unknown_key, allowed: [atom()]}
             | %{key: atom(), value: term(), reason: :duplicate_key | :invalid_value}
             | %{key: nil, value: term(), reason: :not_a_pair}}
          | {:invalid_pages_per_step, term()}
          | {:invalid_parameter_count,
             %{provided: non_neg_integer(), expected: non_neg_integer()}}
          | {:invalid_parameter_name, String.t()}
          | {:invalid_path, %{path: String.t()}}
          | {:invalid_pragma_argument,
             %{
               pragma: atom(),
               value: term(),
               reason:
                 :duplicate_option
                 | :invalid_options
                 | :invalid_utf8
                 | :missing
                 | :not_a_scalar
                 | :takes_no_argument
             }}
          | {:invalid_pragma_name, term()}
          | {:invalid_pragma_value, %{pragma: atom(), value: term()}}
          | {:invalid_db_name, term()}
          | {:invalid_transaction_mode, term()}
          | {:invalid_type_extensions, list_refusal()}
          | {:json_encode_failed, %{reason: Exception.t()}}
          | {:lock_error, String.t()}
          | {:missing_parameter, %{index: pos_integer(), name: String.t() | nil}}
          | {:no_such_index, String.t() | atom() | integer()}
          | {:no_such_object, String.t()}
          | {:no_such_database, String.t() | atom()}
          | {:no_such_table, String.t() | atom() | integer()}
          | {:non_finite, :nan | :negative_nan | :infinity | :negative_infinity}
          | {:not_a_plain_table, %{table: String.t(), type: Xqlite.Schema.Types.object_type()}}
          | {:page_size_mismatch,
             %{source_page_size: pos_integer(), destination_page_size: pos_integer()}}
          | {:parameters_unbound, %{expected: non_neg_integer()}}
          | {:pragma_not_applied, %{pragma: atom(), asked: term(), in_force: term()}}
          | {:read_only_database, %{code: integer(), message: String.t()}}
          | {:read_only_pragma, atom()}
          | {:rowid_shadowed, String.t()}
          | {:schema_changed, %{code: integer(), message: String.t()}}
          | {:schema_parsing_error, %{context: String.t(), unexpected_value: String.t()}}
          | {:sql_input_error, sql_input_error()}
          | {:sqlite_failure,
             %{code: integer(), extended_code: integer(), message: String.t() | nil}}
          | {:strict_not_applied, %{table: String.t()}}
          | {:strict_violations, [map()]}
          | {:table_changed, %{table: String.t()}}
          | {:table_exists, String.t()}
          | {:to_sql_conversion_failure, String.t()}
          | {:too_big, %{code: integer(), message: String.t()}}
          | {:too_many_digits, %{digits: pos_integer(), maximum: pos_integer()}}
          | {:too_many_named_parameters, %{count: pos_integer(), limit: pos_integer()}}
          | {:type_extension_refused,
             %{
               required(:extension) => module(),
               required(:reason) => {:bad_return, term()} | term(),
               optional(:position) => pos_integer(),
               optional(:column) => non_neg_integer()
             }}
          | {:unexpected_value, integer()}
          | {:unknown_pragma, atom() | String.t()}
          | {:unsupported_atom, %{position: pos_integer(), atom: atom()}}
          | {:unsupported_data_type, atom()}
          | {:utf8_error, %{column: non_neg_integer(), message: String.t()}}
          | {:value_too_large, %{byte_size: non_neg_integer(), limit: non_neg_integer()}}
          | {:without_rowid_unsupported, String.t()}

  @typedoc """
  Why a term handed to a function that takes a list is no list it can read.

  `:not_a_list` is a term that is no list at all, `:improper_tail` a list whose
  tail stops being one part-way through (`[1 | 2]`), and `:bad_element` an
  element that does not belong in that list, at its one-based `:position`.
  `:value_type` names the kind of term that stopped the walk.

  Five reasons carry this map: `:expected_list`, `:expected_keyword_list`,
  `:expected_keyword_tuple`, `:invalid_cancel_tokens` and
  `:invalid_type_extensions`.

  Under `:invalid_type_extensions`, `:bad_element` with `value_type: :atom`
  means the atom at that position names no extension module: no module of
  that name can be loaded, or the module does not declare
  `@behaviour Xqlite.TypeExtension`, or it does not export both `encode/1`
  and `decode/1`.

  A cancellable call takes two lists, so the tag says which one it rejected:
  `:invalid_cancel_tokens` is always about the tokens, `:expected_list` always
  about the parameters. For a token argument that is no list at all the reason
  differs by function, on purpose: a raw `XqliteNIF` function takes a list and
  nothing else, so it answers `:not_a_list`, while the `Xqlite` function takes
  `nil` for none, one token or a list of them, and reads any other bare term as one token, so it
  answers `:bad_element` at position 1.
  """
  @type list_refusal :: %{
          :reason => :not_a_list | :improper_tail | :bad_element,
          :value_type => atom(),
          optional(:position) => pos_integer()
        }

  @type error :: {:error, error_reason()}

  @typedoc """
  Controls how `stream/4` reacts to a mid-fetch error; see its `:on_error`
  option for the per-mode element shapes.
  """
  @type stream_on_error :: :raise | :halt | :emit_error

  @typedoc """
  A message that a hook sends to a process registered for it.

  It is `{kind, map}`. The map holds the facts of its kind, which the doc of the
  `register_*` function explains, and always `:tag`: the atom the registration gave, or `nil`.
  """
  @type hook_message ::
          {:xqlite_update,
           %{
             action: :insert | :update | :delete | :unknown,
             db_name: binary(),
             table: binary(),
             rowid: integer(),
             tag: atom()
           }}
          | {:xqlite_wal, %{db_name: binary(), wal_pages: non_neg_integer(), tag: atom()}}
          | {:xqlite_commit, %{tag: atom()}}
          | {:xqlite_rollback, %{tag: atom()}}
          | {:xqlite_log, %{code: integer(), message: binary(), tag: atom()}}
          | {:xqlite_busy,
             %{retries: non_neg_integer(), elapsed_ms: non_neg_integer(), tag: atom()}}
          | {:xqlite_progress,
             %{ticks: non_neg_integer(), elapsed_ms: non_neg_integer(), tag: atom()}}

  @typedoc """
  A message that `backup_with_progress/4` sends after a step of its copy.

  It is `{kind, map}`, as every `t:hook_message/0` is. `:db_name` is the database the call copies,
  by the name the call gave (`"main"` by default), and `:tag` the atom the call gave, or `nil`.
  """
  @type backup_progress_message ::
          {:xqlite_backup_progress,
           %{
             db_name: String.t(),
             remaining: non_neg_integer() | nil,
             total: non_neg_integer() | nil,
             status: :copied | :busy,
             tag: atom()
           }}

  @doc """
  Opens a database connection with opinionated defaults and validated options.

  All PRAGMAs are applied on the same connection immediately after opening,
  with no window for another process to observe an unconfigured state.

  Every option value is judged before the file is opened: a value outside
  what SQLite stores answers
  `{:error, {:invalid_option, %{key: key, value: value, reason: :invalid_value}}}`
  with the value as given, and no file is opened or created.

  `path` names a file: `""` and `":memory:"` answer `{:error, {:invalid_path,
  %{path: path}}}` (`open_temporary/0` and `open_in_memory/1` open those), and
  a `file:` URI is handed to SQLite as written.

  The default `journal_mode: :wal` switches a file in a rollback-journal mode to WAL,
  which SQLite does only while no other connection reads or writes the file. The open
  waits for that as `:busy_timeout` says, 5 seconds by default, then answers
  `{:error, {:database_busy, %{retry: :call}}}`, the file still in its old mode. Opened in
  the mode it has, as with `journal_mode: :delete`, the file needs no such wait.

  ## Limits

  SQLite compiles SQL with recursive code, and SQL deep enough to overflow the stack, the
  memory a thread uses for function calls, ends the VM. So xqlite runs SQLite on a stack of
  256 MB of its own, one per VM thread, and every open function lowers four of
  SQLite's limits: `:expr_depth` to 200 (SQLite's own value is 1000), `:compound_select`
  to 120 (500), `:trigger_depth` to 100 (1000) and `:like_pattern_length` to 2000 bytes
  (50_000). SQL past one answers `{:error, {:sqlite_failure, %{code: 1}}}`.

  A file whose stored schema is past one, such as a `CHECK` of 300 conditions, answers
  `{:error, {:cannot_execute_pragma, %{code: 11}}}` until the option `:limits` raises it.
  The Known limitations guide says what each limit rejects and what raising one risks.

  ## A stored schema's functions

  Every connection opens with SQLite's `trusted_schema` setting off. SQLite then refuses, in
  views, triggers, `CHECK`s, defaults, generated columns and indexes, each function not marked
  as safe there. The full-text `MATCH` is one, and an extension's functions are unless it marks
  them. A statement that reaches one answers `{:error, {:sqlite_failure, %{code: 1}}}`. A file
  whose `CHECK` calls such a built-in function answers `{:error, {:cannot_execute_pragma,
  %{code: 11}}}`. The option `:trusted_schema` turns the setting on.

  ## Options

  #{NimbleOptions.docs(@open_opts_schema)}

  ## Examples

      {:ok, conn} = Xqlite.open("my.db")
      {:ok, conn} = Xqlite.open("my.db", journal_mode: :delete, busy_timeout: 10_000)

  """
  @spec open(String.t(), keyword()) :: {:ok, conn()} | error()
  def open(path, opts \\ []) do
    start_md = %{path: path, mode: :file}

    span_with_stop_metadata [:xqlite, :open], start_md do
      result =
        with :ok <- judge_path(path),
             {:ok, validated} <- validate_open_opts(opts),
             {:ok, conn} <- XqliteNIF.open(path),
             :ok <- put_limits(conn, Keyword.get(validated, :limits, [])),
             :ok <- apply_pragmas(conn, validated) do
          {:ok, conn}
        end

      {result, open_stop_metadata(start_md, result)}
    end
  end

  @doc """
  Opens an in-memory database with opinionated defaults and validated options.

  Accepts the same options as `open/2`. SQLite keeps an in-memory database in `memory`
  journal mode, or `off` when asked: any other `:journal_mode`, the default `:wal`
  included, changes nothing and the call still answers `{:ok, conn}`.
  """
  @spec open_in_memory(keyword()) :: {:ok, conn()} | error()
  def open_in_memory(opts \\ []) do
    start_md = %{path: ":memory:", mode: :memory}

    span_with_stop_metadata [:xqlite, :open], start_md do
      result =
        with {:ok, validated} <- validate_open_opts(opts),
             {:ok, conn} <- XqliteNIF.open_in_memory(":memory:"),
             :ok <- put_limits(conn, Keyword.get(validated, :limits, [])),
             :ok <- apply_pragmas(conn, validated) do
          {:ok, conn}
        end

      {result, open_stop_metadata(start_md, result)}
    end
  end

  @doc """
  Opens a read-only connection to an in-memory SQLite database.

  Useful for connecting to a named shared-cache in-memory database opened
  read-write by another connection — pass its URI as `uri`, or omit it to
  open a private (empty) read-only `:memory:` database. Such a shared cache,
  and a URI with `mode=memory`, keep the connection read-only only through
  `PRAGMA query_only = 1`, with the limits `open_readonly/1` states. While the
  cache's writer holds an uncommitted schema change, `query_only` cannot be set:
  the open returns `{:error, {:cannot_open_database, %{path: uri, code: 262, message: _}}}`
  until the writer commits.

  No other PRAGMAs are applied; read-only databases can't persist most settings.
  """
  @spec open_in_memory_readonly(String.t()) :: {:ok, conn()} | error()
  def open_in_memory_readonly(uri \\ ":memory:") when is_binary(uri) do
    start_md = %{path: uri, mode: :memory_readonly}

    span_with_stop_metadata [:xqlite, :open], start_md do
      result = XqliteNIF.open_in_memory_readonly(uri)
      {result, open_stop_metadata(start_md, result)}
    end
  end

  defp open_stop_metadata(start_md, {:ok, _conn}),
    do: Map.merge(start_md, %{result_class: :ok, error_reason: nil})

  defp open_stop_metadata(start_md, {:error, reason}),
    do: Map.merge(start_md, %{result_class: :error, error_reason: reason})

  @doc """
  Opens a read-only connection to an existing database file.

  Fails with a structured error if the file does not exist — read-only
  opens never create. Writes to the connection's own database fail with
  `{:error, {:read_only_database, %{code: code, message: message}}}`. A database it
  attaches is not covered: an `ATTACH` of a shared cache another connection
  holds read-write can be written, and so can a file `open_in_memory_readonly/1`
  attaches with `mode=rw` or `mode=rwc`, which also creates it — see the
  Known limitations guide. `path` is judged as in `open/2`.

  SQLite drops the read-only flag for a `cache=shared` URI whose cache another
  connection opened read-write, and for a URI with `mode=memory`. There the
  connection is kept read-only by `PRAGMA query_only = 1`, set at open: SQL on
  the connection can turn it off, and a `journal_mode` change
  passes it, so keep untrusted SQL out with `set_authorizer/2`. While the shared
  cache's writer holds an uncommitted schema change, `query_only` cannot be set:
  the open returns `{:error, {:cannot_open_database, %{path: path, code: 262, message: _}}}`
  until the writer commits. Otherwise no PRAGMAs are applied, and TEMP tables can still be created.

  Emits `[:xqlite, :open, :start | :stop]` telemetry with mode
  `:readonly`.
  """
  @spec open_readonly(String.t()) :: {:ok, conn()} | error()
  def open_readonly(path) when is_binary(path) do
    start_md = %{path: path, mode: :readonly}

    span_with_stop_metadata [:xqlite, :open], start_md do
      result = with :ok <- judge_path(path), do: XqliteNIF.open_readonly(path)
      {result, open_stop_metadata(start_md, result)}
    end
  end

  @doc """
  Opens a connection to a private temporary on-disk database.

  SQLite backs it with an anonymous file it removes on close; the
  database has no path — `db_path/1` returns `{:ok, nil}`.

  Emits `[:xqlite, :open, :start | :stop]` telemetry with mode
  `:temp` and `path: nil`.
  """
  @spec open_temporary() :: {:ok, conn()} | error()
  def open_temporary do
    start_md = %{path: nil, mode: :temp}

    span_with_stop_metadata [:xqlite, :open], start_md do
      result = XqliteNIF.open_temporary()
      {result, open_stop_metadata(start_md, result)}
    end
  end

  @doc """
  Closes the connection, releasing the underlying SQLite handle.

  Idempotent: closing an already-closed connection returns `:ok`. Any
  operation on a closed connection returns
  `{:error, :connection_closed}`.

  Closing finalizes any prepared statement, stream or incremental blob
  still open on the connection and then frees the SQLite handle. Those
  handles stay usable as terms: an operation on one returns
  `{:error, :connection_closed}`, and finalizing or closing one returns
  `:ok`. A session is not covered — delete sessions before closing (see
  `XqliteNIF.session_delete/1`).

  A statement that holds a row, a stream not read to its end and a read-write
  blob end their run there: in autocommit mode a write commits there, and when
  that commit fails SQLite rolls it back while close still answers `:ok`.
  Finalize or close such handles first: `finalize/1`,
  `XqliteNIF.stream_close/1` and `XqliteNIF.blob_close/1` answer the failure.

  SQLite can decline to free the handle, which answers
  `{:error, {:database_busy, %{code: 5, retry: :none}}}`. The drain has
  already run by then, so that answer never means "nothing happened": every
  prepared statement, stream and blob is finalized, and the connection —
  still open, with its hooks and its authorizer — can be closed again, and should be. Only a
  statement or backup a loaded extension keeps open makes SQLite decline; it is
  SQLite's own report, passed on rather than discarded.

  The other error is `{:error, {:lock_error, message}}`, after a
  thread panicked inside the NIF while holding a lock the close needs (Rust
  marks such a lock broken for good). Two locks can produce it and they leave
  different states behind: the connection's own lock, where the SQLite handle
  is never freed and the connection is abandoned; and the lock over the
  statements, streams and blobs opened on it, which close takes first, so the
  connection stays open, stays usable, and every later close repeats the same
  error. Neither is reachable today — this library's own Rust has no
  `unwrap`, `expect`, `panic!` or indexing outside its unit tests, and every
  SQLite callback it installs catches a panic of its own, so none unwinds
  through a held lock — and a broken lock is never repaired, because after a
  panic SQLite's own state may be half written and must not be touched.

  Emits `[:xqlite, :close, :start | :stop]` telemetry.
  """
  @spec close(conn()) :: :ok | error()
  def close(conn) do
    start_md = %{conn: conn, path: current_db_path(conn)}

    span_with_stop_metadata [:xqlite, :close], start_md do
      {XqliteNIF.close(conn), start_md}
    end
  end

  @doc """
  Returns the filesystem path of the connection's main database.

  `{:ok, path}` for file-backed databases, `{:ok, nil}` for in-memory
  and temporary databases (they have no backing file). No telemetry
  is emitted.
  """
  @spec db_path(conn()) :: {:ok, String.t() | nil} | error()
  def db_path(conn), do: XqliteNIF.db_path(conn)

  defp current_db_path(conn) do
    case XqliteNIF.db_path(conn) do
      {:ok, path} -> path
      {:error, _} -> nil
    end
  end

  defp judge_path(path) do
    case path in ["", ":memory:"] do
      true -> {:error, {:invalid_path, %{path: path}}}
      false -> :ok
    end
  end

  defp validate_open_opts(opts) do
    with :ok <- judge_options(opts, Keyword.keys(@open_opts_schema.schema)),
         :ok <- judge_limits(opts[:limits]) do
      case NimbleOptions.validate(opts, @open_opts_schema) do
        {:ok, validated} ->
          check_open_values(validated, [])

        {:error, %NimbleOptions.ValidationError{key: key, value: value}} ->
          invalid_option(key, value, :invalid_value)
      end
    end
  end

  defp judge_limits([{_category, _value} | rest]) when is_list(rest), do: judge_limits(rest)
  defp judge_limits([{_category, _value} | tail]), do: invalid_option(nil, tail, :not_a_pair)
  defp judge_limits([element | _rest]), do: invalid_option(nil, element, :not_a_pair)
  defp judge_limits(_empty_or_no_list), do: :ok

  defp check_open_values([], checked), do: {:ok, checked}

  defp check_open_values([{:limits, limits} | rest], checked) do
    with :ok <- judge_options(limits, Keyword.keys(limits)),
         {:ok, judge} <- XqliteNIF.open_in_memory(":memory:"),
         :ok <- put_limits(judge, limits),
         :ok <- XqliteNIF.close(judge),
         do: check_open_values(rest, [{:limits, limits} | checked])
  end

  defp check_open_values([{key, value} | rest], checked) do
    case Xqlite.Pragma.check_value(key, value) do
      {:ok, sqlite_value} -> check_open_values(rest, [{key, sqlite_value} | checked])
      {:error, _reason} -> invalid_option(key, value, :invalid_value)
    end
  end

  defp put_limits(_conn, []), do: :ok

  defp put_limits(conn, [{category, value} | rest]) do
    with {:ok, _in_force} <- put_limit(conn, category, value), do: put_limits(conn, rest)
  end

  @doc false
  @spec judge_options(term(), [atom()], [atom()]) :: :ok | error()
  def judge_options(opts, allowed, seen \\ [])

  def judge_options([], _allowed, _seen), do: :ok

  def judge_options([{key, value} | rest], allowed, seen) do
    case {key in allowed, key in seen} do
      {true, false} -> judge_options(rest, allowed, [key | seen])
      {true, true} -> invalid_option(key, value, :duplicate_key)
      {false, _} -> invalid_option(key, value, :unknown_key, %{allowed: allowed})
    end
  end

  def judge_options([element | _rest], _allowed, _seen),
    do: invalid_option(nil, element, :not_a_pair)

  def judge_options(tail, _allowed, _seen), do: invalid_option(nil, tail, :not_a_pair)

  @doc false
  @spec invalid_option(term(), term(), atom(), map()) :: error()
  def invalid_option(key, value, reason, details \\ %{}) do
    {:error, {:invalid_option, Map.merge(details, %{key: key, value: value, reason: reason})}}
  end

  defp option_value(opts, key, default, valid?) do
    value = Keyword.get(opts, key, default)

    case Keyword.has_key?(opts, key) and not valid?.(value) do
      true -> invalid_option(key, value, :invalid_value)
      false -> {:ok, value}
    end
  end

  defp apply_pragmas(conn, validated) do
    Enum.reduce_while(@pragma_order, :ok, fn key, :ok ->
      value = Keyword.fetch!(validated, key)

      case retry_busy(conn, fn -> XqliteNIF.set_pragma(conn, Atom.to_string(key), value) end) do
        {:ok, _} -> {:cont, :ok}
        {:error, _} = err -> {:halt, err}
      end
    end)
  end

  @doc """
  Checks an existing table for everything that would stop it becoming STRICT.

  Returns `{:ok, []}` if the table is clean, or `{:ok, violations}`. A
  violation is one of three maps:

  * a stored value SQLite would reject —
    `%{rowid: _, column: _, actual_type: _, expected_type: _}`;
  * a column whose declared type is not one STRICT knows —
    `%{kind: :unknown_declared_type, column: name, declared: type}`. STRICT
    accepts only `INT`, `INTEGER`, `REAL`, `TEXT`, `BLOB` and `ANY`, in any
    case, so `VARCHAR(255)`, `DATETIME` and `NUMERIC` are all rejected;
  * a column with no declared type at all —
    `%{kind: :missing_declared_type, column: name}`.

  An `ANY` column is checked by nothing: STRICT accepts the type and puts no
  rule on the values.

  The name resolves the way SQLite resolves an unqualified name: the `temp`
  database first, then `main`, then the attached databases in attach order,
  with ASCII case folded and no other letter — `"PEOPLE"` finds a table
  stored as `people`, `"ÄPFEL"` does not find one stored as `äpfel`.

  Objects that are not plain tables — views, virtual tables and the shadow
  tables that hold a virtual table's storage — return
  `{:error, {:not_a_plain_table, %{table: name, type: type}}}`, where `type`
  is `:view`, `:virtual` or `:shadow`.

  `WITHOUT ROWID` tables are not supported — the check reads each row's
  `rowid`, which such a table does not have — and return
  `{:error, {:without_rowid_unsupported, table}}`.

  This is a read-only check — it does not modify the table.
  """
  @spec check_strict_violations(conn(), String.t()) ::
          {:ok, [map()]} | error()
  def check_strict_violations(conn, table) when is_binary(table) do
    retry_busy(conn, fn ->
      with {:ok, _object, columns} <- strict_target(conn, table),
           do: strict_violations(conn, table, columns)
    end)
  end

  # SQLite resolves an unqualified name in `temp` before `main`, and in `main`
  # before the attached databases in attach order — the order PRAGMA table_list
  # reports them in — comparing names with ASCII case folded and no other
  # letter. The columns are read from the object that resolved, database
  # qualified, and every statement the rebuild issues names that database, so
  # the checks and the rebuild cannot disagree about which table they see.
  defp strict_target(conn, table) do
    with :ok <- reject_nul_byte(table),
         {:ok, object} <- resolve_object(conn, table),
         :ok <- reject_non_plain_table(object, table),
         :ok <- reject_without_rowid(object, table),
         {:ok, columns} <- get_typed_columns(conn, object, table) do
      {:ok, object, columns}
    end
  end

  # The name is compared against the schema listing now instead of being
  # written into a PRAGMA statement, which is where SQLite used to reject an
  # interior NUL byte.
  defp reject_nul_byte(table) do
    case String.contains?(table, <<0>>) do
      true -> {:error, :null_byte_in_string}
      false -> :ok
    end
  end

  defp resolve_object(conn, table) do
    folded = String.downcase(table, :ascii)

    with {:ok, objects} <- XqliteNIF.schema_list_objects(conn, :all) do
      objects
      |> Enum.filter(fn object -> String.downcase(object.name, :ascii) == folded end)
      |> resolved_object(table)
    end
  end

  defp resolved_object([], table), do: {:error, {:no_such_table, table}}

  defp resolved_object(matches, _table), do: {:ok, Enum.min_by(matches, &db_name_rank/1)}

  defp db_name_rank(%Xqlite.Schema.SchemaObjectInfo{db_name: "temp"}), do: 0
  defp db_name_rank(%Xqlite.Schema.SchemaObjectInfo{db_name: "main"}), do: 1
  defp db_name_rank(_object), do: 2

  defp reject_non_plain_table(%Xqlite.Schema.SchemaObjectInfo{object_type: :table}, _table),
    do: :ok

  defp reject_non_plain_table(%Xqlite.Schema.SchemaObjectInfo{object_type: type}, table),
    do: {:error, {:not_a_plain_table, %{table: table, type: type}}}

  defp strict_violations(conn, table, columns) do
    declared = Enum.flat_map(columns, &declared_type_violation/1)

    with {:ok, rows} <- run_violation_queries(conn, table, checked_columns(columns)) do
      {:ok, declared ++ rows}
    end
  end

  defp declared_type_violation({name, :missing}),
    do: [%{kind: :missing_declared_type, column: name}]

  defp declared_type_violation({name, {:unknown, declared}}),
    do: [%{kind: :unknown_declared_type, column: name, declared: declared}]

  defp declared_type_violation(_column), do: []

  defp checked_columns(columns), do: Enum.filter(columns, &checked_column?/1)

  defp checked_column?({_name, type}), do: type in [:integer, :real, :text, :blob]

  defp run_violation_queries(_conn, _table, []), do: {:ok, []}

  defp run_violation_queries(conn, table, columns) do
    {queries, params} =
      columns
      |> Enum.map(&violation_query(&1, table))
      |> Enum.unzip()

    union_sql = Enum.join(queries, " UNION ALL ")

    with {:ok, result} <- XqliteNIF.query(conn, union_sql, List.flatten(params)) do
      {:ok, Enum.map(result.rows, &to_violation/1)}
    end
  end

  defp violation_query({col_name, col_type}, table) do
    type_list =
      col_type
      |> strict_allowed_types()
      |> Enum.map_join(", ", &"'#{&1}'")

    quoted_col = Xqlite.Pragma.quote_name(col_name)
    expected = col_type |> Atom.to_string() |> String.upcase()

    sql =
      "SELECT rowid, ? AS col, typeof(#{quoted_col}) AS actual_type, ? AS expected_type " <>
        "FROM #{Xqlite.Pragma.quote_name(table)} " <>
        "WHERE typeof(#{quoted_col}) NOT IN (#{type_list})"

    {sql, [col_name, expected]}
  end

  defp to_violation([rowid, col, actual, expected]) do
    %{rowid: rowid, column: col, actual_type: actual, expected_type: expected}
  end

  defp reject_without_rowid(%Xqlite.Schema.SchemaObjectInfo{is_without_rowid: true}, table),
    do: {:error, {:without_rowid_unsupported, table}}

  defp reject_without_rowid(_object, _table), do: :ok

  @doc """
  Converts an existing table to STRICT mode via table rebuild.

  This creates a new STRICT table, copies all data, drops the original and
  renames the new table, in one transaction run by one call that holds the
  connection's lock from its first statement to its last. A process that
  shares the connection waits for the whole rebuild, so what it sends runs
  before the rebuild or after it, never inside the rebuild's transaction. That
  wait covers the copy and the index builds, and no cancel token stops
  the call. A step that fails, a `COMMIT` that answers busy included, rolls the
  transaction back and leaves the table as it was. When that `ROLLBACK` itself
  fails, which only running out of memory causes, the transaction stays open,
  `autocommit/1` says so, and `PRAGMA foreign_keys` stays off.

  If anything `check_strict_violations/2` reports would stop the conversion —
  a stored value SQLite would reject, a column whose declared type STRICT does
  not know, a column with no declared type — the operation fails with
  `{:error, {:strict_violations, violations}}` before any SQL runs, and the
  original table is left untouched.

  Any name SQLite accepts works, whatever quoting the stored `CREATE TABLE`
  statement uses: the rebuild rewrites that statement's own name token and
  quotes every name it emits. A table that is already STRICT returns `:ok`
  and no statement runs at all.

  The name resolves the way SQLite resolves an unqualified name — the `temp`
  database first, then `main`, then the attached databases in attach order,
  with ASCII case folded and no other letter — and the rebuild runs in the
  database the table was found in, under the spelling stored there.

  Objects that are not plain tables — views, virtual tables and the shadow
  tables that hold a virtual table's storage — return
  `{:error, {:not_a_plain_table, %{table: name, type: type}}}`.

  `WITHOUT ROWID` tables are not supported and return
  `{:error, {:without_rowid_unsupported, table}}`.

  The rebuild puts back everything SQLite hangs off a table: the rowids, gaps
  included; the indexes; the triggers, a `TEMP` trigger — which lives in the
  `temp` database, not in the table's — included; and the views that read the
  table keep answering. The rows of child tables are left alone:
  `PRAGMA foreign_keys` is switched off for the rebuild, so dropping the
  original runs no `ON DELETE` action, and `PRAGMA legacy_alter_table` is
  switched on for it, so a view still naming the original does not fail the
  rename. Both are read, switched and put back inside the same call, after the
  transaction has ended, on every path.
  The copy's column list comes from `PRAGMA table_info`, so a table with
  generated columns converts too.

  The rebuild needs a transaction of its own. Called while the caller has one
  open it returns `{:error, :transaction_in_progress}` and touches nothing —
  its rollback would discard the caller's uncommitted rows. It answers the same
  when another process on the connection opens a transaction after the call
  has begun. A statement of the connection that has started and not finished,
  such as a prepared statement stepped and not reset, a stream partly read or
  an open blob handle, makes it return
  `{:error, :statement_mid_run}` and change nothing, since the
  rebuild's rollback could undo that statement's write: finish, reset or close
  it first. Two more rejections come before any statement runs: an existing
  `<table>_xqlite_strict_rebuild` in the same database returns
  `{:error, {:table_exists, name}}`, and a table declaring all three of
  `rowid`, `_rowid_` and `oid` as columns without one of them being the
  `INTEGER PRIMARY KEY` alias returns `{:error, {:rowid_shadowed, table}}`,
  because with every spelling taken the copy cannot name the rowid.

  The rebuild reads the stored definitions of the table, its indexes and its
  triggers, a `TEMP` trigger included, and the schema version of the table's
  database before its transaction begins, and again inside it. When one has
  changed in between, because another process or connection added, dropped or
  renamed a column, created or dropped an index or a trigger, dropped or
  renamed the table, or changed anything else in that database's schema, it
  returns `{:error, {:table_changed, %{table: name}}}` with nothing changed;
  run the call again.

  When the rebuilt table is not STRICT, as with a stored `CREATE TABLE` text,
  edited by hand, that has a comment or a semicolon behind its last closing
  parenthesis, the rebuild is rolled back and the call returns
  `{:error, {:strict_not_applied, %{table: name}}}`.

  ## Examples

      :ok = Xqlite.enable_strict_table(conn, "users")

  """
  @spec enable_strict_table(conn(), String.t()) :: :ok | error()
  def enable_strict_table(conn, table) when is_binary(table) do
    retry_busy(conn, fn ->
      with {:ok, object, columns} <- strict_target(conn, table),
           do: convert_to_strict(conn, object, columns)
    end)
  end

  defp convert_to_strict(_conn, %Xqlite.Schema.SchemaObjectInfo{strict: true}, _columns),
    do: :ok

  defp convert_to_strict(conn, object, columns) do
    with {:ok, version} <- schema_version(conn, object.db_name),
         {:ok, violations} <- strict_violations(conn, object.name, columns),
         :ok <- reject_violations(violations),
         {:ok, create_sql} <- table_create_sql(conn, object.db_name, object.name) do
      rebuild_as_strict(conn, object.db_name, object.name, version, create_sql)
    end
  end

  # Read first: a column dropped and added back while the plan is read moves only this.
  defp schema_version(conn, db_name) do
    case XqliteNIF.query(
           conn,
           "PRAGMA #{Xqlite.Pragma.quote_name(db_name)}.schema_version",
           []
         ) do
      {:ok, %{rows: [[version]]}} when is_integer(version) ->
        {:ok, version}

      {:ok, %{rows: rows}} ->
        {:error,
         {:schema_parsing_error, %{context: "schema_version", unexpected_value: inspect(rows)}}}

      {:error, _} = err ->
        err
    end
  end

  defp reject_violations([]), do: :ok

  defp reject_violations(violations), do: {:error, {:strict_violations, violations}}

  defp table_create_sql(conn, db_name, table) do
    sql =
      "SELECT sql FROM #{Xqlite.Pragma.quote_name(db_name)}.sqlite_master " <>
        "WHERE type='table' AND name=?"

    case XqliteNIF.query(conn, sql, [table]) do
      {:ok, %{rows: [[create_sql]]}} -> {:ok, create_sql}
      {:ok, %{rows: []}} -> {:error, {:no_such_table, table}}
      {:error, _} = err -> err
    end
  end

  defp get_typed_columns(conn, object, table) do
    db_name = Xqlite.Pragma.quote_name(object.db_name)
    name = Xqlite.Pragma.quote_name(object.name)
    sql = "PRAGMA #{db_name}.table_info(#{name})"

    case XqliteNIF.query(conn, sql, []) do
      {:ok, %{rows: []}} -> {:error, {:no_such_table, table}}
      {:ok, %{rows: rows}} -> {:ok, Enum.map(rows, &declared_column/1)}
      {:error, _} = err -> err
    end
  end

  defp declared_column([_cid, name, type | _rest]), do: {name, parse_column_type(type)}

  # STRICT accepts these six declared types and nothing else, in any case.
  # Anything else, and the empty type an untyped column reports, is what
  # `CREATE TABLE ... STRICT` refuses as an unknown or a missing datatype.
  defp parse_column_type(type) when is_binary(type) do
    case String.downcase(type) do
      "integer" -> :integer
      "int" -> :integer
      "real" -> :real
      "text" -> :text
      "blob" -> :blob
      "any" -> :any
      "" -> :missing
      _other -> {:unknown, type}
    end
  end

  defp parse_column_type(_type), do: :missing

  defp strict_allowed_types(:integer), do: ["integer", "null"]
  defp strict_allowed_types(:real), do: ["real", "integer", "null"]
  defp strict_allowed_types(:text), do: ["text", "integer", "real", "null"]
  defp strict_allowed_types(:blob), do: ["blob", "null"]
  defp strict_allowed_types(:any), do: ["integer", "real", "text", "blob", "null"]

  # Every name the rebuild writes carries the database the table was resolved in,
  # except the `RENAME TO` target: SQLite takes a bare name there and calls a
  # qualified one a syntax error.
  defp rebuild_as_strict(conn, db_name, table, version, original_create_sql) do
    with :ok <- reject_open_transaction(conn),
         :ok <- reject_tmp_collision(conn, db_name, tmp_table_name(table)),
         {:ok, statements, stored} <- rebuild_plan(conn, db_name, table, original_create_sql) do
      XqliteNIF.strict_rebuild(conn, statements, db_name, table, version, stored)
    end
  end

  defp tmp_table_name(table), do: table <> "_xqlite_strict_rebuild"

  defp reject_open_transaction(conn) do
    case autocommit(conn) do
      {:ok, true} -> :ok
      {:ok, false} -> {:error, :transaction_in_progress}
      {:error, _} = err -> err
    end
  end

  # A trigger's name never collides with a table's; every other object's does.
  defp reject_tmp_collision(conn, db_name, tmp_name) do
    sql =
      "SELECT 1 FROM #{Xqlite.Pragma.quote_name(db_name)}.sqlite_master " <>
        "WHERE name=? AND type<>'trigger'"

    case XqliteNIF.query(conn, sql, [tmp_name]) do
      {:ok, %{rows: []}} -> :ok
      {:ok, %{rows: _rows}} -> {:error, {:table_exists, tmp_name}}
      {:error, _} = err -> err
    end
  end

  defp rebuild_plan(conn, db_name, table, original_create_sql) do
    with {:ok, columns} <- copy_column_list(conn, db_name, table),
         {:ok, saved} <- saved_object_sqls(conn, db_name, table),
         {:ok, replays, saved_texts} <- plan_replays(saved) do
      statements = rebuild_statements(db_name, table, original_create_sql, columns)
      {:ok, statements ++ replays, [original_create_sql | saved_texts]}
    end
  end

  defp rebuild_statements(db_name, table, original_create_sql, columns) do
    qualified_table = qualified_name(db_name, table)
    qualified_tmp = qualified_name(db_name, tmp_table_name(table))

    [
      strict_create_sql(original_create_sql, qualified_tmp),
      "INSERT INTO #{qualified_tmp} (#{columns}) SELECT #{columns} FROM #{qualified_table}",
      "DROP TABLE #{qualified_table}",
      "ALTER TABLE #{qualified_tmp} RENAME TO #{Xqlite.Pragma.quote_name(table)}"
    ]
  end

  defp qualified_name(db_name, name) do
    Xqlite.Pragma.quote_name(db_name) <> "." <> Xqlite.Pragma.quote_name(name)
  end

  defp strict_create_sql(create_sql, tmp_name) do
    create_sql
    |> put_strict_option()
    |> rename_table_token(tmp_name)
  end

  defp put_strict_option(create_sql) do
    definition =
      create_sql
      |> String.trim_trailing()
      |> String.replace_suffix("STRICT", "")
      |> String.trim_trailing()

    case String.ends_with?(definition, ")") do
      true -> definition <> " STRICT"
      false -> create_sql
    end
  end

  # sqlite_master keeps the CREATE TABLE statement exactly as it was written,
  # minus the database qualifier, which SQLite strips before storing it. So the
  # table's own name token can be bare, "double-quoted", `backticked` or
  # [bracketed] and nothing else. The row was selected by name, so that token
  # is this table's by construction: replacing it needs no pattern built from
  # the caller's name.
  defp rename_table_token(create_sql, tmp_name) do
    case Regex.run(~r/^\s*CREATE\s+TABLE\s+(?:IF\s+NOT\s+EXISTS\s+)?/i, create_sql) do
      [prefix] -> replace_name_token(create_sql, byte_size(prefix), tmp_name)
      _no_match -> create_sql
    end
  end

  defp replace_name_token(create_sql, prefix_len, tmp_name) do
    prefix = binary_part(create_sql, 0, prefix_len)
    rest = binary_part(create_sql, prefix_len, byte_size(create_sql) - prefix_len)

    case name_token_length(rest) do
      :error -> create_sql
      {:ok, len} -> prefix <> tmp_name <> binary_part(rest, len, byte_size(rest) - len)
    end
  end

  defp name_token_length(rest), do: scan_name_token(rest, 0)

  defp scan_name_token(rest, taken) do
    case take_identifier(rest) do
      :error ->
        :error

      {:ok, len} ->
        rest
        |> binary_part(len, byte_size(rest) - len)
        |> scan_dotted(taken + len)
    end
  end

  defp scan_dotted(_rest, taken), do: {:ok, taken}

  defp take_identifier("\"" <> tail), do: take_double_quoted(tail, 1)
  defp take_identifier("`" <> tail), do: take_backticked(tail, 1)
  defp take_identifier("[" <> tail), do: take_bracketed(tail, 1)
  defp take_identifier(rest), do: take_bare(rest, 0)

  defp take_double_quoted("\"\"" <> tail, len), do: take_double_quoted(tail, len + 2)
  defp take_double_quoted("\"" <> _tail, len), do: {:ok, len + 1}
  defp take_double_quoted("", _len), do: :error

  defp take_double_quoted(<<_byte::binary-size(1), tail::binary>>, len),
    do: take_double_quoted(tail, len + 1)

  defp take_backticked("``" <> tail, len), do: take_backticked(tail, len + 2)
  defp take_backticked("`" <> _tail, len), do: {:ok, len + 1}
  defp take_backticked("", _len), do: :error

  defp take_backticked(<<_byte::binary-size(1), tail::binary>>, len),
    do: take_backticked(tail, len + 1)

  # Bracket quoting has no escape: the first ] ends the name.
  defp take_bracketed("]" <> _tail, len), do: {:ok, len + 1}
  defp take_bracketed("", _len), do: :error

  defp take_bracketed(<<_byte::binary-size(1), tail::binary>>, len),
    do: take_bracketed(tail, len + 1)

  defp take_bare("", 0), do: :error
  defp take_bare("", len), do: {:ok, len}

  defp take_bare(<<byte::binary-size(1), tail::binary>>, len) do
    case ends_bare_name?(byte) do
      true -> take_bare("", len)
      false -> take_bare(tail, len + 1)
    end
  end

  defp ends_bare_name?(byte),
    do: byte in [" ", "\t", "\n", "\r", "\f", "\v", "(", ")", ",", "."]

  defp copy_column_list(conn, db_name, table) do
    with {:ok, info} <- table_info_rows(conn, db_name, table),
         {:ok, names} <- copy_names(conn, db_name, table, info) do
      {:ok, Enum.map_join(names, ", ", &Xqlite.Pragma.quote_name/1)}
    end
  end

  defp table_info_rows(conn, db_name, table) do
    sql =
      "PRAGMA #{Xqlite.Pragma.quote_name(db_name)}.table_info(#{Xqlite.Pragma.quote_name(table)})"

    case XqliteNIF.query(conn, sql, []) do
      {:ok, %{rows: rows}} -> {:ok, rows}
      {:error, _} = err -> err
    end
  end

  defp copy_names(conn, db_name, table, info) do
    names = Enum.flat_map(info, &column_name/1)

    case unshadowed_rowid_name(names) do
      {:ok, rowid_name} -> {:ok, [rowid_name | names]}
      :error -> aliased_copy_names(conn, db_name, table, names, info)
    end
  end

  defp column_name([_cid, name | _rest]), do: [name]
  defp column_name(_row), do: []

  defp unshadowed_rowid_name(names) do
    declared = Enum.map(names, &String.downcase/1)

    case Enum.find(["rowid", "_rowid_", "oid"], &(&1 not in declared)) do
      nil -> :error
      name -> {:ok, name}
    end
  end

  defp aliased_copy_names(conn, db_name, table, names, info) do
    with {:ok, aliased} <- rowid_alias?(conn, db_name, table, info) do
      copy_names_or_refusal(aliased, names, table)
    end
  end

  defp copy_names_or_refusal(true, names, _table), do: {:ok, names}
  defp copy_names_or_refusal(false, _names, table), do: {:error, {:rowid_shadowed, table}}

  # An INTEGER PRIMARY KEY is the rowid itself and gets no index, while
  # `INT PRIMARY KEY` and `INTEGER PRIMARY KEY DESC` are ordinary keys with
  # one — a difference `table_info` alone does not show.
  defp rowid_alias?(conn, db_name, table, info) do
    with {:ok, rows} <- index_list_rows(conn, db_name, table) do
      {:ok, integer_primary_key?(info) and not Enum.any?(rows, &primary_key_index?/1)}
    end
  end

  defp index_list_rows(conn, db_name, table) do
    sql =
      "PRAGMA #{Xqlite.Pragma.quote_name(db_name)}.index_list(#{Xqlite.Pragma.quote_name(table)})"

    case XqliteNIF.query(conn, sql, []) do
      {:ok, %{rows: rows}} -> {:ok, rows}
      {:error, _} = err -> err
    end
  end

  defp integer_primary_key?(info), do: Enum.any?(info, &integer_primary_key_column?/1)

  defp integer_primary_key_column?([_cid, _name, type, _notnull, _default, 1])
       when is_binary(type), do: String.downcase(type) == "integer"

  defp integer_primary_key_column?(_row), do: false

  defp primary_key_index?([_seq, _name, _unique, "pk" | _rest]), do: true
  defp primary_key_index?(_row), do: false

  defp saved_object_sqls(conn, db_name, table) do
    with {:ok, indexes} <- object_sqls(conn, db_name, table, "index"),
         {:ok, triggers} <- object_sqls(conn, db_name, table, "trigger"),
         {:ok, temp_triggers} <- temp_trigger_sqls(conn, db_name, table) do
      {:ok, indexes ++ triggers ++ temp_triggers}
    end
  end

  # A TEMP trigger on the name lives in `temp`, and the DROP deletes only the
  # table's own, so a replay into `temp` skips one it left (`IF NOT EXISTS`).
  defp temp_trigger_sqls(_conn, "temp", _table), do: {:ok, []}

  defp temp_trigger_sqls(conn, _db_name, table),
    do: object_sqls(conn, "temp", table, "trigger")

  defp object_sqls(conn, db_name, table, type) do
    sql =
      "SELECT sql FROM #{Xqlite.Pragma.quote_name(db_name)}.sqlite_master " <>
        "WHERE type=? AND tbl_name=? COLLATE NOCASE AND sql IS NOT NULL"

    case XqliteNIF.query(conn, sql, [type, table]) do
      {:ok, %{rows: rows}} -> saved_sqls(rows, db_name, [])
      {:error, _} = err -> err
    end
  end

  defp saved_sqls([], _db_name, acc), do: {:ok, Enum.reverse(acc)}

  defp saved_sqls([[sql] | rest], db_name, acc) when is_binary(sql),
    do: saved_sqls(rest, db_name, [{db_name, sql} | acc])

  defp saved_sqls([row | _rest], _db_name, _acc),
    do:
      {:error,
       {:schema_parsing_error, %{context: "sqlite_master", unexpected_value: inspect(row)}}}

  defp plan_replays([]), do: {:ok, [], []}

  defp plan_replays([{db_name, sql} | rest]) do
    with {:ok, qualified} <- qualify_object_sql(db_name, sql),
         {:ok, replays, saved_texts} <- plan_replays(rest) do
      {:ok, [qualified | replays], [sql | saved_texts]}
    end
  end

  # SQLite strips the database qualifier, `TEMP` and `IF NOT EXISTS` before
  # storing, so a qualifier put in front of the stored name token — never over
  # it — replays the object where it was and stores the same bytes again.
  defp qualify_object_sql(db_name, sql) do
    case Regex.run(~r/^\s*CREATE\s+(?:UNIQUE\s+)?(?:INDEX|TRIGGER)\s+/i, sql) do
      [prefix] ->
        {:ok, insert_db_name_qualifier(sql, prefix, db_name)}

      _no_match ->
        {:error, {:schema_parsing_error, %{context: "sqlite_master", unexpected_value: sql}}}
    end
  end

  defp insert_db_name_qualifier(sql, prefix, "temp"),
    do: String.replace_prefix(sql, prefix, prefix <> ~s|IF NOT EXISTS "temp".|)

  defp insert_db_name_qualifier(sql, prefix, db_name) do
    qualified = prefix <> Xqlite.Pragma.quote_name(db_name) <> "."
    String.replace_prefix(sql, prefix, qualified)
  end

  defp exec(conn, sql) do
    case XqliteNIF.execute(conn, sql) do
      {:ok, _} -> :ok
      {:error, _} = err -> err
    end
  end

  @doc """
  Enables foreign key constraint enforcement for the given database connection.

  SQLite's own default is to parse foreign key constraints without enforcing
  them, but the bundled SQLite is built with `SQLITE_DEFAULT_FOREIGN_KEYS`,
  so every connection starts with enforcement on, however it was opened. This
  function turns enforcement back on after `disable_foreign_key_enforcement/1`
  or an `open/2` with `foreign_keys: false`.

  Inside a transaction, where SQLite ignores the switch, it answers
  `{:error, :transaction_in_progress}` and changes nothing.

  See: [SQLite PRAGMA foreign_keys](https://www.sqlite.org/pragma.html#pragma_foreign_keys)
  """
  @spec enable_foreign_key_enforcement(conn()) :: :ok | error()
  def enable_foreign_key_enforcement(conn) do
    with {:ok, _row} <- XqliteNIF.set_pragma(conn, "foreign_keys", :on), do: :ok
  end

  @doc """
  Disables foreign key constraint enforcement for the given database connection;
  `open/2` turns it on unless told otherwise.

  See `enable_foreign_key_enforcement/1` for details.
  """
  @spec disable_foreign_key_enforcement(conn()) :: :ok | error()
  def disable_foreign_key_enforcement(conn) do
    with {:ok, _row} <- XqliteNIF.set_pragma(conn, "foreign_keys", :off), do: :ok
  end

  @doc """
  Executes a SQL query and returns a `%Xqlite.Result{}` struct.

  For SELECT queries, `num_rows` is the count of returned rows and `changes`
  is 0. For DML (INSERT/UPDATE/DELETE), `num_rows` is 0 (no result rows)
  and `changes` is the number of affected rows.

  Uses `XqliteNIF.query_with_changes_cancellable/4` which captures the affected row count
  atomically inside the connection lock. For zero-overhead access without the
  changes field, use `XqliteNIF.query/3` directly.

  SQLite makes every change of a `RETURNING` write before it hands back the
  first row, so a row that cannot be read (TEXT that is not valid UTF-8,
  `{:error, {:utf8_error, %{column: column, message: message}}}`) leaves the write in place:
  committed in autocommit mode, unless that commit fails, when SQLite rolls the
  write back and the call answers the commit's error instead; pending inside a
  transaction, where `rollback/1` undoes it.

  When another connection holds a lock the statement needs, the call waits in your process as the
  busy timeout or policy says, then answers `{:error, {:database_busy, %{retry: :call, …}}}`:
  nothing of the call remains. Inside a transaction that has already read the database, a write
  meeting another writer answers `retry: :transaction` at once: roll back and run the transaction
  again, or open transactions that write with `begin(conn, :immediate)`. A `COMMIT` or `RELEASE`
  SQLite refuses beside this connection's running write answers `{:error, :statement_mid_run}`.

  Parameters, one rule on every function: a plain list is positional (`?1`, `?2`,
  …) and its length must be the statement's own parameter count, otherwise
  `{:error, {:invalid_parameter_count, %{expected: _, provided: _}}}` before a
  value is bound — `[]` and `nil` count as zero. A keyword list is named and
  must name every parameter once: a key the statement lacks is
  `{:error, {:invalid_parameter_name, name}}`, two keys on one parameter are
  `{:error, {:duplicate_parameter_name, name}}`, and a parameter no key named
  is `{:error, {:missing_parameter, %{index: _, name: _}}}` — `nil` there for
  a bare `?`, and a statement holding `?` or `?3` takes a positional list
  only. A key starting with `:`, `@` or `$` names that parameter as written;
  every other key gets the `:` prefix, so `[a: 1]` names `:a` and
  `[{:"@b", 1}]` names `@b`. The first two rejections carry the name the
  key resolved to that way, never the key itself: `[c: 1]` answers `":c"`.
  `:missing_parameter` carries SQLite's own spelling of the parameter no key
  named, read from the statement. A statement of more than 2 048 parameters
  rejects any keyword list with `{:error, {:too_many_named_parameters, _}}`.

  Column names are read before anything is bound or run. A name that is not
  UTF-8 answers
  `{:error, {:column_name_not_utf8, %{column: index, name: bytes}}}` for the
  first such column; a CTE column list renames columns by position,
  `WITH s(a, b) AS (SELECT * FROM t) SELECT * FROM s`. An authorizer on the
  connection (`set_authorizer/2`) changes
  neither answer, except that a statement it denies answers
  `{:error, {:authorization_denied, %{code: 23, message: message}}}` at prepare, as a deny of
  `:read` or `:select` does for a `SELECT` of such a column, that CTE
  included. When
  another connection changes the table between the read and the first step,
  the answer comes after that step, a write in the statement having run and, in autocommit
  mode, been committed (the error does not undo it):
  `{:error, {:columns_changed, %{expected: names, live: names}}}` when the
  names differ, the name error when a new name is not UTF-8.

  ## Options

    * `:type_extensions` — a list of `Xqlite.TypeExtension` modules.
      Parameters are encoded through the chain before binding and result
      rows are decoded through it after fetching (first match wins, same
      semantics as `stream/4`). Default: `[]` (values pass through
      untouched). An extension that claims a parameter but cannot store it
      fails the call with
      `{:error, {:type_extension_refused, %{position: n, extension: module,
      reason: reason}}}` before any SQL runs; `n` is the parameter's 1-based
      place in the list. A value an extension rejects on decode fails it with
      `column: n` instead, after the statement ran: its changes stand.
      The option itself must be a proper list of extension modules, or `nil`
      for none; anything else returns
      `{:error, {:invalid_type_extensions, rejection}}` before anything
      runs, as in `stream/4`.
    * `:cancel_tokens` — a token from `create_cancel_token/0`, a list of them, or `nil`
      for none, like `[]`, the default. Signalling any one of them ends the call with
      `{:error, :operation_cancelled}`, and a write cancelled while it runs
      rolls back the whole transaction, as `create_cancel_token/0` describes. Any other value that
      is no live token, or a list holding one, returns
      `{:error, {:invalid_cancel_tokens, _}}` before the statement runs.
      A call waiting for another connection's lock reads them before each attempt and sleep.
  """
  @spec query(conn(), String.t(), list() | keyword(), keyword()) ::
          {:ok, Xqlite.Result.t()} | error()
  def query(conn, sql, params \\ [], opts \\ []) do
    with {:ok, extensions} <- type_extensions(opts, [:cancel_tokens, :type_extensions]),
         do: query_span(conn, sql, params, extensions, Keyword.get(opts, :cancel_tokens, []))
  end

  defp query_span(conn, sql, params, extensions, tokens) do
    start_md = %{
      conn: conn,
      sql: sql,
      params_count: params_count(params),
      cancellable?: List.wrap(tokens) != []
    }

    span_with_stop_metadata [:xqlite, :query], start_md do
      with :ok <- validate_cancel_tokens(tokens),
           {:ok, bound_params} <-
             Xqlite.TypeExtension.encode_params_checked(params, extensions) do
        run_query(conn, sql, bound_params, extensions, List.wrap(tokens), start_md)
      else
        {:error, reason} -> {{:error, reason}, query_error_metadata(start_md, reason)}
      end
    end
  end

  defp run_query(conn, sql, bound_params, extensions, tokens, start_md) do
    query = fn -> XqliteNIF.query_with_changes_cancellable(conn, sql, bound_params, tokens) end

    with {:ok, map} <- retry_busy(conn, query, cancel_tokens: tokens),
         {:ok, result} <- decode_result_rows(map, extensions) do
      {{:ok, result},
       Map.merge(start_md, %{
         result_class: :ok,
         error_reason: nil,
         num_rows: result.num_rows,
         changes: result.changes
       })}
    else
      {:error, :operation_cancelled} = err ->
        emit_cancel_honored(conn, :query, tokens)
        {err, query_error_metadata(start_md, :operation_cancelled)}

      {:error, reason} = err ->
        {err, query_error_metadata(start_md, reason)}
    end
  end

  defp query_error_metadata(start_md, reason) do
    Map.merge(start_md, %{
      result_class: :error,
      error_reason: reason,
      num_rows: nil,
      changes: nil
    })
  end

  @doc """
  Executes a SQL statement and returns a `%Xqlite.Result{}`.

  For DML statements, `changes` contains the number of affected rows. A
  statement that returns rows runs to its end with its rows dropped, so an
  `INSERT ... RETURNING` answers its count here; `query/4` reads the rows and says how locks wait.

  Parameters, one rule on every function: a plain list is positional (`?1`, `?2`,
  …) and its length must be the statement's own parameter count, otherwise
  `{:error, {:invalid_parameter_count, %{expected: _, provided: _}}}` before a
  value is bound — `[]` and `nil` count as zero. A keyword list is named and
  must name every parameter once: a key the statement lacks is
  `{:error, {:invalid_parameter_name, name}}`, two keys on one parameter are
  `{:error, {:duplicate_parameter_name, name}}`, and a parameter no key named
  is `{:error, {:missing_parameter, %{index: _, name: _}}}` — `nil` there for
  a bare `?`, and a statement holding `?` or `?3` takes a positional list
  only. A key starting with `:`, `@` or `$` names that parameter as written;
  every other key gets the `:` prefix, so `[a: 1]` names `:a` and
  `[{:"@b", 1}]` names `@b`. The first two rejections carry the name the
  key resolved to that way, never the key itself: `[c: 1]` answers `":c"`.
  `:missing_parameter` carries SQLite's own spelling of the parameter no key
  named, read from the statement. A statement of more than 2 048 parameters
  rejects any keyword list with `{:error, {:too_many_named_parameters, _}}`.

  ## Options

    * `:type_extensions` — a list of `Xqlite.TypeExtension` modules;
      parameters are encoded through the chain before binding (there are
      no result rows to decode). Default: `[]`. A parameter an extension
      rejects fails the call with `{:error, {:type_extension_refused, _}}`,
      as described in `query/4`.
      The option itself must be a proper list of extension modules, or `nil`
      for none; anything else returns
      `{:error, {:invalid_type_extensions, rejection}}` before anything
      runs, as in `stream/4`.
    * `:cancel_tokens` — as in `query/4`.
  """
  @spec execute(conn(), String.t(), list() | keyword(), keyword()) ::
          {:ok, Xqlite.Result.t()} | error()
  def execute(conn, sql, params \\ [], opts \\ []) do
    with {:ok, extensions} <- type_extensions(opts, [:cancel_tokens, :type_extensions]),
         do: execute_span(conn, sql, params, extensions, Keyword.get(opts, :cancel_tokens, []))
  end

  defp execute_span(conn, sql, params, extensions, tokens) do
    start_md = %{
      conn: conn,
      sql: sql,
      params_count: params_count(params),
      cancellable?: List.wrap(tokens) != []
    }

    span_with_stop_metadata [:xqlite, :execute], start_md do
      with :ok <- validate_cancel_tokens(tokens),
           {:ok, bound_params} <-
             Xqlite.TypeExtension.encode_params_checked(params, extensions) do
        run_execute(conn, sql, bound_params, List.wrap(tokens), start_md)
      else
        {:error, reason} -> {{:error, reason}, execute_error_metadata(start_md, reason)}
      end
    end
  end

  defp run_execute(conn, sql, bound_params, tokens, start_md) do
    execute = fn -> XqliteNIF.execute_cancellable(conn, sql, bound_params, tokens) end

    case retry_busy(conn, execute, cancel_tokens: tokens) do
      {:ok, affected} ->
        result = %Xqlite.Result{
          columns: [],
          rows: [],
          num_rows: 0,
          changes: affected
        }

        {{:ok, result},
         Map.merge(start_md, %{
           result_class: :ok,
           error_reason: nil,
           affected_rows: affected
         })}

      {:error, :operation_cancelled} = err ->
        emit_cancel_honored(conn, :execute, tokens)
        {err, execute_error_metadata(start_md, :operation_cancelled)}

      {:error, reason} = err ->
        {err, execute_error_metadata(start_md, reason)}
    end
  end

  defp execute_error_metadata(start_md, reason) do
    Map.merge(start_md, %{
      result_class: :error,
      error_reason: reason,
      affected_rows: nil
    })
  end

  defp decode_result_rows(map, extensions) do
    with {:ok, decoded} <- decode_map_rows(map, extensions),
         do: {:ok, Xqlite.Result.from_map(decoded)}
  end

  defp decode_map_rows(map, []), do: {:ok, map}

  defp decode_map_rows(%{rows: rows} = map, extensions) do
    with {:ok, decoded} <- Xqlite.TypeExtension.decode_rows_checked(rows, extensions),
         do: {:ok, %{map | rows: decoded}}
  end

  @doc """
  Executes a SQL batch (multiple statements separated by semicolons).

  Wraps `XqliteNIF.execute_batch_cancellable/3` and emits `[:xqlite, :execute_batch, :*]`
  telemetry. No parameter binding inside the batch.

  SQLite runs the statements one at a time, each to its end, reading and
  dropping a `SELECT`'s rows. The SQL length limit (`put_limit/3`,
  `:sql_length`) applies to each statement's own text, a trailing comment
  included. The first failure stops the batch and returns that error, a
  compile error carrying the text from the failing statement on as its SQL.

  The statements that ran before a failure stay applied, unless the batch
  opened a transaction itself (`BEGIN` or `SAVEPOINT`): that one is rolled
  back, a `COMMIT` that failed as busy included, so run the whole batch
  again. A transaction open before the call stays open with the batch's
  earlier statements in it, and so does one the batch opens after
  committing the caller's (`COMMIT; BEGIN; ...`). When that `ROLLBACK`
  itself fails, the transaction stays open and `autocommit/1` says so. SQLite itself can still
  roll back the caller's transaction, when it stops a write for a cancel or for the `:length`
  limit (see the Gotchas guide). After a lock wait as in
  `query/4` the batch goes on from the statement that met the lock, or from its own `BEGIN`.

  Outside a transaction, beside a statement, stream or blob of the connection mid-run, the
  batch answers `{:error, :statement_mid_run}` and runs nothing: that statement's write would
  join the batch's transaction, and a failed batch's rollback would undo it or end its read.

  ## Options

    * `:cancel_tokens` — as in `query/4`. The tokens are read after each
      statement compiles and before it runs, as well as at SQLite's progress
      checks, so a signal stops a batch of short statements between two of
      them; a cancelled batch rolls back a transaction it opened, as a failed
      one does.
  """
  @spec execute_batch(conn(), String.t(), keyword()) :: :ok | error()
  def execute_batch(conn, sql_batch, opts \\ []) when is_binary(sql_batch) do
    with :ok <- judge_options(opts, [:cancel_tokens]),
         do: execute_batch_span(conn, sql_batch, Keyword.get(opts, :cancel_tokens, []))
  end

  @doc """
  Runs a SQL statement and returns an `%Xqlite.ExplainAnalyze{}` report.

  The statement is executed in full (rows are fetched and discarded). The
  returned struct combines the static `EXPLAIN QUERY PLAN` tree with
  runtime counters from `sqlite3_stmt_scanstatus_v2` / `sqlite3_stmt_status`
  and a wall-clock measurement around the execution. See
  `Xqlite.ExplainAnalyze` for the field layout and how to interpret it.

  SQLite collects the per-scan counters only during this call, so no other
  statement pays for them. The call makes it compile the connection's prepared
  statements again at their next use: one that no longer fits a limit lowered
  since its prepare (`put_limit/3`) fails then. While a statement or stream of
  the connection is mid-run, between two of its rows, the call answers
  `{:error, :statement_mid_run}` and runs nothing.

  The SQL must hold exactly one statement, the same rule `prepare/2` and
  `query/3` apply: SQL holding no statement at all is
  `{:error, :no_statement}` rather than a report of zeroes, and a
  second statement after the first is `{:error, :multiple_statements}`.

  The statement runs for real, so parameters follow `query/4`'s rule: a
  positional list whose length is not the statement's own parameter count is
  `{:error, {:invalid_parameter_count, %{expected: _, provided: _}}}` before
  anything is bound, `[]` and `nil` count as zero parameters, and a keyword
  list must name every parameter of the statement exactly once — see
  `query/4` for the three rejections, the 2 048 cap and how a key names a parameter.

  ## Options

    * `:type_extensions` — a list of `Xqlite.TypeExtension` modules;
      parameters are encoded through the chain before binding, as in
      `query/4`, so the statement profiled here is the one the application
      runs. A parameter an extension rejects returns
      `{:error, {:type_extension_refused, _}}`. Default: `[]`.
      The option itself must be a proper list of extension modules, or `nil`
      for none; anything else returns
      `{:error, {:invalid_type_extensions, rejection}}` before anything
      runs, as in `stream/4`.

  ## Examples

      iex> {:ok, conn} = Xqlite.open_in_memory()
      iex> XqliteNIF.execute_batch(conn, "CREATE TABLE t(id INTEGER PRIMARY KEY, name TEXT); INSERT INTO t(name) VALUES ('a'), ('b');")
      :ok
      iex> {:ok, report} = Xqlite.explain_analyze(conn, "SELECT name FROM t WHERE name = ?", ["b"])
      iex> match?(%Xqlite.ExplainAnalyze{}, report)
      true
  """
  @spec explain_analyze(conn(), String.t(), list() | keyword()) ::
          {:ok, Xqlite.ExplainAnalyze.t()} | error()
  @spec explain_analyze(conn(), String.t(), list() | keyword() | nil, keyword()) ::
          {:ok, Xqlite.ExplainAnalyze.t()} | error()
  def explain_analyze(conn, sql, params \\ [], opts \\ []) do
    case type_extensions(opts) do
      {:ok, extensions} -> explain_analyze_span(conn, sql, params, extensions)
      {:error, _reason} = error -> error
    end
  end

  defp explain_analyze_span(conn, sql, params, extensions) do
    start_md = %{conn: conn, sql: sql, params_count: params_count(params)}

    span_with_stop_metadata [:xqlite, :explain_analyze], start_md do
      case Xqlite.TypeExtension.encode_params_checked(params, extensions) do
        {:ok, bound_params} ->
          run_explain_analyze(conn, sql, bound_params, start_md)

        {:error, reason} ->
          {{:error, reason}, explain_analyze_error_metadata(start_md, reason)}
      end
    end
  end

  defp run_explain_analyze(conn, sql, bound_params, start_md) do
    case retry_busy(conn, fn -> XqliteNIF.explain_analyze(conn, sql, bound_params) end) do
      {:ok, map} ->
        report = Xqlite.ExplainAnalyze.from_map(map)

        {{:ok, report},
         Map.merge(start_md, %{
           result_class: :ok,
           error_reason: nil,
           wall_time_ns: report.wall_time_ns,
           rows_produced: report.rows_produced,
           scan_count: length(report.scans)
         })}

      {:error, reason} = err ->
        {err, explain_analyze_error_metadata(start_md, reason)}
    end
  end

  defp explain_analyze_error_metadata(start_md, reason) do
    Map.merge(start_md, %{
      result_class: :error,
      error_reason: reason,
      wall_time_ns: nil,
      rows_produced: nil,
      scan_count: nil
    })
  end

  @doc """
  Creates a stream that executes a query and emits rows as string-keyed maps.

  This provides a high-level, idiomatic Elixir `Stream` for processing large
  result sets without loading them all into memory at once. Rows are fetched
  from the database in batches as the stream is consumed.

  ## Options

    * `:batch_size` (integer, default: `#{Xqlite.StreamResourceCallbacks.default_batch_size()}`) - The maximum number of rows
      to fetch from the database in a single batch. It has to be an integer
      from 1 up to 9223372036854775807, which is all the fetch function reads;
      anything else returns `{:error, {:invalid_batch_size, %{provided: _,
      minimum: 1}}}` at stream open rather than failing on the first batch.
    * `:type_extensions` (list of modules, default: `[]`) - A list of modules
      implementing the `Xqlite.TypeExtension` behaviour. Parameters are encoded
      before binding, and result values are decoded as rows are fetched.
      Extensions are applied in list order; the first match wins. A parameter
      an extension rejects returns `{:error, {:type_extension_refused, _}}` at
      stream open, before any statement is prepared, as described in
      `query/4`; a stored value one rejects on decode is a mid-fetch error,
      surfaced per `:on_error`. The option itself must be a proper list, or `nil` for none,
      and every element must be an extension module: an atom naming a module
      that declares `@behaviour Xqlite.TypeExtension` and exports both
      `encode/1` and `decode/1`. Checking an element loads the module if
      nothing has loaded it yet, so the first such call reads its `.beam`;
      inside a release booted in embedded mode only a module that shipped
      with the release can be loaded, and every other atom is rejected. Both
      callbacks are checked on every call, so a module recompiled without
      one, or unloaded and no longer loadable, is rejected from then on, and
      one recompiled whole passes again. The behaviour declaration is read
      once per node and remembered, so a module recompiled with both
      callbacks and no declaration keeps passing. A module that was rejected
      is remembered as nothing and asked again on the next call. Anything
      else returns
      `{:error, {:invalid_type_extensions, rejection}}` before the stream is
      opened, the rejection naming what stopped the walk and, for an element
      that is no extension module, its one-based position.
    * `:on_error` (`:raise` | `:halt` | `:emit_error`, default: `:raise`) -
      How a mid-fetch error (e.g. an invalid-UTF-8 TEXT value) is surfaced.
      Every row read before the failing one is delivered first, whatever
      the mode and whatever the batch size; only the rows from the failing
      one on are never read. A cancellation is the one exception: it
      discards the rows read in the batch it lands in (see `:cancel_tokens`
      below). The stream's element shape FOLLOWS the mode:
        * `:raise` (default) - happy path yields raw row maps; a mid-fetch
          error raises `Xqlite.StreamError`, whose `:reason` field holds the
          structured error term, after the rows read before it. A failed
          read can never masquerade as a completed stream.
        * `:halt` - happy path yields raw row maps; a mid-fetch error is
          logged and the stream stops after the rows read before it. LOSSY:
          the rows from the failure on are missing and the consumer receives
          no error signal.
        * `:emit_error` - yields a uniformly tagged stream: `{:ok, row}` for
          each row, followed by a terminal `{:error, reason}` on failure.
      An unsupported value returns `{:error, {:invalid_on_error, value}}` at
      stream open.
    * `:cancel_tokens` (a token, a list of them or `nil` for none, default: `[]`) - Tokens
      from `create_cancel_token/0`, handed to *every* fetch this stream
      makes. A signal from any one of them takes effect when SQLite next
      checks the token while the statement still runs (see
      `create_cancel_token/0`): that fetch ends with
      `{:error, :operation_cancelled}` and the stream closes; that error
      then follows the `:on_error` mode above, like any other fetch error.
      Rows already read in the same batch are discarded with it, and over a
      `RETURNING` write the cancel rolls back the changes that rows of
      earlier fetches described. A statement that reaches its end before
      that check ends the stream with no error, and a `RETURNING` write
      then stays (see the `RETURNING` paragraph below). Tokens are
      single-use, so a token you have already signalled kills the next
      stream you hand it to on its first fetch — create a fresh one per
      stream. Any value that is not a live token, or a list holding one,
      returns `{:error, {:invalid_cancel_tokens, rejection}}` at stream open,
      the rejection naming the one-based position of the element that is no
      token and the kind of term it is — a plain `make_ref/0` included,
      which the NIF tells apart from a token where Elixir cannot.

  ## Examples

      iex> {:ok, conn} = Xqlite.open_in_memory()
      iex> XqliteNIF.execute_batch(conn, "CREATE TABLE users(id, name); INSERT INTO users VALUES (1, 'Alice'), (2, 'Bob');")
      :ok
      iex> Xqlite.stream(conn, "SELECT id, name FROM users;") |> Enum.to_list()
      [%{"id" => 1, "name" => "Alice"}, %{"id" => 2, "name" => "Bob"}]

  Because each row is a map keyed by column name, the statement's column
  names must all be different: a map cannot hold two entries under one key,
  so a statement naming two columns the same is
  `{:error, {:duplicate_column_name, name}}` at stream open, `name` being the
  first name that repeats in SQLite's own order. A join of two tables that
  share a column is the usual case — `SELECT a.v, b.v` names both columns
  `"v"` — and giving each column an alias (`SELECT a.v AS x, b.v AS y`) makes
  it streamable. SQLite names a column that has no name of its own after the
  text that produced it, so `SELECT 1, 1` and `SELECT ?, ?` repeat too.
  `query/4` and the raw stream functions answer lists and take any names.

  The names are read at open: one that is not UTF-8 answers
  `{:error, {:column_name_not_utf8, %{column: index, name: bytes}}}` there,
  before the check for repeats. A schema change between the open and the
  first fetch, by any connection, the stream's own included, makes that fetch
  answer `{:columns_changed, %{expected: names, live: names}}` through
  `:on_error` when the names differ, or `{:column_name_not_utf8, _}` when a
  new name is not UTF-8, never a row under the wrong names; a write in the
  statement has run by then and, in autocommit mode, is committed: the error does not undo it.

  Returns an `Enumerable.t()` on success or `{:error, reason}` on setup failure.
  Callers must pattern-match the result before piping — this is intentional,
  as returning a stream that silently errors on first consume would hide
  setup failures (e.g., invalid SQL, closed connection).

  The Enumerable runs once, because this call opens the statement. A second
  enumeration, after the first or while it still runs (as in
  `Stream.zip(s, Stream.drop(s, 1))`), fetches nothing and answers
  `:stream_consumed` through `:on_error`: `:raise` raises
  `Xqlite.StreamError` with it, `:emit_error` yields only
  `{:error, :stream_consumed}` and `:halt` logs it and yields nothing. Call
  `stream/4` again to read the rows again. A later enumeration that stops
  before it reads anything, in the process running the first one, closes the
  first one too: `Stream.zip/2` does this when it cleans up after a raise, and
  so does `Stream.zip([], stream)` inside the first pass. The first pass then
  hands out the rows of the batch it holds, and its next fetch answers
  `:stream_consumed` through `:on_error`, even when no row was left to read.

  SQLite makes every change of a `RETURNING` write at the statement's first
  step, before the first row comes back. So a stream over such a write keeps
  the whole write when it ends before its last row: a consumer that stops
  early (`Enum.take/2`), and a fetch that ends on an error — a value that is
  not valid UTF-8, a value an extension rejects on decode — in every
  `:on_error` mode. In autocommit mode the write is committed then, unless the
  commit fails, which rolls it back: a fetch that ended on an error answers the
  commit's error through `:on_error`, and when the consumer stopped early the
  close logs it and puts it in the `:close_error` field of the
  `[:xqlite, :stream, :close]` event. Inside a
  transaction it stays pending, and `rollback/1` undoes it. A cancel rolls
  the write back, but only when SQLite checks the token before the
  statement finishes, as `:cancel_tokens` above says. The steps after the
  first only hand out rows SQLite already holds, so the statement can
  finish first: with the token signalled once the first row came back, the
  stream over a one-row write, or over a two-row write read in one batch,
  ends with no error, and the write stays, committed or pending as above. A lock waits as in
  `query/4` until a row came back; after that a busy commit answers `retry: :none` (`:on_error`).

  Parameters follow `query/4`'s rule. A plain list is positional (`?1`,
  `?2`, …) and its length must be the statement's own parameter count;
  anything else is `{:error, {:invalid_parameter_count, %{expected: _,
  provided: _}}}` at stream open, before a value is bound. `[]` and `nil`
  count as zero parameters, so they pass only on a statement that takes
  none. A keyword list is named and must name every parameter of the
  statement exactly once — see `query/4` for the three rejections, the 2 048 cap and for how
  a key names a parameter. Every one of them comes at stream open too.

  The SQL must hold exactly one statement, the same rule `prepare/2` and
  `query/3` apply: SQL holding no statement at all — empty, whitespace or
  comments — is `{:error, :no_statement}` rather than a stream with
  no rows, and a second statement after the first is
  `{:error, :multiple_statements}` rather than a stream over the first one.
  A trailing comment, extra semicolons and whitespace are accepted.

  Errors that occur *during* stream consumption (e.g. an invalid-UTF-8 value,
  or the connection being lost mid-stream) are surfaced according to the
  `:on_error` option above — by default they raise `Xqlite.StreamError`.
  """
  @spec stream(conn(), String.t(), list() | keyword(), keyword()) ::
          Enumerable.t() | error()
  def stream(conn, sql, params \\ [], opts \\ []) do
    case type_extensions(opts, [:batch_size, :cancel_tokens, :on_error, :type_extensions]) do
      {:ok, extensions} -> stream_span(conn, sql, params, extensions, opts)
      {:error, _reason} = error -> error
    end
  end

  defp stream_span(conn, sql, params, extensions, opts) do
    batch_size =
      Keyword.get(opts, :batch_size, Xqlite.StreamResourceCallbacks.default_batch_size())

    cancel_tokens =
      opts
      |> Keyword.get(:cancel_tokens, [])
      |> List.wrap()

    start_md = %{
      conn: conn,
      sql: sql,
      batch_size: batch_size,
      type_extensions_count: length(extensions),
      cancellable?: cancel_tokens != []
    }

    # The walked list goes back into the options, so the fetch path decodes
    # rows through the same one — `nil` included, which means none.
    walked_opts = Keyword.put(opts, :type_extensions, extensions)

    span_with_stop_metadata [:xqlite, :stream, :open], start_md do
      case Xqlite.TypeExtension.encode_params_checked(params, extensions) do
        {:ok, encoded_params} -> open_stream(conn, sql, encoded_params, walked_opts, start_md)
        {:error, reason} -> {{:error, reason}, stream_error_metadata(start_md, reason)}
      end
    end
  end

  defp open_stream(conn, sql, encoded_params, opts, start_md) do
    start_fun = &Xqlite.StreamResourceCallbacks.start_fun/1
    claim_fun = &Xqlite.StreamResourceCallbacks.claim/1
    next_fun = &Xqlite.StreamResourceCallbacks.next_fun/1
    after_fun = &Xqlite.StreamResourceCallbacks.after_fun/1

    case start_fun.({conn, sql, encoded_params, opts}) do
      {:ok, acc} ->
        {Stream.resource(fn -> claim_fun.(acc) end, next_fun, after_fun),
         Map.merge(start_md, %{result_class: :ok, error_reason: nil})}

      {:error, reason} = error ->
        {error, stream_error_metadata(start_md, reason)}
    end
  end

  defp stream_error_metadata(start_md, reason) do
    Map.merge(start_md, %{result_class: :error, error_reason: reason})
  end

  @doc """
  Prepares a manually managed statement.

  The lifecycle is `prepare/2` → (`bind/2` → `step/1` / `multi_step/2` →
  `reset/1`)* → `finalize/1`. Preparing once and rebinding in a loop skips
  SQL parsing/planning on every iteration — the reason prepared statements
  exist. For one-shot calls, `query/3` and `execute/3` remain simpler.

  Exactly ONE statement is compiled: SQL holding no statement at all
  returns `{:error, :no_statement}` and a second statement
  after the first returns `{:error, :multiple_statements}` — nothing is
  silently dropped. Text after the first statement counts as a second
  statement when it holds anything but whitespace, comments and semicolons,
  and is never compiled, so a trailing comment, extra
  semicolons and whitespace are accepted. A syntax error returns
  `{:error, {:sql_input_error, %{sql: _, offset: _, code: _, message: _}}}`,
  carrying the byte offset SQLite reports — the same shape `query/3`
  returns for the same SQL. SQL that ends before its statement does, such as `SELECT 1 +`,
  returns `{:error, {:sqlite_failure, %{code: 1, extended_code: 1, message: "incomplete input"}}}`:
  SQLite gives no offset.

  A result column name that is not UTF-8 answers
  `{:error, {:column_name_not_utf8, %{column: index, name: bytes}}}` and
  leaves nothing prepared; see `query/4`.

  Closing the connection finalizes any statement still outstanding on it, so
  the SQLite handle is freed either way; an abandoned statement is finalized
  after garbage collection, by xqlite's release thread, or before the call that
  holds the connection returns. After an explicit `Xqlite.close/1` every operation
  on such a statement returns `{:error, :connection_closed}` and
  `finalize/1` returns `:ok`.

  `step/1` is not cancellable; `multi_step/3` is, through its
  `:cancel_tokens` option, as are `query/4` and `stream/4` for one-shot SQL
  and a stream. No telemetry is emitted for statement-lifecycle operations.

  ## Examples

      iex> {:ok, conn} = Xqlite.open_in_memory()
      iex> {:ok, 0} = XqliteNIF.execute(conn, "CREATE TABLE pairs (a INTEGER, b TEXT)", [])
      iex> {:ok, stmt} = Xqlite.prepare(conn, "INSERT INTO pairs (a, b) VALUES (?1, ?2)")
      iex> for {a, b} <- [{1, "one"}, {2, "two"}] do
      ...>   :ok = Xqlite.bind(stmt, [a, b])
      ...>   :done = Xqlite.step(stmt)
      ...>   :ok = Xqlite.reset(stmt)
      ...> end
      [:ok, :ok]
      iex> Xqlite.finalize(stmt)
      :ok
      iex> {:ok, query} = Xqlite.prepare(conn, "SELECT a, b FROM pairs ORDER BY a")
      iex> Xqlite.step(query)
      {:row, [1, "one"]}
      iex> Xqlite.multi_step(query, 10)
      {:ok, %{rows: [[2, "two"]], done: true}}
      iex> Xqlite.column_names(query)
      {:ok, ["a", "b"]}
      iex> Xqlite.finalize(query)
      :ok
  """
  @spec prepare(conn(), String.t()) :: {:ok, stmt()} | error()
  def prepare(conn, sql) when is_binary(sql) do
    retry_busy(conn, fn -> XqliteNIF.stmt_prepare(conn, sql) end)
  end

  @doc """
  Binds parameters to a prepared statement.

  Accepts a plain list for positional placeholders (`?1`, `?2`, …; the
  count must match, otherwise `{:error, {:invalid_parameter_count,
  %{provided: _, expected: _}}}`) or a keyword list for named placeholders.
  An empty list counts as zero parameters, so it is rejected by a statement
  that takes any. A keyword list must name every parameter of the statement
  exactly once — see `query/4` for the three rejections, the 2 048 cap and for how a key names
  a parameter — so one call hands over one complete list; two partial binds
  in a row no longer add up. A statement that takes parameters and is mid-run
  (see `clear_bindings/1`) answers `{:error, :statement_mid_run}` before the
  list is read and keeps its values: call `reset/1` first. Once the run is
  over the bind resets the statement itself, so the next step reruns it with
  the new values.

  A term that is no list at all answers
  `{:error, {:expected_list, %{reason: :not_a_list, value_type: kind}}}`, and
  a list whose tail is not `[]` the same tag with `:improper_tail`. `nil`
  means no parameters here as it does at every other function that takes parameters, so a
  statement that takes one rejects it as a count mismatch.

  A binary value is stored as `TEXT` when its bytes are valid UTF-8 and as a
  `BLOB` otherwise. Pass `%Xqlite.Blob{bytes: bytes}` in either form — a
  positional element or a keyword pair's value — to store a `BLOB` whatever
  the bytes are.

  ## Options

    * `:type_extensions` — a list of `Xqlite.TypeExtension` modules;
      parameters are encoded through the chain before binding, as in
      `query/4`, and a parameter an extension rejects returns
      `{:error, {:type_extension_refused, _}}`. Default: `[]`. The rows
      `step/1` and `multi_step/2` return are never decoded — run them
      through `Xqlite.TypeExtension.decode_rows/2` yourself, which answers
      `{:ok, rows}`, if you want the decoded form.
      The option itself must be a proper list of extension modules, or `nil`
      for none; anything else returns
      `{:error, {:invalid_type_extensions, rejection}}` before anything
      runs, as in `stream/4`.
  """
  @spec bind(stmt(), list() | keyword()) :: :ok | error()
  @spec bind(stmt(), list() | keyword(), keyword()) :: :ok | error()
  def bind(stmt, params, opts \\ []) do
    case type_extensions(opts) do
      {:ok, extensions} -> encode_and_bind(stmt, params, extensions)
      {:error, _reason} = error -> error
    end
  end

  defp encode_and_bind(stmt, params, extensions) do
    case Xqlite.TypeExtension.encode_params_checked(params, extensions) do
      {:ok, bound_params} -> XqliteNIF.stmt_bind(stmt, bound_params)
      {:error, _reason} = err -> err
    end
  end

  @doc """
  Advances a prepared statement one row.

  Returns `{:row, values}`, `:done` when exhausted, or `{:error, reason}`.
  Stepping past `:done` without a `reset/1` returns whatever SQLite reports
  for the re-step (a fresh automatic rerun on modern SQLite).

  A value SQLite hands back that cannot be read — a TEXT column holding
  bytes that are not valid UTF-8 — is reported as
  `{:error, {:utf8_error, %{column: column, message: message}}}` for a row SQLite has already
  stepped past, so that row is never delivered. `step/1` reports it at once;
  `multi_step/2` and its `:cancel_tokens` form deliver the rows they read
  before it in the same batch first, with `done: false`, and hold the error
  back. The next call that reads a row answers it — `step/1`,
  `multi_step/2` or its `:cancel_tokens` form, whichever the caller
  uses — and every function then carries on at the row after the bad one:
  `:done`, or `done: true` with no rows, when the bad row was the last.
  `reset/1` drops a held-back error, a reset run being a new run, and
  `finalize/1` drops it and answers its own result; a caller that finalizes
  after `done: false` chose to stop, and that is the one way a held-back
  error is never seen. A stream (`stream/4`) delivers the rows before the
  bad one, reports the error on the next fetch, and is finished after that.

  A `sqlite3_step` that fails outright is a different thing: a locked
  database, an I/O error, a runtime error in the SQL such as
  `abs(-9223372036854775808)` (`{:error, {:sqlite_failure, %{code: 1, extended_code: 1,
  message: "integer overflow"}}}`), or a trigger's `RAISE` (`{:error, {:constraint_violation,
  %{kind: :constraint_trigger, …}}}`). No row was stepped past, so nothing is held back:
  the error is answered at once and `multi_step/2` discards the rows of the batch it
  lands in, exactly as a cancellation does. A result set that fails part-way
  therefore hands back no rows at all through `multi_step/2`, while `step/1`
  and `stream/4` deliver the rows read before the failure. The statement is
  left where SQLite left it and the run is over: the next step is SQLite's
  own rerun from the top, which meets the same failure, and `reset/1`
  changes nothing. What that rerun answers depends on the failure — the
  `abs()` overflow hands back the rows before the bad one and then the error
  again, a trigger's `RAISE` answers the error and never a row — so a caller
  stops on such an error rather than stepping on. A step that meets another connection's lock
  before the run handed back a row is reset, its bindings kept, and waits as in `query/4`; once
  a write handed back rows, a busy commit at its end rolls it back: `retry: :none`, at once.

  A statement that takes parameters is rejected until something sets them:
  before a successful `bind/3` the answer is
  `{:error, {:parameters_unbound, %{expected: n}}}`, `n` being the number of
  parameters the statement takes. A bind the library rejected binds nothing at
  all, so it leaves that answer as it found it and an earlier successful bind
  stays in force; a bind SQLite itself rejected after it had taken values is
  the other way round, and leaves the statement unrunnable until a bind
  succeeds or `clear_bindings/1` runs. SQLite's own rule is the opposite — it
  reads an unbound parameter as NULL and runs — so `clear_bindings/1` is how
  a caller asks for that on purpose. `reset/1` keeps the bindings, so a
  statement stays runnable across one.

  The values come back exactly as SQLite stored them: no type extension
  runs on them, whatever `bind/3` was given. Pass them through
  `Xqlite.TypeExtension.decode_rows/2`, which answers `{:ok, rows}`, for the
  decoded form.
  """
  @spec step(stmt()) :: {:row, [sqlite_value()]} | :done | error()
  def step(stmt), do: retry_busy(stmt, fn -> XqliteNIF.stmt_step(stmt) end)

  @doc """
  Advances a prepared statement up to `batch_size` rows.

  Returns `{:ok, %{rows: rows, done: done?}}` — `done: true` means the
  statement exhausted within this batch (fewer than `batch_size` rows may
  be returned in that case) — or `{:error, reason}`.

  Calling again after `done: true` without a `reset/1` RERUNS the query
  from the top (v2-prepared statements auto-reset when stepped past done —
  SQLite semantics, same as `step/1`).

  `batch_size` is a guarded argument here, so a term that is no integer
  raises `FunctionClauseError` and one outside SQLite's signed 64-bit range
  raises `ArgumentError` from the NIF — the documented kinds for a wrong
  argument at a guarded `Xqlite` function. `stream/4` answers a structured
  `{:error, {:invalid_batch_size, _}}` for the same values, because there
  the number is an option rather than an argument.

  A value SQLite hands back that cannot be read — a TEXT column holding
  bytes that are not valid UTF-8 — is reported as
  `{:error, {:utf8_error, %{column: column, message: message}}}` for a row SQLite has already
  stepped past, so that row is never delivered. `step/1` reports it at once;
  `multi_step/2` and its `:cancel_tokens` form deliver the rows they read
  before it in the same batch first, with `done: false`, and hold the error
  back. The next call that reads a row answers it — `step/1`,
  `multi_step/2` or its `:cancel_tokens` form, whichever the caller
  uses — and every function then carries on at the row after the bad one:
  `:done`, or `done: true` with no rows, when the bad row was the last.
  `reset/1` drops a held-back error, a reset run being a new run, and
  `finalize/1` drops it and answers its own result; a caller that finalizes
  after `done: false` chose to stop, and that is the one way a held-back
  error is never seen. A stream (`stream/4`) delivers the rows before the
  bad one, reports the error on the next fetch, and is finished after that.

  A `sqlite3_step` that fails outright is a different thing: a locked
  database, an I/O error, a runtime error in the SQL such as
  `abs(-9223372036854775808)` (`{:error, {:sqlite_failure, %{code: 1, extended_code: 1,
  message: "integer overflow"}}}`), or a trigger's `RAISE` (`{:error, {:constraint_violation,
  %{kind: :constraint_trigger, …}}}`). No row was stepped past, so nothing is held back:
  the error is answered at once and `multi_step/2` discards the rows of the batch it
  lands in, exactly as a cancellation does. A result set that fails part-way
  therefore hands back no rows at all through `multi_step/2`, while `step/1`
  and `stream/4` deliver the rows read before the failure. The statement is
  left where SQLite left it and the run is over: the next step is SQLite's
  own rerun from the top, which meets the same failure, and `reset/1`
  changes nothing. What that rerun answers depends on the failure — the
  `abs()` overflow hands back the rows before the bad one and then the error
  again, a trigger's `RAISE` answers the error and never a row — so a caller
  stops on such an error rather than stepping on. A lock is met as in `step/1`.

  A statement that takes parameters is rejected until something sets them:
  before a successful `bind/3` the answer is
  `{:error, {:parameters_unbound, %{expected: n}}}`, `n` being the number of
  parameters the statement takes. A bind the library rejected binds nothing at
  all, so it leaves that answer as it found it and an earlier successful bind
  stays in force; a bind SQLite itself rejected after it had taken values is
  the other way round, and leaves the statement unrunnable until a bind
  succeeds or `clear_bindings/1` runs. SQLite's own rule is the opposite — it
  reads an unbound parameter as NULL and runs — so `clear_bindings/1` is how
  a caller asks for that on purpose. `reset/1` keeps the bindings, so a
  statement stays runnable across one.

  The rows come back exactly as SQLite stored them: no type extension runs
  on them. Pass them through `Xqlite.TypeExtension.decode_rows/2`, which
  answers `{:ok, rows}`, for the decoded form.

  ## Options

    * `:cancel_tokens` — as in `query/4`. After a cancellation, `reset/1` the
      statement before stepping it again; a cancellation discards the rows
      its batch had already read, as any failed step does.
  """
  @spec multi_step(stmt(), pos_integer(), keyword()) ::
          {:ok, %{rows: [[sqlite_value()]], done: boolean()}} | error()
  def multi_step(stmt, batch_size, opts \\ []) when is_integer(batch_size) do
    with :ok <- judge_options(opts, [:cancel_tokens]),
         tokens = Keyword.get(opts, :cancel_tokens, []),
         :ok <- validate_cancel_tokens(tokens) do
      tokens = List.wrap(tokens)
      step = fn -> XqliteNIF.stmt_multi_step_cancellable(stmt, batch_size, tokens) end
      retry_busy(stmt, step, cancel_tokens: tokens)
    end
  end

  @doc """
  Resets a prepared statement so it can be stepped from the start again.

  Bindings are preserved (SQLite semantics); use `clear_bindings/1` to drop
  them to NULL. Answers `:ok`, except when the reset ends a write a step left
  holding a row: in autocommit mode the write commits here, and a commit that
  fails answers the error a step to the end would have answered, the write
  rolled back. The statement is reset either way.

  An unreadable-value error a batch held back is dropped here: the run it
  belonged to is over. After a step that failed outright a reset changes
  nothing: the statement was already back at the top.
  """
  @spec reset(stmt()) :: :ok | error()
  def reset(stmt), do: XqliteNIF.stmt_reset(stmt)

  @doc """
  Clears all parameter bindings on a prepared statement back to NULL.

  A statement that takes parameters and is mid-run — a step has answered a
  row, and neither `:done`, another failure nor a
  `reset/1` has followed — is rejected with
  `{:error, :statement_mid_run}`, and keeps the values it was bound. SQLite
  itself allows the call there and would release the values in place, which
  leaves every row still to come reading NULL. Call `reset/1` first.

  A statement that takes no parameters has nothing to release and answers
  `:ok` wherever it is, as `bind(stmt, [])` on it does.

  Once the run is over a clear is allowed, as a bind is, and the next step
  reruns the statement from the top with NULL in every parameter.
  """
  @spec clear_bindings(stmt()) :: :ok | error()
  def clear_bindings(stmt), do: XqliteNIF.stmt_clear_bindings(stmt)

  @doc """
  Returns the result column names of a prepared statement.

  A live statement answers the names SQLite holds now: after a schema change
  they stay the prepare-time names until the next step re-prepares the
  statement (a `SELECT *` then gains a new column), and are the new ones from
  then on; finalized statements answer with the prepare-time snapshot. A
  live name that is not UTF-8, which such a re-prepare can bring in, answers
  `{:error, {:column_name_not_utf8, %{column: index, name: bytes}}}` on every
  call while the statement stays usable; the snapshot was read at prepare
  and is always UTF-8.
  """
  @spec column_names(stmt()) :: {:ok, [String.t()]} | error()
  def column_names(stmt), do: XqliteNIF.stmt_column_names(stmt)

  @doc """
  Finalizes a prepared statement, releasing its SQLite resources.

  Idempotent — repeated finalization returns `:ok`. Prefer explicit
  finalization over relying on garbage collection, and finalize before
  closing the owning connection (see `prepare/2`).

  Finalizing a write a step left holding a row ends its run here: in autocommit
  mode it commits here, and a commit that fails answers the error a step to the
  end would have answered, the write rolled back. The statement is finalized
  either way; any other answers `:ok`.

  An unreadable-value error a batch held back is dropped with the statement:
  this answers the end of the run, never a leftover value error.
  """
  @spec finalize(stmt()) :: :ok | error()
  def finalize(stmt), do: XqliteNIF.stmt_finalize(stmt)

  @doc """
  Serializes a database to a contiguous binary.

  Returns a binary snapshot of the entire database — an atomic, point-in-time
  copy of every page the connection reads, taken inside one read transaction:
  a WAL database's image holds what its WAL file holds. While the connection holds a write
  transaction on `db_name`, one it began or a write still running in autocommit mode, the
  call answers `{:error, :transaction_in_progress}` and copies nothing: such a transaction
  can already have written uncommitted pages into the memory a loaded database is copied
  from. Inside a read transaction the image is that transaction's snapshot.

  `db_name` identifies which attached database to serialize. Defaults to
  `"main"`. Use `"temp"` for the temp database or the name of an attached
  database.

  An empty database answers an image too: SQLite writes its
  first page in a write transaction over every attached database. Where that
  write cannot happen, the answer is `{:error, :no_pages}`: a zero-byte file
  opened read-only, a `:transaction` deny, or a write lock another connection
  holds on any attached database, after twice the busy timeout. The unused
  temp database, and an empty one attached through SQLite's `memdb` VFS,
  answer `{:error, :no_pages}` and write nothing. A `:pragma` deny does not
  stop the call: the `PRAGMA page_count` it runs is its own.

  `{:error, {:sqlite_failure, %{code: 7, extended_code: 7, message: _}}}`, SQLite's code for
  running out of memory, is the answer whenever SQLite gives neither an image nor an error
  code for a database that has pages: memory ran out, or SQLite could not read one of the pages.
  """
  @spec serialize(conn(), String.t()) :: {:ok, binary()} | error()
  def serialize(conn, db_name \\ "main") when is_binary(db_name) do
    start_md = %{conn: conn, db_name: db_name}

    span_with_stop_metadata [:xqlite, :serialize], start_md do
      case retry_busy(conn, fn -> XqliteNIF.serialize(conn, db_name) end) do
        {:ok, bin} = ok ->
          {ok,
           Map.merge(start_md, %{
             result_class: :ok,
             error_reason: nil,
             byte_size: byte_size(bin)
           })}

        {:error, reason} = err ->
          {err,
           Map.merge(start_md, %{
             result_class: :error,
             error_reason: reason,
             byte_size: nil
           })}
      end
    end
  end

  @doc """
  Deserializes a binary into a database, replacing its current contents.

  The binary is a database image: what `serialize/2` returns. A database
  file's bytes are one only while no connection has the database open and no
  `-wal` or `-journal` file lies beside it: a copy read beside a writer can
  hold a state no commit produced, and loading does not catch it. The
  connection then works on the image in memory, in rollback-journal mode: a
  WAL image loads with header bytes 18 and 19 set from 2 to 1 in the
  library's copy, as SQLite documents, since memory holds no WAL file.

  The image is judged after the connection and `db_name`, before anything is
  replaced; a rejected one returns `{:error, {:invalid_image, %{reason: reason,
  code: code}}}`. `:not_a_database` (code 26): the bytes lack SQLite's 16-byte
  header, the empty binary included. `:malformed` (a corrupt image) or
  `:not_a_database`, with SQLite's code: a scratch in-memory connection, which
  costs a second copy of the image, cannot read its header and schema (running
  out of memory there returns that error). `:read_only_image` (code 8):
  `:read_only` is `false` and header byte 18, the write version, is above 2,
  so SQLite would open the image read-only. `:encoding_mismatch` (code 1): an
  attached database takes only the connection's text encoding, and `"main"` only
  UTF-8 on a UTF-8 connection: load a UTF-16 image into an attached database of a
  connection with the same encoding, or open its file directly. The scratch
  read judges the header and the schema only: an image damaged past them
  loads, then reads fewer rows than it holds or fails at the damaged pages;
  `PRAGMA quick_check` judges the rest.

  Statements and streams prepared before a load run against the loaded database:
  SQLite prepares each again at its next step. The load drops every cached
  schema of the connection, and the next statement that needs one reads it
  again, so a TEMP trigger on a table of the target fires on the
  loaded table, and one whose table the image lacks stays idle until a load
  brings that table back; `PRAGMA writable_schema` is off afterwards. A running
  statement may read a table definition on every row, so a statement or
  stream still running on any database, or a blob open on one, makes the load
  answer `{:error, :statement_mid_run}` and replace nothing.

  `db_name` identifies which attached database to replace (default `"main"`).
  SQLite cannot load an image into `"temp"`: that name, in any ASCII case,
  returns `{:error, {:invalid_db_name, db_name}}` before the image is judged.
  While `set_authorizer/2` denies `:attach`, a load that passes these checks answers
  `{:error, {:authorization_denied, %{code: 23, message: _}}}` and replaces nothing: SQLite prepares
  an `ATTACH` inside `sqlite3_deserialize`, and your deny list judges it.
  The `:read_only` option (default `false`) marks the deserialized image as read-only.
  Options given in `db_name`'s place load the image into `"main"`.
  """
  @spec deserialize(conn(), binary(), String.t() | keyword(), keyword()) :: :ok | error()
  def deserialize(conn, data, db_name \\ "main", opts \\ [])

  def deserialize(conn, data, opts, []) when is_list(opts),
    do: deserialize(conn, data, "main", opts)

  def deserialize(conn, data, db_name, opts) when is_binary(data) and is_binary(db_name) do
    with :ok <- judge_options(opts, [:read_only]),
         {:ok, read_only} <- option_value(opts, :read_only, false, &is_boolean/1),
         do: deserialize_span(conn, data, db_name, read_only)
  end

  defp deserialize_span(conn, data, db_name, read_only) do
    start_md = %{
      conn: conn,
      db_name: db_name,
      read_only?: read_only,
      byte_size: byte_size(data)
    }

    span_with_stop_metadata [:xqlite, :deserialize], start_md do
      case XqliteNIF.deserialize(conn, db_name, data, read_only) do
        :ok = ok ->
          {ok, Map.merge(start_md, %{result_class: :ok, error_reason: nil})}

        {:error, reason} = err ->
          {err, Map.merge(start_md, %{result_class: :error, error_reason: reason})}
      end
    end
  end

  @doc """
  Backs up a database to a file.

  Copies the named database (default `"main"`) to the file at `dest_path`. The
  destination is created or overwritten, in one step inside one read transaction of the
  source, which no other connection's commit restarts: in rollback-journal mode a commit
  waits for the whole copy, answering `{:error, {:database_busy, _}}` if its
  busy timeout ends first; in WAL mode others read and write, and the WAL grows meanwhile.

  A destination SQLite cannot open, or a name it gives no file for — `""`,
  `":memory:"` or another in-memory name — answers
  `{:error, {:cannot_open_database, %{path: dest_path, code: code, message: message}}}` and
  writes nothing. A file in WAL mode whose page size is not the source's answers
  `{:error, {:page_size_mismatch, %{source_page_size: s, destination_page_size: d}}}`: back up
  to a new file, or take that one out of WAL mode first.

  A copy that answers an error leaves an existing destination as it was and
  a new one as an empty file, which `restore/3` rejects with `:no_pages`. A
  process killed mid-copy leaves a partial file and its journal; the next
  read-write open rolls the file back, to empty for a new destination.
  """
  @spec backup(conn(), String.t(), String.t()) :: :ok | error()
  def backup(conn, dest_path, db_name \\ "main")
      when is_binary(dest_path) and is_binary(db_name) do
    start_md = %{conn: conn, db_name: db_name, dest_path: dest_path}

    span_with_stop_metadata [:xqlite, :backup], start_md do
      case retry_busy(conn, fn -> XqliteNIF.backup(conn, db_name, dest_path) end) do
        :ok = ok ->
          byte_size_after =
            case File.stat(dest_path) do
              {:ok, %File.Stat{size: s}} -> s
              _ -> nil
            end

          {ok,
           Map.merge(start_md, %{
             result_class: :ok,
             error_reason: nil,
             byte_size: byte_size_after
           })}

        {:error, reason} = err ->
          {err,
           Map.merge(start_md, %{
             result_class: :error,
             error_reason: reason,
             byte_size: nil
           })}
      end
    end
  end

  @doc """
  Restores a database from a file.

  Replaces the named database (default `"main"`) with the contents of the file
  at `src_path`. Existing data in that database is overwritten.

  The file is opened read-only and never created. A path that names no
  database file — a missing one, `""`, `":memory:"` or another in-memory
  name — answers `{:error, {:cannot_open_database, %{path: src_path, code: code,
  message: message}}}` and changes nothing. A WAL-mode source keeps the `-wal` and `-shm` files
  the read-only open creates beside it. The copy ends with SQLite dropping
  every cached schema of the connection, and a running statement may read a
  table definition on every row, so a statement or stream still running on
  any database, or a blob open on one, answers
  `{:error, :statement_mid_run}` and copies nothing. It copies in one step, as `backup/3` does.

  Over a database that cannot use WAL, a WAL-mode source becomes a rollback-journal
  database: one `deserialize/4` loaded, or one opened with `nolock=1` or through a
  VFS without shared memory. The call then holds one more copy of the source in memory.
  Over a database with content that is in memory, temporary or in WAL mode, a source of another
  page size answers `{:error, {:page_size_mismatch, %{source_page_size: s,
  destination_page_size: d}}}` and changes nothing. In memory, load the bytes of that file, once
  checkpointed, with `deserialize/4`; take a database in WAL mode out of that mode first.

  A source with no pages, such as the empty file a failed `backup/3` leaves,
  answers `{:error, :no_pages}`, and a connection `open_readonly/1` or
  `open_in_memory_readonly/1` opened answers
  `{:error, {:cannot_restore, :read_only_connection}}` on every database, temp
  included; neither changes anything.
  """
  @spec restore(conn(), String.t(), String.t()) :: :ok | error()
  def restore(conn, src_path, db_name \\ "main")
      when is_binary(src_path) and is_binary(db_name) do
    start_md = %{conn: conn, db_name: db_name, src_path: src_path}

    span_with_stop_metadata [:xqlite, :restore], start_md do
      case retry_busy(conn, fn -> XqliteNIF.restore(conn, db_name, src_path) end) do
        :ok = ok ->
          {ok, Map.merge(start_md, %{result_class: :ok, error_reason: nil})}

        {:error, reason} = err ->
          {err, Map.merge(start_md, %{result_class: :error, error_reason: reason})}
      end
    end
  end

  @doc """
  Loads a SQLite extension from the shared library at `path`.

  The `:entry_point` option names the extension's init function; leave it out
  to let SQLite auto-detect. Extension loading must be enabled first via
  `enable_load_extension/1`.
  """
  @spec load_extension(conn(), String.t(), keyword()) :: :ok | error()
  def load_extension(conn, path, opts \\ []) when is_binary(path) do
    with :ok <- judge_options(opts, [:entry_point]),
         {:ok, entry_point} <- option_value(opts, :entry_point, nil, &is_binary/1) do
      start_md = %{conn: conn, path: path, entry_point: entry_point}

      span_with_stop_metadata [:xqlite, :extension, :load], start_md do
        case XqliteNIF.load_extension(conn, path, entry_point) do
          :ok = ok ->
            {ok, Map.merge(start_md, %{result_class: :ok, error_reason: nil})}

          {:error, reason} = err ->
            {err, Map.merge(start_md, %{result_class: :error, error_reason: reason})}
        end
      end
    end
  end

  @doc """
  Enables extension loading on the connection. Wraps
  `XqliteNIF.enable_load_extension/2` and emits `[:xqlite, :extension, :enable]`
  telemetry.

  > #### Warning — enabling has no automatic undo {: .warning}
  >
  > There is no automatic disable. Once enabled, the SQL-level
  > `load_extension()` function stays callable for the rest of the
  > connection's life — including from SQL you did not write — until
  > you call `disable_load_extension/1` yourself.
  """
  @spec enable_load_extension(conn()) :: :ok | error()
  def enable_load_extension(conn) do
    case XqliteNIF.enable_load_extension(conn, true) do
      :ok = ok ->
        emit(
          [:xqlite, :extension, :enable],
          %{monotonic_time: Xqlite.Telemetry.monotonic_time()},
          %{conn: conn}
        )

        ok

      err ->
        err
    end
  end

  @doc """
  Disables extension loading on the connection, after which `load_extension/3`
  answers `{:error, :extension_loading_disabled}`. Emits
  `[:xqlite, :extension, :disable]` telemetry.
  """
  @spec disable_load_extension(conn()) :: :ok | error()
  def disable_load_extension(conn) do
    case XqliteNIF.enable_load_extension(conn, false) do
      :ok = ok ->
        emit(
          [:xqlite, :extension, :disable],
          %{monotonic_time: Xqlite.Telemetry.monotonic_time()},
          %{conn: conn}
        )

        ok

      err ->
        err
    end
  end

  @doc """
  Performs a WAL checkpoint on the connection.

  `mode` is one of `:passive` (default), `:full`, `:restart`, or `:truncate`.
  `db_name` is the attached-database name (default `"main"`).

  Returns `{:ok, %{wal_pages, checkpointed_pages, busy}}` on success. A
  database that is not in WAL mode as this connection sees it returns
  `{:error, :not_in_wal_mode}`, and so does a WAL database this connection
  has not read yet. `:full`, `:restart` and `:truncate` run again while the answer says
  `busy: true`, as the busy settings say; `:passive` never waits: a lock answers busy at once.

  Any other `mode` returns `{:error, {:invalid_checkpoint_mode, mode}}` and a
  `db_name` that is not a string `{:error, {:invalid_db_name, db_name}}`; a
  name that is not attached `{:error, {:no_such_database, name}}`, and `""`,
  which SQLite reads as every database, `{:error, {:invalid_db_name, ""}}`.
  """
  @spec wal_checkpoint(conn(), term(), term()) :: {:ok, map()} | error()
  def wal_checkpoint(conn, mode \\ :passive, db_name \\ "main")

  def wal_checkpoint(conn, mode, db_name)
      when mode in [:passive, :full, :restart, :truncate] and is_binary(db_name) do
    start_md = %{conn: conn, mode: mode, db_name: db_name}

    checkpoint = fn -> XqliteNIF.wal_checkpoint(conn, mode, db_name) end

    span_with_stop_metadata [:xqlite, :wal_checkpoint], start_md do
      case if(mode == :passive, do: checkpoint.(), else: retry_busy(conn, checkpoint)) do
        {:ok, result} = ok ->
          {ok,
           Map.merge(start_md, %{
             result_class: :ok,
             error_reason: nil,
             wal_pages: result.wal_pages,
             checkpointed_pages: result.checkpointed_pages,
             busy?: result.busy
           })}

        {:error, reason} = err ->
          {err, Map.merge(start_md, %{result_class: :error, error_reason: reason})}
      end
    end
  end

  def wal_checkpoint(_conn, mode, _db_name)
      when mode not in [:passive, :full, :restart, :truncate] do
    {:error, {:invalid_checkpoint_mode, mode}}
  end

  def wal_checkpoint(_conn, _mode, db_name), do: {:error, {:invalid_db_name, db_name}}

  @doc """
  Runs `PRAGMA optimize`, which lets SQLite analyze the tables whose statistics the planner
  would use, in attached databases too, answering `:ok`; `query/4` runs it with a mask. A
  `:pragma` deny answers `{:error, {:authorization_denied, %{code: 23, message: message}}}`.
  So does a deny of `:transaction` where the call takes the write lock (below) and, when SQLite
  finds a table to analyze, of an action its `ANALYZE` needs: `:analyze`, `:read`, `:select`;
  `:insert`, `:update`, `:create_table` while the database has no `sqlite_stat1` table; `:delete`
  once it has one. A `:function` deny then answers
  `{:error, {:sqlite_failure, %{code: 1, extended_code: 1, message: message}}}`.

  In autocommit, on a connection that can write, it takes the write lock of every attached
  database first, not only main's (a file attached with `mode=ro` gets only a read lock), even
  with nothing to analyze, and rolls back on any
  failure: a lock another connection holds waits as `put_busy_timeout/2` or the busy policy
  says, observers hear it, then it answers `{:error, {:database_busy, _}}`;
  a statement, stream or blob of the connection mid-run answers `{:error, :statement_mid_run}`.
  A database `deserialize/4` loaded with `read_only: true` counts as writable, since SQLite's
  `sqlite3_db_readonly` answers 0 for it: the call takes that path there, answering
  `{:error, {:read_only_database, %{code: 8, message: _}}}` when SQLite refuses the write and
  `{:error, :statement_mid_run}` beside a running statement. Inside a transaction you opened,
  and on a read-only connection or one with `query_only` on, it runs the PRAGMA alone; open
  the transaction with `begin(conn, :immediate)` to take the lock first. On a connection that
  cannot write, the PRAGMA answers `{:error, {:read_only_database, %{code: 8, message: _}}}`
  while SQLite finds a table to analyze, and `:ok` once none is left.
  """
  @spec optimize(conn()) :: :ok | error()
  def optimize(conn), do: retry_busy(conn, fn -> XqliteNIF.optimize(conn) end)

  @doc """
  Runs `PRAGMA shrink_memory`, which frees the cache memory the connection
  can give back, and answers `:ok`. A `:pragma` deny, the only deny that stops it, answers
  `{:error, {:authorization_denied, %{code: 23, message: message}}}`.
  """
  @spec shrink_memory(conn()) :: :ok | error()
  def shrink_memory(conn), do: exec(conn, "PRAGMA shrink_memory")

  @u64 0..18_446_744_073_709_551_615

  @doc """
  Sets the busy retry POLICY on the connection.

  When SQLite encounters a locked database (another writer holds
  `RESERVED+`) the policy decides whether to retry or surface
  `SQLITE_BUSY` to the caller. The policy is single-slot by design — a
  retry decision cannot compose. To OBSERVE contention (telemetry,
  structured logging, adaptive backoff), register any number of
  subscribers with `register_busy_observer/3`; the two halves are
  independent.

  ## Options

    * `:max_retries` (non-negative integer, default `50`) — stop after this
      many retries and let the caller see `SQLITE_BUSY`.
    * `:max_elapsed_ms` (non-negative integer, default `5_000`) — wall-time
      ceiling in milliseconds for a single busy event; the clock resets at the
      start of each fresh contention, like `:max_retries`. A sleep that would
      pass it is cut to what is left, so the event gives up at the ceiling.
    * `:sleep_ms` (non-negative integer, default `10`) — milliseconds to
      sleep between retries. Zero disables the pause (tight spin; rarely
      what you want).

  Replacing an existing policy is atomic; observers are unaffected.
  Another key, or a number past 2^32 - 1 (`:max_retries`) or 2^64 - 1 (the
  other two), answers `{:error, {:invalid_option, _}}` and installs nothing.

  > #### Note — the wait happens in your process {: .info}
  >
  > When a call meets a lock another connection holds, SQLite answers at once and the call waits
  > in the process that made it, sleeping between attempts as this policy says. No VM thread
  > waits, and the connection stays free for other calls while the process sleeps. A call made
  > through `XqliteNIF` directly never waits; run it through `retry_busy/3`.
  """
  @spec set_busy_policy(conn(), keyword()) :: :ok | error()
  def set_busy_policy(conn, opts \\ []) do
    with :ok <- judge_options(opts, [:max_retries, :max_elapsed_ms, :sleep_ms]),
         {:ok, max_retries} <- bounded_option(opts, :max_retries, 50, 0..4_294_967_295),
         {:ok, max_elapsed_ms} <- bounded_option(opts, :max_elapsed_ms, 5_000, @u64),
         {:ok, sleep_ms} <- bounded_option(opts, :sleep_ms, 10, @u64) do
      XqliteNIF.set_busy_policy(conn, max_retries, max_elapsed_ms, sleep_ms)
    end
  end

  @doc """
  Removes the busy retry policy from the connection.

  Observers registered with `register_busy_observer/3` keep receiving
  `{:xqlite_busy, …}` messages; without a policy the connection waits
  up to the busy timeout the slot keeps (see `get_busy_timeout/1`), then
  surfaces `SQLITE_BUSY`. Safe to call when no policy is installed.
  """
  @spec remove_busy_policy(conn()) :: :ok | error()
  def remove_busy_policy(conn), do: XqliteNIF.remove_busy_policy(conn)

  @doc """
  Registers a busy-contention observer on the connection.

  Every retry of a call waiting for a lock on this connection sends, from that call's process,

      {:xqlite_busy, %{retries: retries, elapsed_ms: elapsed_ms, tag: tag}}

  to `pid`. Any number of observers can be registered — each gets its
  own handle for `unregister_busy_observer/2` — and they fire whether
  or not a retry policy is installed. `Xqlite.Telemetry.bridge/2` can
  subscribe with `hooks: [:busy]` to re-emit deliveries as
  `[:xqlite, :hook, :busy]` telemetry. `t:hook_message/0` lists every hook's message.

  The connection's single busy slot is xqlite's from the open on; observing does not change how
  long a call waits, and a raw `XqliteNIF` call that answers busy without waiting sends nothing.

  ## Options

    * `:tag` — the `:tag` of each message, as in `register_progress_hook/3`.
  """
  @spec register_busy_observer(conn(), pid(), keyword()) :: {:ok, non_neg_integer()} | error()
  def register_busy_observer(conn, pid, opts \\ []) when is_pid(pid) do
    register_tagged(opts, &XqliteNIF.register_busy_observer(conn, pid, &1))
  end

  @doc """
  Unregisters a busy-contention observer by handle.

  Idempotent — an unknown or already-removed handle is a no-op that returns
  `:ok`. An integer no handle can be, negative or above
  18_446_744_073_709_551_615, returns `{:error, {:invalid_hook_handle, handle}}`
  and removes nothing; a closed connection returns `{:error, :connection_closed}`.
  """
  @spec unregister_busy_observer(conn(), non_neg_integer()) :: :ok | error()
  def unregister_busy_observer(conn, handle) when is_integer(handle) do
    unregister_handle(handle, &XqliteNIF.unregister_busy_observer(conn, &1))
  end

  @doc """
  Sets how long the connection waits on a locked database, going
  through the xqlite busy slot. The wait happens in the calling process, between attempts, on
  SQLite's own schedule of growing sleeps, from 1 ms up to 100 ms.

  The busy retry policy stays in place: while one is set it decides the
  wait, and `ms` applies once `remove_busy_policy/1` runs.

  `ms` is the timeout in milliseconds. `0` disables the timeout entirely
  (SQLite returns `SQLITE_BUSY` immediately on contention). `:infinity` is not
  forever: it stores 2_147_483_647 ms, about 24.8 days, the most SQLite takes.
  Any other term but an integer from `0` to `2_147_483_647` returns
  `{:error, {:invalid_pragma_value, %{pragma: :busy_timeout, value: ms}}}` before
  anything reaches SQLite, as `Xqlite.Pragma.put/3` does; the `:busy_timeout` option of `open/2`
  and `open_in_memory/1` answers `{:error, {:invalid_option, %{key: :busy_timeout, value: ms,
  reason: :invalid_value}}}` for it.

  It runs no SQL, so no authorizer is consulted; a `PRAGMA busy_timeout = N` in SQL sets it too.
  """
  @spec put_busy_timeout(conn(), timeout()) :: :ok | error()
  def put_busy_timeout(conn, ms) do
    with {:ok, ms} <- Xqlite.Pragma.check_value(:busy_timeout, ms) do
      XqliteNIF.set_busy_timeout(conn, ms)
    end
  end

  @doc """
  Reads the busy timeout the connection keeps, in milliseconds, as `Xqlite.Pragma.get/2` does.
  `PRAGMA busy_timeout` read in SQL (`query/4`, `stream/4`, a prepared statement) answers `0`.
  """
  @spec get_busy_timeout(conn()) :: {:ok, non_neg_integer()} | error()
  def get_busy_timeout(conn), do: Xqlite.Pragma.get(conn, :busy_timeout)

  @doc """
  Runs `call`, and while it answers `{:error, {:database_busy, %{retry: :call}}}`,
  waits in the calling process and runs it again, as the connection's busy timeout
  or busy policy says.

  Every function here that runs SQL waits this way. A raw `XqliteNIF` call never
  waits; wrap it to wait the same:
  `Xqlite.retry_busy(conn, fn -> XqliteNIF.execute(conn, sql, []) end)`. `handle`
  is the connection `call` runs on, or a statement or stream of it. Before each
  sleep `XqliteNIF.busy_delay/4` sends `{:xqlite_busy, %{retries: _, elapsed_ms: _, tag: _}}`
  to every busy observer, the clock starting at the first busy answer; the sleep
  holds no VM thread and leaves the connection free for other calls.

  The answer is the first one that is not such a busy error; the last busy answer,
  its `:retries` and `:elapsed_ms` filled in, once the busy settings give up; or
  `{:error, :operation_cancelled}` when a token of `:cancel_tokens`, judged as in
  `query/4`, is signalled during the wait. `retry: :transaction` and
  `retry: :none` answer at once: running the call again unchanged cannot succeed.
  """
  @spec retry_busy(conn() | stmt() | reference(), (-> answer), keyword()) ::
          answer | error()
        when answer: term()
  def retry_busy(handle, call, opts \\ []) when is_function(call, 0) do
    with :ok <- judge_options(opts, [:cancel_tokens]),
         tokens = Keyword.get(opts, :cancel_tokens, []),
         :ok <- validate_cancel_tokens(tokens) do
      call.() |> busy_wait(handle, fn _busy -> call.() end, List.wrap(tokens), {0, nil})
    end
  end

  defp busy_wait(answer, handle, call, tokens, tries) do
    case answer do
      {:error, {:database_busy, %{retry: :call} = busy}} ->
        give_up = &{:error, {:database_busy, Map.merge(busy, &1)}}
        pause({handle, call, busy}, tokens, tries, give_up)

      # `XqliteNIF.wal_checkpoint/3` in `:full`, `:restart` or `:truncate` mode, unfinished.
      {:ok, %{busy: true, checkpointed_pages: _}} ->
        pause({handle, call, answer}, tokens, tries, fn _counts -> answer end)

      # Every other answer of `call` is final, `retry: :transaction` and `:none` included.
      done ->
        done
    end
  end

  defp pause({handle, call, last}, tokens, {retries, started}, give_up) do
    now = System.monotonic_time(:millisecond)
    elapsed_ms = now - (started || now)

    case XqliteNIF.busy_delay(handle, retries, elapsed_ms, tokens) do
      {:ok, :give_up} ->
        give_up.(%{retries: retries, elapsed_ms: elapsed_ms})

      {:ok, delay_ms} ->
        Process.sleep(delay_ms)
        last |> call.() |> busy_wait(handle, call, tokens, {retries + 1, started || now})

      {:error, _reason} = error ->
        error
    end
  end

  @doc """
  Installs a deny-list authorizer on the connection.

  SQLite consults an authorizer callback while *preparing* every statement.
  This installs one that denies a fixed set of action kinds: if a statement
  attempts any denied action, preparation fails and the call returns
  `{:error, {:authorization_denied, %{code: 23, message: message}}}` (23 is
  SQLite's `SQLITE_AUTH`). Everything else is allowed.

  `denied_actions` is a list of action-kind atoms. The set mirrors SQLite's
  authorizer action codes — `:select`, `:read`, `:insert`, `:update`,
  `:delete`, `:transaction`, `:savepoint`, `:pragma`, `:attach`, `:detach`,
  `:alter_table`, `:reindex`, `:analyze`, `:function`, `:recursive`, the
  `create_*` / `drop_*` object verbs (`:create_table`, `:drop_index`,
  `:create_trigger`, `:create_view`, `:create_vtable`, `:drop_vtable`, …)
  including their `*_temp_*` variants, and `:unknown` for action codes a
  future SQLite reports that this build does not map. An unrecognized atom
  returns `{:error, {:invalid_authorizer_action, atom}}` and installs
  nothing — the list is validated in full before anything changes.

  Single slot per connection: a second call replaces the previous list, and
  `remove_authorizer/1` clears it. Both are idempotent.
  While a statement or stream of this connection is between two of its rows, the call answers
  `{:error, :statement_mid_run}` and the previous list stays in force.

  xqlite shares that slot: every connection carries one authorizer with your list and two rules
  of xqlite's own. A `busy_timeout` write your list allows sets the kept timeout, and xqlite's own
  `PRAGMA busy_timeout` read passes a `:pragma` deny. Removing your list leaves those two rules.

  ## Limits (v1)

    * **Action-kind granularity only.** The decision is made purely on the
      action *kind*; the table, column, trigger and database arguments SQLite
      passes to the authorizer are ignored. You cannot (yet) deny `DELETE` on
      one table while allowing it on another.
    * **Deny-only.** An action is allowed or denied (SQLite's `DENY`). The
      `IGNORE` disposition (silently treat the access as a NULL/no-op) is not
      exposed.
    * **A denied function answers code 1.** SQLite reports a function call the authorizer denies
      as an error in the statement, not as `SQLITE_AUTH`. Under a deny of `:function`, a statement
      calling one answers `{:error, {:sql_input_error, %{code: 1, ...}}}`, and where SQLite calls
      its own (`ANALYZE`, `VACUUM`, `optimize/1` when it runs an `ANALYZE`, a `CREATE VIRTUAL
      TABLE` whose module calls one) the answer is `{:error, {:sqlite_failure, %{code: 1,
      extended_code: 1, message: message}}}`; xqlite reads no message text, so it cannot answer
      `:authorization_denied` there.
      A function in a column's `DEFAULT` counts, `CURRENT_TIMESTAMP` included: the `CREATE TABLE`
      that declares it answers the first of the two, an `INSERT` that takes the default the second.

  ## Caveat — denying `:pragma` disables the PRAGMA functions

  `Xqlite.Pragma.get/2`, `Xqlite.Pragma.put/3`, `optimize/1`, `shrink_memory/1`
  and the raw `XqliteNIF.get_pragma/2` and `XqliteNIF.set_pragma/3` run `PRAGMA` statements, which
  SQLite authorizes as the `:pragma` action; the schema-introspection helpers
  lean on PRAGMAs too. Denying `:pragma` therefore makes all of them fail with
  `{:error, {:authorization_denied, %{code: 23, message: _}}}`. Deny it only when you intend to lock
  those paths out as well.
  `optimize/1` is stopped by more kinds than `:pragma`, since its `ANALYZE` is authorized too (its
  doc lists them); an `:attach` deny also stops `VACUUM`, which attaches a temporary database,
  and `deserialize/4`, for which SQLite prepares an `ATTACH`.

  Three reads slip past that deny, because none runs a `PRAGMA` statement for
  SQLite to deny: `Xqlite.Pragma.get(conn, :busy_timeout)`, answering the timeout the slot keeps,
  `Xqlite.Pragma.get(conn, :wal_autocheckpoint)`, whose value comes
  from xqlite's own WAL callback rather than from SQLite (writing it is still
  denied), and `get_create_sql/2`, a `SELECT` over `sqlite_schema` that obeys
  the `:read` and `:select` actions instead.

  No telemetry is emitted for authorizer install/remove or for denials.

  ## Examples

      iex> {:ok, conn} = Xqlite.open_in_memory()
      iex> XqliteNIF.execute(conn, "CREATE TABLE t(id INTEGER)", [])
      {:ok, 0}
      iex> Xqlite.set_authorizer(conn, [:delete])
      :ok
      iex> match?({:error, {:authorization_denied, %{code: 23}}}, XqliteNIF.execute(conn, "DELETE FROM t", []))
      true
      iex> match?({:ok, _}, XqliteNIF.query(conn, "SELECT id FROM t", []))
      true
      iex> Xqlite.set_authorizer(conn, [:bogus])
      {:error, {:invalid_authorizer_action, :bogus}}
      iex> Xqlite.remove_authorizer(conn)
      :ok
      iex> XqliteNIF.execute(conn, "DELETE FROM t", [])
      {:ok, 0}
  """
  @spec set_authorizer(conn(), [atom()]) :: :ok | error()
  def set_authorizer(conn, denied_actions) when is_list(denied_actions) do
    XqliteNIF.set_authorizer(conn, denied_actions)
  end

  @doc """
  Removes any authorizer installed on the connection.

  Safe to call when none is installed (no-op). After removal no action kind is denied.
  An installed list stays, and the call answers `{:error, :statement_mid_run}`, while a statement
  or stream of this connection is between two of its rows.

  No telemetry is emitted.
  """
  @spec remove_authorizer(conn()) :: :ok | error()
  def remove_authorizer(conn), do: XqliteNIF.remove_authorizer(conn)

  @doc """
  Registers a subscriber to progress messages on the connection.

  Once per `every_n` ticks, a tick being one run of SQLite's progress callback, sends

      {:xqlite_progress, %{ticks: ticks, elapsed_ms: elapsed_ms, tag: tag}}

  to `pid`. `ticks` is how many ticks this subscriber had seen before
  this one, so the first message holds 0; `elapsed_ms` is the wall time since this specific subscriber was registered.
  `t:hook_message/0` lists every hook's message.

  Multiple subscribers can coexist independently — each gets its own
  opaque handle, and unregistering one never affects another.

  ## Options

    * `:every_n` (integer from `1` to `4_294_967_295`, default `1000`) — emit every Nth
      progress callback fire. SQLite runs the callback where
      `create_cancel_token/0` says it checks; `every_n` decimates further.
    * `:tag` (atom, default `nil`) — the `:tag` of each emitted message.
      Useful when a single
      listener process subscribes to multiple connections and needs to
      tell them apart without spawning a process per connection.

  Returns `{:ok, handle}` where `handle` is the value to pass to
  `unregister_progress_hook/2`. Returns `{:error, reason}` on failure.

  Both options are checked before the connection is touched: a `:tag` that is
  not an atom and an `:every_n` outside that range answer
  `{:error, {:invalid_option, %{key: key, value: value,
  reason: :invalid_value}}}`.
  """
  @spec register_progress_hook(conn(), pid(), keyword()) ::
          {:ok, non_neg_integer()} | error()
  def register_progress_hook(conn, pid, opts \\ []) when is_pid(pid) do
    with :ok <- judge_options(opts, [:every_n, :tag]),
         {:ok, every_n} <- bounded_option(opts, :every_n, 1000, 1..4_294_967_295),
         {:ok, tag} <- tag_option(Keyword.get(opts, :tag)) do
      XqliteNIF.register_progress_hook(conn, pid, every_n, tag)
    end
  end

  defp bounded_option(opts, key, default, first..last//_) do
    case Keyword.get(opts, key, default) do
      value when is_integer(value) and value >= first and value <= last -> {:ok, value}
      value -> invalid_option(key, value, :invalid_value)
    end
  end

  defp tag_option(tag) when is_atom(tag), do: {:ok, tag}
  defp tag_option(value), do: invalid_option(:tag, value, :invalid_value)

  defp register_tagged(opts, register) do
    with :ok <- judge_options(opts, [:tag]),
         {:ok, tag} <- tag_option(Keyword.get(opts, :tag)) do
      register.(tag)
    end
  end

  defp unregister_handle(handle, unregister) do
    case handle in @u64 do
      true -> unregister.(handle)
      false -> {:error, {:invalid_hook_handle, handle}}
    end
  end

  @doc "Unregisters a progress subscriber by handle, as `unregister_busy_observer/2` does."
  @spec unregister_progress_hook(conn(), non_neg_integer()) :: :ok | error()
  def unregister_progress_hook(conn, handle) when is_integer(handle) do
    unregister_handle(handle, &XqliteNIF.unregister_progress_hook(conn, &1))
  end

  @doc """
  Registers a subscriber to the row changes of the connection.

  Each row change that SQLite reports to its update hook sends

      {:xqlite_update, %{action: action, db_name: db_name, table: table, rowid: rowid, tag: tag}}

  to `pid`. `action` is `:insert`, `:update` or `:delete` (`:unknown` for any other SQLite code),
  `db_name` (`"main"`, `"temp"` or an attached database) and `table` are the names' bytes, UTF-8
  or not, and `rowid` is the row's. The message comes before the commit, so a change that is
  rolled back later was sent too. SQLite reports no change of a `WITHOUT ROWID` table, no row a
  `REPLACE` conflict deletes and, in most cases, no row of a `DELETE` without a `WHERE`.

  The option `:tag` (atom, default `nil`) is the `:tag` of each message, see `t:hook_message/0`.
  Returns `{:ok, handle}`, the handle for `unregister_update_hook/2`, or `{:error, reason}`.
  `XqliteNIF.register_update_hook/3` says in detail when SQLite calls the hook.
  """
  @spec register_update_hook(conn(), pid(), keyword()) :: {:ok, non_neg_integer()} | error()
  def register_update_hook(conn, pid, opts \\ []) when is_pid(pid) do
    register_tagged(opts, &XqliteNIF.register_update_hook(conn, pid, &1))
  end

  @doc "Unregisters a row-change subscriber by handle, as `unregister_busy_observer/2` does."
  @spec unregister_update_hook(conn(), non_neg_integer()) :: :ok | error()
  def unregister_update_hook(conn, handle) when is_integer(handle) do
    unregister_handle(handle, &XqliteNIF.unregister_update_hook(conn, &1))
  end

  @doc """
  Registers a subscriber to the write-ahead log (WAL) of the connection.

  Each commit in WAL mode, once it is done, sends

      {:xqlite_wal, %{db_name: db_name, wal_pages: wal_pages, tag: tag}}

  to `pid`. `db_name` is the bytes of the database's name, UTF-8 or not, and `wal_pages` is how
  many pages its WAL holds then. A `PRAGMA wal_autocheckpoint = N` sent as SQL stops the
  messages until `Xqlite.Pragma.put/3` writes that PRAGMA again.

  The option `:tag` (atom, default `nil`) is the `:tag` of each message, see `t:hook_message/0`.
  Returns `{:ok, handle}`, the handle for `unregister_wal_hook/2`, or `{:error, reason}`.
  `XqliteNIF.register_wal_hook/3` says in detail when SQLite calls the hook, and how xqlite
  runs the automatic checkpoints beside it.
  """
  @spec register_wal_hook(conn(), pid(), keyword()) :: {:ok, non_neg_integer()} | error()
  def register_wal_hook(conn, pid, opts \\ []) when is_pid(pid) do
    register_tagged(opts, &XqliteNIF.register_wal_hook(conn, pid, &1))
  end

  @doc "Unregisters a WAL subscriber by handle, as `unregister_busy_observer/2` does."
  @spec unregister_wal_hook(conn(), non_neg_integer()) :: :ok | error()
  def unregister_wal_hook(conn, handle) when is_integer(handle) do
    unregister_handle(handle, &XqliteNIF.unregister_wal_hook(conn, &1))
  end

  @doc """
  Registers a subscriber to the commits of the connection.

  Just before each commit, in every journal mode, sends

      {:xqlite_commit, %{tag: tag}}

  to `pid`. The hook only watches: it never stops a commit.

  The option `:tag` (atom, default `nil`) is the `:tag` of each message, see `t:hook_message/0`.
  Returns `{:ok, handle}`, the handle for `unregister_commit_hook/2`, or `{:error, reason}`.
  `XqliteNIF.register_commit_hook/3` is the raw function behind it.
  """
  @spec register_commit_hook(conn(), pid(), keyword()) :: {:ok, non_neg_integer()} | error()
  def register_commit_hook(conn, pid, opts \\ []) when is_pid(pid) do
    register_tagged(opts, &XqliteNIF.register_commit_hook(conn, pid, &1))
  end

  @doc "Unregisters a commit subscriber by handle, as `unregister_busy_observer/2` does."
  @spec unregister_commit_hook(conn(), non_neg_integer()) :: :ok | error()
  def unregister_commit_hook(conn, handle) when is_integer(handle) do
    unregister_handle(handle, &XqliteNIF.unregister_commit_hook(conn, &1))
  end

  @doc """
  Registers a subscriber to the rollbacks of the connection.

  Each rollback of a transaction, once it is done, sends

      {:xqlite_rollback, %{tag: tag}}

  to `pid`: one by `rollback/1`, one SQLite performs itself (`INSERT OR ROLLBACK`, a cancelled
  write) and one by a close inside an open transaction. `rollback_to_savepoint/2`, and a
  `commit/1` that fails and leaves its transaction open, send nothing.

  The option `:tag` (atom, default `nil`) is the `:tag` of each message, see `t:hook_message/0`.
  Returns `{:ok, handle}`, the handle for `unregister_rollback_hook/2`, or `{:error, reason}`.
  `XqliteNIF.register_rollback_hook/3` says in detail when SQLite calls the hook.
  """
  @spec register_rollback_hook(conn(), pid(), keyword()) :: {:ok, non_neg_integer()} | error()
  def register_rollback_hook(conn, pid, opts \\ []) when is_pid(pid) do
    register_tagged(opts, &XqliteNIF.register_rollback_hook(conn, pid, &1))
  end

  @doc "Unregisters a rollback subscriber by handle, as `unregister_busy_observer/2` does."
  @spec unregister_rollback_hook(conn(), non_neg_integer()) :: :ok | error()
  def unregister_rollback_hook(conn, handle) when is_integer(handle) do
    unregister_handle(handle, &XqliteNIF.unregister_rollback_hook(conn, &1))
  end

  @doc """
  Registers a subscriber to SQLite's log, which all connections of the VM share.

  Each line that SQLite logs, such as a warning no call answers as an error, sends

      {:xqlite_log, %{code: code, message: message, tag: tag}}

  to `pid`. `code` is SQLite's extended result code, and `message` the bytes SQLite wrote, UTF-8
  or not.

  The option `:tag` (atom, default `nil`) is the `:tag` of each message, see `t:hook_message/0`.
  Returns `{:ok, handle}`, the handle for `unregister_log_hook/1`, or `{:error, reason}`.
  `XqliteNIF.register_log_hook/2` says in detail what SQLite logs.
  """
  @spec register_log_hook(pid(), keyword()) :: {:ok, non_neg_integer()} | error()
  def register_log_hook(pid, opts \\ []) when is_pid(pid) do
    register_tagged(opts, &XqliteNIF.register_log_hook(pid, &1))
  end

  @doc "Unregisters a log subscriber by handle, judged as `unregister_busy_observer/2` judges it."
  @spec unregister_log_hook(non_neg_integer()) :: :ok | error()
  def unregister_log_hook(handle) when is_integer(handle) do
    unregister_handle(handle, &XqliteNIF.unregister_log_hook/1)
  end

  @doc """
  Creates a cancellation token. Emits `[:xqlite, :cancel, :token_created]`.

  The token is an opaque reference passed into cancellable operations
  (the `:cancel_tokens` option of `query/4` and its siblings). Signalling it via
  `cancel_operation/1` from any process interrupts in-flight cancellable
  operations holding the same token.

  A token is **single-use**: its flag is set once and never reset, so once
  `cancel_operation/1` has signalled it the token stays signalled. Reusing an
  already-signalled token cancels the next operation before its statement
  runs, unless that statement is already mid-run (below) — create a fresh
  token per cancellable operation. See the "Cancel tokens are single-use"
  section of the Gotchas guide.

  A token already signalled when a call starts cancels it before its statement
  runs if that statement has not started: nothing is written, and an open
  transaction stays as it was. A statement already mid-run is stepped, and a
  signal takes effect at SQLite's next progress check: at certain jumps (a
  loop's bottom, a trigger's entry, the end of a statement's setup) and at the
  end of every step, once 8 VM instructions have run since the last check. A
  statement that reaches its end first answers its normal result. SQLite also
  checks while it compiles; a signal then takes effect once the statement
  runs. A write cancelled while it runs rolls back the whole transaction, an
  explicit one included, and turns autocommit back on; a cancelled read rolls
  back nothing. See "A write cancelled while it runs rolls back the whole
  transaction" in the Gotchas guide. A call waiting for a lock reads its tokens before each
  attempt and each sleep: a signal ends the wait with `{:error, :operation_cancelled}` within
  one sleep (at most 100 ms on the busy timeout's schedule, `:sleep_ms` under a policy), and
  nothing of the call has run.
  """
  @spec create_cancel_token() :: {:ok, reference()} | error()
  def create_cancel_token do
    case XqliteNIF.create_cancel_token() do
      {:ok, token} = ok ->
        emit(
          [:xqlite, :cancel, :token_created],
          %{monotonic_time: Xqlite.Telemetry.monotonic_time()},
          %{token: token}
        )

        ok

      err ->
        err
    end
  end

  @doc """
  Signals a cancellation token. Emits `[:xqlite, :cancel, :signalled]`.

  Idempotent at the SQLite level — signalling twice is the same as once.
  Telemetry fires on every call, so consumers see distinct signal events
  even from repeated signals.

  There is no un-signal: once signalled, the token stays cancelled for its
  lifetime. A signalled token is spent — passing it to another cancellable
  operation cancels that operation before its statement runs, unless the
  statement is already mid-run (see `create_cancel_token/0`). Create a fresh token per
  operation; see the "Cancel tokens are single-use" section of the Gotchas
  guide.

  Takes one token, not a list: the cancellable operations take a list, this
  signals a single token. Anything else, a list of live tokens included, is
  rejected as the one element it was handed,
  `{:error, {:invalid_cancel_tokens, %{reason: :bad_element, position: 1,
  value_type: type}}}`.
  """
  @spec cancel_operation(term()) :: :ok | error()
  def cancel_operation(token) do
    case XqliteNIF.is_cancel_token(token) do
      true -> signal_cancellation(token)
      false -> {:error, {:invalid_cancel_tokens, bad_element(1, token)}}
    end
  end

  defp signal_cancellation(token) do
    case XqliteNIF.cancel_operation(token) do
      :ok = ok ->
        emit(
          [:xqlite, :cancel, :signalled],
          %{monotonic_time: Xqlite.Telemetry.monotonic_time()},
          %{token: token}
        )

        ok

      err ->
        err
    end
  end

  defp execute_batch_span(conn, sql_batch, token_or_tokens) do
    tokens = List.wrap(token_or_tokens)

    start_md = %{
      conn: conn,
      sql_batch_size_bytes: byte_size(sql_batch),
      cancellable?: tokens != []
    }

    span_with_stop_metadata [:xqlite, :execute_batch], start_md do
      case validate_cancel_tokens(token_or_tokens) do
        :ok ->
          run_execute_batch_cancellable(conn, sql_batch, tokens, start_md)

        {:error, reason} ->
          {{:error, reason},
           Map.merge(start_md, %{result_class: :error, error_reason: reason})}
      end
    end
  end

  defp run_execute_batch_cancellable(conn, sql_batch, tokens, start_md) do
    batch = fn sql -> XqliteNIF.execute_batch_cancellable(conn, sql, tokens) end
    resume = fn busy -> busy |> Map.get(:sql, sql_batch) |> batch.() end

    sql_batch
    |> batch.()
    |> busy_wait(conn, resume, tokens, {0, nil})
    |> case do
      :ok = ok ->
        {ok, Map.merge(start_md, %{result_class: :ok, error_reason: nil})}

      {:error, :operation_cancelled} = err ->
        emit_cancel_honored(conn, :execute_batch, tokens)

        {err, Map.merge(start_md, %{result_class: :error, error_reason: :operation_cancelled})}

      {:error, reason} = err ->
        {err, Map.merge(start_md, %{result_class: :error, error_reason: reason})}
    end
  end

  @doc """
  Online backup to the file at `dest_path`, with progress messages and
  cancellation through the `:cancel_tokens` option, as in `query/4`.

  Sends a `t:backup_progress_message/0`,

      {:xqlite_backup_progress, %{db_name: db_name, remaining: r, total: t, status: s, tag: tag}}

  to `pid` after each `pages_per_step`-page step: `status` is `:copied` when the
  step copied pages and `:busy` when a lock blocked it, which ends the call
  with the error `backup/3` gives, after the wait `backup/3` describes. In a
  `:busy` message sent before any step copied pages,
  `remaining` and `total` are `nil`; after one, they are the last copied
  step's counts. Returns `{:error, :operation_cancelled}` if any token
  signals before the destination is opened, which then creates no file, or
  between steps. The destinations `backup/3` rejects, also for a page size, are rejected here too,
  and a failed copy leaves what `backup/3` says.

  The `:db_name` option (default `"main"`) names the database to copy, as in
  `backup/3`, and `:pages_per_step` (default 100) is an
  integer from 1 to 2_147_483_647, the count SQLite
  takes. Any other term returns `{:error, {:invalid_pages_per_step, value}}`
  once the tokens are judged, before any file is created — `0` would make
  SQLite copy no pages while reporting "more", forever.

  The option `:tag` (atom, default `nil`) is the `:tag` of each message: a process that watches
  several backups tells them apart by it. Any other term returns
  `{:error, {:invalid_option, %{key: :tag, value: value, reason: :invalid_value}}}`.

  SQLite starts a stepped copy again from the first page whenever another connection
  commits to the source between two steps (`remaining` grows again in the messages), so
  under a steady writer it may never end; `pages_per_step: 2_147_483_647` copies every
  page in one step, as `backup/3` does, and sends one progress message. A step that
  meets another connection's lock sends a `:busy` message whose `remaining` and `total` are `nil`;
  the call then waits in your process as the busy settings say and copies again from
  the first page, so `:busy` messages can precede the `:copied` ones.
  """
  @spec backup_with_progress(conn(), String.t(), pid(), keyword()) :: :ok | error()
  def backup_with_progress(conn, dest_path, pid, opts \\ []) do
    with :ok <- judge_options(opts, [:cancel_tokens, :db_name, :pages_per_step, :tag]),
         tokens = Keyword.get(opts, :cancel_tokens, []),
         :ok <- validate_cancel_tokens(tokens),
         {:ok, pages} <- pages_per_step(opts),
         {:ok, db_name} <- option_value(opts, :db_name, "main", &is_binary/1),
         {:ok, tag} <- tag_option(Keyword.get(opts, :tag)) do
      tokens = List.wrap(tokens)

      copy = fn ->
        XqliteNIF.backup_with_progress(conn, db_name, dest_path, pid, pages, tokens, tag)
      end

      retry_busy(conn, copy, cancel_tokens: tokens)
    end
  end

  defp pages_per_step(opts) do
    case Keyword.get(opts, :pages_per_step, 100) do
      pages when pages in 1..2_147_483_647 -> {:ok, pages}
      pages -> {:error, {:invalid_pages_per_step, pages}}
    end
  end

  @doc """
  Begins a transaction in the given mode (`:deferred`, `:immediate`, or
  `:exclusive`). Emits `[:xqlite, :transaction, :begin]` telemetry.

  Any other term in the `mode` position returns
  `{:error, {:invalid_transaction_mode, mode}}` and starts nothing. `:immediate` and `:exclusive`
  take the write lock at once and wait for it in your process as the busy settings say.

  The transaction belongs to the connection, not to the process that began it: if that process
  dies it stays open, every later statement on the connection, from any process, runs inside it,
  a write answering as it would in autocommit mode; `close/1` rolls it all back; `autocommit/1`
  answers `{:ok, false}` until a process sharing the connection commits it or rolls it back.

  Outside a transaction, while a statement of this connection that SQLite counts as a write is
  mid-run (a write, or a `PRAGMA journal_mode` or `wal_checkpoint`, stepped but not yet run to its
  end or reset; a blob open for writing), it answers `{:error, :statement_mid_run}` and begins
  nothing: SQLite would take that write into the new transaction, and a `rollback/1` would undo
  rows the writer was told were written. A read mid-run does not stop it. A `BEGIN` sent as SQL is
  not checked.
  """
  @spec begin(conn(), term()) :: :ok | error()
  def begin(conn, mode \\ :deferred)

  def begin(conn, mode) when mode in [:deferred, :immediate, :exclusive] do
    case retry_busy(conn, fn -> XqliteNIF.begin(conn, mode) end) do
      :ok = ok ->
        emit(
          [:xqlite, :transaction, :begin],
          %{monotonic_time: Xqlite.Telemetry.monotonic_time()},
          %{
            conn: conn,
            mode: mode
          }
        )

        ok

      err ->
        err
    end
  end

  def begin(_conn, mode), do: {:error, {:invalid_transaction_mode, mode}}

  @doc """
  Commits the current transaction. Emits `[:xqlite, :transaction, :commit]`.

  With no transaction open it answers `{:error, :no_transaction}`, and while
  a statement of this connection that SQLite counts as a write is mid-run (a write, or a
  `PRAGMA journal_mode` or `wal_checkpoint`, stepped but not yet run to its end or reset; a blob
  open for writing) `{:error, :statement_mid_run}`.
  That answer, a deferred foreign key still broken, another connection's
  lock and `:cannot_allocate_stack` all leave the transaction open: repair
  and commit again, or call `rollback/1`. `autocommit/1` tells whether a transaction is open. `commit/1` first waits for
  that lock in your process as the busy settings say; when they give up the transaction is still
  open, and in rollback-journal mode it keeps new readers out until you commit again or roll back.
  """
  @spec commit(conn()) :: :ok | error()
  def commit(conn) do
    case retry_busy(conn, fn -> XqliteNIF.commit(conn) end) do
      :ok = ok ->
        emit(
          [:xqlite, :transaction, :commit],
          %{monotonic_time: Xqlite.Telemetry.monotonic_time()},
          %{
            conn: conn
          }
        )

        ok

      err ->
        err
    end
  end

  @doc """
  Rolls back the current transaction. Emits
  `[:xqlite, :transaction, :rollback]` with `reason: :user_initiated`.

  With no transaction open it answers `{:error, :no_transaction}`; a
  statement mid-run does not stop it. A `commit/1` that fails on a deferred
  foreign key or a lock, and a constraint error under the default `ABORT`,
  roll nothing back, so neither sends `{:xqlite_rollback, %{tag: _}}` to
  `register_rollback_hook/3` subscribers; a rollback SQLite
  performs itself (`INSERT OR ROLLBACK`, a cancelled write, a close, an autocommit write
  whose own commit fails as its statement or blob ends) sends it without
  passing through here. The rows a `RETURNING` write hands out describe changes
  final only once it commits: a write still running after a rollback keeps
  handing out its rows.
  """
  @spec rollback(conn()) :: :ok | error()
  def rollback(conn) do
    case XqliteNIF.rollback(conn) do
      :ok = ok ->
        emit(
          [:xqlite, :transaction, :rollback],
          %{monotonic_time: Xqlite.Telemetry.monotonic_time()},
          %{
            conn: conn,
            reason: :user_initiated
          }
        )

        ok

      err ->
        err
    end
  end

  @doc """
  Creates a savepoint with the given name. Emits
  `[:xqlite, :savepoint, :create]`. Answers `{:error, :statement_mid_run}`
  while a statement of this connection that SQLite counts as a write is mid-run, as `commit/1` does.
  """
  @spec savepoint(conn(), String.t()) :: :ok | error()
  def savepoint(conn, name) when is_binary(name) do
    case XqliteNIF.savepoint(conn, name) do
      :ok = ok ->
        emit(
          [:xqlite, :savepoint, :create],
          %{monotonic_time: Xqlite.Telemetry.monotonic_time()},
          %{
            conn: conn,
            name: name
          }
        )

        ok

      err ->
        err
    end
  end

  @doc """
  Releases a savepoint. Emits `[:xqlite, :savepoint, :release]`.
  Answers `{:error, :statement_mid_run}` while a statement of this connection that SQLite counts
  as a write is mid-run, as `commit/1` does.
  """
  @spec release_savepoint(conn(), String.t()) :: :ok | error()
  def release_savepoint(conn, name) when is_binary(name) do
    case retry_busy(conn, fn -> XqliteNIF.release_savepoint(conn, name) end) do
      :ok = ok ->
        emit(
          [:xqlite, :savepoint, :release],
          %{monotonic_time: Xqlite.Telemetry.monotonic_time()},
          %{
            conn: conn,
            name: name
          }
        )

        ok

      err ->
        err
    end
  end

  @doc """
  Rolls back to a savepoint without releasing it. Emits
  `[:xqlite, :savepoint, :rollback_to]`.

  Note: this does NOT invoke SQLite's `rollback_hook` — that fires only
  for outer-transaction rollbacks. Use `register_rollback_hook/3` for
  outer rollback observability; this telemetry event is what's
  available for partial-rollback observability.
  """
  @spec rollback_to_savepoint(conn(), String.t()) :: :ok | error()
  def rollback_to_savepoint(conn, name) when is_binary(name) do
    case XqliteNIF.rollback_to_savepoint(conn, name) do
      :ok = ok ->
        emit(
          [:xqlite, :savepoint, :rollback_to],
          %{monotonic_time: Xqlite.Telemetry.monotonic_time()},
          %{
            conn: conn,
            name: name
          }
        )

        ok

      err ->
        err
    end
  end

  @doc """
  Returns `{:ok, true}` when the connection is in auto-commit mode
  (no active transaction), `{:ok, false}` otherwise.

  Matches SQLite's `sqlite3_get_autocommit`. Wraps `XqliteNIF.autocommit/1`.
  No telemetry is emitted.
  """
  @spec autocommit(conn()) :: {:ok, boolean()} | error()
  def autocommit(conn), do: XqliteNIF.autocommit(conn)

  @doc """
  Reads one of the connection's limits (SQLite's `sqlite3_limit`), answering
  `{:ok, value}`. No telemetry is emitted. `category` is one of `:length`, `:sql_length`, `:column`, `:expr_depth`,
  `:compound_select`, `:vdbe_op`, `:function_arg`, `:attached`,
  `:like_pattern_length`, `:variable_number`, `:trigger_depth`,
  `:worker_threads`, `:parser_depth`, `:schema`, `:trigger_steps` and `:ctes`.
  Any other atom answers `{:error, {:invalid_limit_category, category}}`; a
  term that is no atom raises `FunctionClauseError`.

  A connection opens with `:expr_depth` 200, `:compound_select` 120, `:trigger_depth` 100
  and `:like_pattern_length` 2000, unless the open option `:limits` set another value.
  """
  @spec get_limit(conn(), atom()) :: {:ok, non_neg_integer()} | error()
  def get_limit(conn, category) when is_atom(category), do: XqliteNIF.get_limit(conn, category)

  @doc """
  Sets one of the sixteen limits `get_limit/2` names and answers
  `{:ok, value}`, the value now in force, read back under the same lock:
  SQLite lowers a value to its compile-time ceiling for the category and
  raises `:length` to 30. No telemetry is emitted. An integer outside
  `0..2_147_483_647` answers `{:error, {:invalid_limit_value, %{category:
  category, value: value}}}` before the category is looked at; a term of the
  wrong kind raises `FunctionClauseError`.

  A raised `:expr_depth` lets deep SQL take more stack and longer to compile, and at 400 a
  chain of deep views ended the VM in our tests: do it for SQL you know. The Known
  limitations guide has the measurements.

  `:length` bounds every TEXT or BLOB parameter a function binds
  (`:value_too_large`) and every value SQLite reads or builds (`:too_big`).

  `:schema` bounds the tables, indexes, views and triggers of one database,
  `sqlite_schema` itself included: a `CREATE` past it answers `{:error, {:sqlite_failure,
  %{code: 4, extended_code: 4, message: message}}}`, and so does every later read of a table
  while the stored schema is past it (code 1 at a limit of 0), until the limit
  is raised.

  `:trigger_steps` bounds the statements in one trigger: a longer `CREATE
  TRIGGER` answers `{:error, {:sqlite_failure, %{code: 1, extended_code: 1,
  message: message}}}`, and a longer trigger already stored makes SQLite answer code 11, a
  malformed schema, when it next loads the schema, until the limit is raised.

  `:ctes` bounds the common table expressions in one statement, and SQLite
  counts the statement's other tables with them: a statement that reads a CTE
  and reaches the limit answers `{:error, {:sqlite_failure, %{code: 1, extended_code: 1,
  message: message}}}`, so 1 rejects every read of a CTE, and 0 turns the check off.

  ## Examples

      {:ok, 64} = Xqlite.put_limit(conn, :length, 64)
      {:ok, 30} = Xqlite.put_limit(conn, :length, 0)

  """
  @spec put_limit(conn(), atom(), integer()) :: {:ok, non_neg_integer()} | error()
  def put_limit(conn, category, value)
      when is_atom(category) and is_integer(value) and value in 0..2_147_483_647,
      do: XqliteNIF.put_limit(conn, category, value)

  def put_limit(_conn, category, value) when is_atom(category) and is_integer(value),
    do: {:error, {:invalid_limit_value, %{category: category, value: value}}}

  @doc """
  Returns the transaction state of a database: `:none`, `:read`,
  `:write`, or `:unknown` (a future SQLite state not mapped yet).

  `db_name` defaults to `"main"`; `:all` answers the highest state over every
  attached database. Wraps `XqliteNIF.txn_state/2` (see it on the file lock). No telemetry is
  emitted.

  A `db_name` that is neither a string nor `:all`, `nil` included, returns
  `{:error, {:invalid_db_name, db_name}}`.
  """
  @spec txn_state(conn(), term()) ::
          {:ok, :none | :read | :write | :unknown} | error()
  def txn_state(conn, db_name \\ "main")

  def txn_state(conn, db_name) when is_binary(db_name) or db_name == :all,
    do: XqliteNIF.txn_state(conn, db_name)

  def txn_state(_conn, db_name), do: {:error, {:invalid_db_name, db_name}}

  @doc """
  Returns the rowid of the last row an `INSERT` put into a rowid table on this connection, the
  value SQL's `last_insert_rowid()` reads (a trigger's inserts count only until the trigger ends).

  SQLite sets it as each row is inserted and keeps it through a rollback: a statement that fails
  after it inserted a row (a one-row insert whose trigger then fails included), or a rolled-back
  transaction, can leave a rowid the table no longer holds; an insert refused before it writes a
  row, such as one breaking a constraint of its table, and an `INSERT OR IGNORE` that ignores its
  row leave it as it was. Does
  not work for `WITHOUT ROWID` tables — use `INSERT ... RETURNING`
  there. Wraps `XqliteNIF.last_insert_rowid/1`. No telemetry is
  emitted.
  """
  @spec last_insert_rowid(conn()) :: {:ok, integer()} | error()
  def last_insert_rowid(conn), do: XqliteNIF.last_insert_rowid(conn)

  @doc """
  Returns the number of rows changed by the most recently completed
  `INSERT`, `UPDATE`, or `DELETE` on this connection.

  The counter is sticky: non-DML statements (`SELECT`, DDL, PRAGMA)
  leave it untouched, so it reports the last DML's count rather than
  resetting to `0`. For an atomically captured count prefer `query/4`
  or `execute/4`, whose `t:Xqlite.Result.t/0` carries `changes` taken
  inside the connection lock. Wraps `XqliteNIF.changes/1`. No
  telemetry is emitted.
  """
  @spec changes(conn()) :: {:ok, non_neg_integer()} | error()
  def changes(conn), do: XqliteNIF.changes(conn)

  @doc """
  Returns the total number of rows changed by all `INSERT`, `UPDATE`,
  and `DELETE` statements since the connection was opened, including
  changes made by triggers. Wraps `XqliteNIF.total_changes/1`. No
  telemetry is emitted.
  SQLite adds a statement's rows when it ends, so a write still mid-run (a `RETURNING` write
  stepped part way) is not counted until it runs to its end or is reset or finalized.
  """
  @spec total_changes(conn()) :: {:ok, non_neg_integer()} | error()
  def total_changes(conn), do: XqliteNIF.total_changes(conn)

  @doc """
  Returns a snapshot of the connection's `sqlite3_db_status` counters
  (lookaside, pager cache, schema and statement memory, cache
  hit/miss/spill, deferred foreign keys).

  See `XqliteNIF.connection_stats/1` for the full key list. Call
  repeatedly for time-series monitoring. No telemetry is emitted.
  """
  @spec connection_stats(conn()) :: {:ok, map()} | error()
  def connection_stats(conn), do: XqliteNIF.connection_stats(conn)

  @doc """
  Returns the compile-time options the linked SQLite library was
  built with, as a list of strings (`PRAGMA compile_options`).

  Useful to confirm features such as `ENABLE_FTS5` are present. Wraps
  `XqliteNIF.compile_options/1`. No telemetry is emitted.
  """
  @spec compile_options(conn()) :: {:ok, [String.t()]} | error()
  def compile_options(conn), do: XqliteNIF.compile_options(conn)

  @doc """
  Returns the version string of the linked SQLite C library.

  Needs no connection. Wraps `XqliteNIF.sqlite_version/0`. No
  telemetry is emitted.
  """
  @spec sqlite_version() :: {:ok, String.t()} | error()
  def sqlite_version, do: XqliteNIF.sqlite_version()

  @doc """
  Lists all databases attached to the connection as
  `Xqlite.Schema.DatabaseInfo` structs (`PRAGMA database_list`).

  Wraps `XqliteNIF.schema_databases/1`. No telemetry is emitted.
  """
  @spec schema_databases(conn()) :: {:ok, [Xqlite.Schema.DatabaseInfo.t()]} | error()
  def schema_databases(conn), do: retry_busy(conn, fn -> XqliteNIF.schema_databases(conn) end)

  @doc """
  Lists tables, views, and virtual tables as
  `Xqlite.Schema.SchemaObjectInfo` structs (`PRAGMA table_list`).

  `db_name` defaults to `"main"` and matches in any ASCII case; `:all` lists
  every attached database. Wraps `XqliteNIF.schema_list_objects/2`. No
  telemetry is emitted.
  """
  @spec schema_list_objects(conn(), String.t() | :all) ::
          {:ok, [Xqlite.Schema.SchemaObjectInfo.t()]} | error()
  def schema_list_objects(conn, db_name \\ "main") when is_binary(db_name) or db_name == :all,
    do: retry_busy(conn, fn -> XqliteNIF.schema_list_objects(conn, db_name) end)

  @doc """
  Returns column details for a table or view as
  `Xqlite.Schema.ColumnInfo` structs (`PRAGMA table_xinfo`), or
  `{:error, {:no_such_table, table_name}}` when no table or view has the name.

  Wraps `XqliteNIF.schema_columns/2`. No telemetry is emitted.
  """
  @spec schema_columns(conn(), String.t()) ::
          {:ok, [Xqlite.Schema.ColumnInfo.t()]} | error()
  def schema_columns(conn, table_name) when is_binary(table_name),
    do: retry_busy(conn, fn -> XqliteNIF.schema_columns(conn, table_name) end)

  @doc """
  Returns the foreign keys defined on a table as
  `Xqlite.Schema.ForeignKeyInfo` structs (`PRAGMA foreign_key_list`).

  Wraps `XqliteNIF.schema_foreign_keys/2`. No telemetry is emitted.
  """
  @spec schema_foreign_keys(conn(), String.t()) ::
          {:ok, [Xqlite.Schema.ForeignKeyInfo.t()]} | error()
  def schema_foreign_keys(conn, table_name) when is_binary(table_name),
    do: retry_busy(conn, fn -> XqliteNIF.schema_foreign_keys(conn, table_name) end)

  @doc """
  Returns all indexes on a table as `Xqlite.Schema.IndexInfo` structs
  (`PRAGMA index_list`), including those backing `PRIMARY KEY` and
  `UNIQUE` constraints.

  Wraps `XqliteNIF.schema_indexes/2`. No telemetry is emitted.
  """
  @spec schema_indexes(conn(), String.t()) ::
          {:ok, [Xqlite.Schema.IndexInfo.t()]} | error()
  def schema_indexes(conn, table_name) when is_binary(table_name),
    do: retry_busy(conn, fn -> XqliteNIF.schema_indexes(conn, table_name) end)

  @doc """
  Returns the columns of an index as `Xqlite.Schema.IndexColumnInfo`
  structs (`PRAGMA index_xinfo`), ordered by position in the index.

  Wraps `XqliteNIF.schema_index_columns/2`. No telemetry is emitted.
  """
  @spec schema_index_columns(conn(), String.t()) ::
          {:ok, [Xqlite.Schema.IndexColumnInfo.t()]} | error()
  def schema_index_columns(conn, index_name) when is_binary(index_name),
    do: retry_busy(conn, fn -> XqliteNIF.schema_index_columns(conn, index_name) end)

  @doc """
  Returns the `CREATE ...` SQL for a schema object as recorded in main's
  `sqlite_schema`, found by its exact name, or `{:ok, nil}` for an automatic
  index, which has none. A name no object in main carries, whatever its kind,
  answers `{:error, {:no_such_object, object_name}}`.

  Wraps `XqliteNIF.get_create_sql/2`. No telemetry is emitted.
  """
  @spec get_create_sql(conn(), String.t()) :: {:ok, String.t() | nil} | error()
  def get_create_sql(conn, object_name) when is_binary(object_name),
    do: retry_busy(conn, fn -> XqliteNIF.get_create_sql(conn, object_name) end)

  # Counts the list's proper prefix by hand: `length/1` raises on a list whose
  # tail is not a list, and this runs for the telemetry metadata before the
  # NIF, which is where a broken tail is answered with the type that stopped
  # the walk. `nil` and any other term count as no parameters.
  defp params_count(params), do: params_count(params, 0)

  defp params_count([_element | rest], counted), do: params_count(rest, counted + 1)
  defp params_count(_tail, counted), do: counted

  defp type_extensions(opts, allowed \\ [:type_extensions]) do
    with :ok <- judge_options(opts, allowed) do
      opts
      |> Keyword.get(:type_extensions, [])
      |> Xqlite.TypeExtension.validate_extensions()
    end
  end

  defp bad_element(position, term),
    do: %{reason: :bad_element, position: position, value_type: term_type(term)}

  @doc false
  # Public so the stream callbacks module validates through the same helper.
  @spec validate_cancel_tokens(term()) :: :ok | error()
  def validate_cancel_tokens(tokens) when is_list(tokens), do: walk_cancel_tokens(tokens, 1)
  def validate_cancel_tokens(nil), do: :ok

  def validate_cancel_tokens(token) do
    case XqliteNIF.is_cancel_token(token) do
      true -> :ok
      false -> {:error, {:invalid_cancel_tokens, bad_element(1, token)}}
    end
  end

  defp walk_cancel_tokens([], _position), do: :ok

  defp walk_cancel_tokens([token | rest], position) do
    case XqliteNIF.is_cancel_token(token) do
      true -> walk_cancel_tokens(rest, position + 1)
      false -> {:error, {:invalid_cancel_tokens, bad_element(position, token)}}
    end
  end

  defp walk_cancel_tokens(tail, _position) do
    {:error, {:invalid_cancel_tokens, %{reason: :improper_tail, value_type: term_type(tail)}}}
  end

  @doc false
  # The names the NIF gives a term's kind, so a refusal reads the same
  # whether Elixir or the NIF produced it. Public so the extension chain
  # names the kinds the same way.
  @spec term_type(term()) :: atom()
  def term_type(term) when is_atom(term), do: :atom
  def term_type(term) when is_bitstring(term), do: :binary
  def term_type(term) when is_float(term), do: :float
  def term_type(term) when is_function(term), do: :function
  def term_type(term) when is_integer(term), do: :integer
  def term_type(term) when is_list(term), do: :list
  def term_type(term) when is_map(term), do: :map
  def term_type(term) when is_pid(term), do: :pid
  def term_type(term) when is_port(term), do: :port
  def term_type(term) when is_reference(term), do: :reference
  def term_type(term) when is_tuple(term), do: :tuple

  @doc false
  # Public so the stream callbacks module emits this event through the same
  # producer, keeping one shape.
  @spec emit_cancel_honored(conn(), atom(), [reference()]) :: :ok
  def emit_cancel_honored(conn, operation, tokens) do
    emit(
      [:xqlite, :cancel, :honored],
      %{monotonic_time: Xqlite.Telemetry.monotonic_time()},
      %{conn: conn, operation: operation, tokens: tokens}
    )
  end
end
