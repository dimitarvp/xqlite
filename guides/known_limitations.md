# Known limitations

Every limitation xqlite documents, in one place: what happens, why, and
what to do instead. Where the rule is SQLite's own, the entry says so.
Limitations the [Gotchas](gotchas.md) guide already explains in full are
listed here with a one-line summary and a link.

## A read-only connection can still write

`Xqlite.open_readonly/1` and `Xqlite.open_in_memory_readonly/1` make the
connection's own database read-only. Four paths still write. Until the
library closes them, keep SQL you do not trust away from a read-only
connection's `ATTACH`, `VACUUM INTO` and `PRAGMA` statements with
`Xqlite.set_authorizer(conn, [:attach, :pragma])`. That deny stops some of
the library's own functions too. Denying `:pragma` stops `Xqlite.Pragma`,
`Xqlite.get_busy_timeout/1` and the schema functions that read PRAGMAs, all
but the three reads the [Security](security.md) guide lists:
`Xqlite.Pragma.get(conn, :journal_mode)` and `Xqlite.schema_columns/2`, for
example, answer `{:error, {:authorization_denied, %{code: 23, message: _}}}`.
Denying `:attach` stops `Xqlite.deserialize/4` with the same error.

### Through ATTACH

**What happens.** SQL on a read-only connection can attach another
database and write it:

- an `ATTACH` of a shared cache (`cache=shared`) that another connection
  of the same OS process opened read-write joins that connection's copy,
  and writes go into it; for a file, they reach the disk;
- on `Xqlite.open_in_memory_readonly/1`, an `ATTACH` of a file URI with
  `mode=rw` writes that file, and one with `mode=rwc` creates it first.

**Why.** SQLite decides an attached database's access from the `ATTACH`
itself. It compares the URI's `mode=` with the connection's own open flags,
and the flags of the in-memory read-only opener let `rw` and `rwc` through.
A shared cache keeps the access of the connection that opened it first.
xqlite checks only the connection's own database, once, when it opens.

**What to do.** Deny `:attach` with `Xqlite.set_authorizer/2` on a
read-only connection that runs SQL you do not control.

### Through `VACUUM INTO`

**What happens.** `VACUUM INTO` on `Xqlite.open_readonly/1` writes a copy
of the database into a new file. On `Xqlite.open_in_memory_readonly/1` a
plain path stays in memory and creates no file, but a `file:` URI with
`mode=rwc` creates the file, as an `ATTACH` does (above).

**Why.** SQLite writes the copy through an `ATTACH` of its own, and opens
that file for writing even on a read-only connection; the in-memory
opener's memory flag still keeps a plain path in memory.

**What to do.** Deny `:attach` with `Xqlite.set_authorizer/2`. SQLite asks
the authorizer about its own `ATTACH` too, so the statement answers
`{:error, {:authorization_denied, %{code: 23, message: _}}}` and writes
nothing. Denying `:pragma` does not stop it.

### Through `PRAGMA query_only = 0` and a journal-mode change

**What happens.** When a read-only open joins a shared cache that another
connection opened read-write, or uses a URI with `mode=memory`, SQLite
reports the database writable, and xqlite keeps the connection read-only
with `PRAGMA query_only = 1`. Two statements get past that: `PRAGMA
query_only = 0`, after which writes succeed, and a `PRAGMA journal_mode`
change, which changes the shared database's journal mode (a WAL file goes
back to a rollback journal). `Xqlite.restore/3` is rejected on such a
connection.

**Why.** `query_only` is a per-connection switch that any SQL on the
connection can turn off, and SQLite checks it only when a statement starts
a write transaction; a journal-mode change starts none.

**What to do.** Deny `:pragma` with `Xqlite.set_authorizer/2` on such a
connection, or give read-only connections a database no read-write
connection shares a cache with.

### Through a `mode=ro` URI on the read-write openers

**What happens.** `Xqlite.open/2` and `XqliteNIF.open/1` hand a `file:` URI
to SQLite as written. A URI with `mode=ro&cache=shared` joins a shared
cache that another connection opened read-write, and writes through it
succeed. The read-only openers set `query_only` in this case; these two do
not.

**Why.** SQLite drops the read-only flag of a connection that joins a
shared cache opened read-write, and `Xqlite.open/2` adds no read-only check
of its own.

**What to do.** Open a read-only connection with `Xqlite.open_readonly/1`,
not with a `mode=ro` URI.

## A PRAGMA stays applied when a syntax error follows it

**What happens.** A PRAGMA that SQLite applies while compiling
(`foreign_keys`, `query_only` and the other flag PRAGMAs, `busy_timeout`,
`cache_size`, `temp_store`) stays applied when the same statement then
fails with a syntax error, as in `PRAGMA foreign_keys = OFF garbage`: the
call answers `{:error, {:sql_input_error, _}}` and foreign-key enforcement
is off. Two such PRAGMAs do more than change a setting: a `temp_store` change
drops every TEMP table, and a `wal_autocheckpoint` write takes the WAL hook
from the library, so `Xqlite.register_wal_hook/3` subscribers hear no
more commits while `XqliteNIF.get_pragma/2` still reads the library's
threshold.

**Why.** It is SQLite's own order: its parser applies the PRAGMA before it
reaches the word that does not fit. A string holding a second statement
is another case: it is rejected with `{:error, :multiple_statements}` and
changes no setting.

**What to do.** Where you must run SQL you did not write, deny `:pragma`
with `Xqlite.set_authorizer/2`: SQLite asks the authorizer before it
applies a PRAGMA, so the setting stays as it was and the statement still
answers its syntax error.

## Three PRAGMAs switched inside a transaction are not in force

**What happens.** `fullfsync`, `checkpoint_fullfsync` and `cache_spill`
switched on or off inside a transaction read back as written, but SQLite
goes on syncing and spilling as before, after the transaction too. With
`cache_spill` switched off that way, a large write still puts pages on disk
before its commit.

**Why.** It is SQLite's own rule. The write sets a flag of the connection,
which is what a read answers. SQLite hands the flags to its pager, which
acts on them, in `setAllPagerFlags` (`sqlite3.c`), and that function does
nothing while a transaction is open. The end of the transaction does not
call it. The next write outside a transaction does, of one of the three, of
`synchronous` or of another on/off PRAGMA such as `foreign_keys`.

**What to do.** Write the three outside a transaction. If you wrote one
inside, write it again once the transaction has ended.

## Backup and restore

- On a shared cache, `Xqlite.restore/3` answers a lock another connection
  of the cache holds at once, as `{:error, {:database_locked, %{code: 262,
  message: _}}}`: SQLite asks no busy handler for a shared-cache table
  lock, and xqlite never waits on a locked answer. Run the restore again
  once the other connection is done, or open the connection without a
  shared cache.
- Inside your own transaction, `Xqlite.backup/3` and
  `Xqlite.backup_with_progress/4` answer a lock another connection holds on
  the destination at once, as `{:error, {:database_busy, %{retry:
  :transaction}}}`: the destination's connection is the backup's own and
  asks xqlite nothing, and inside a transaction xqlite reads such an answer
  as one that only a new transaction clears. Run the backup outside a
  transaction to wait for that lock as the busy settings say.
- SQLite copies nothing over a database with content that is in memory,
  temporary or in WAL mode when the source has another page size. The answer
  `{:error, {:page_size_mismatch, %{source_page_size: s,
  destination_page_size: d}}}` names both. For `Xqlite.restore/3` into a
  database in memory, load the bytes of the file, once checkpointed, with
  `Xqlite.deserialize/4`; for a backup, copy to a new file; or take the
  destination out of WAL mode first.

## Sessions and changesets

- [An apply turns `defer_foreign_keys` off](gotchas.md#an-apply-turns-defer_foreign_keys-off):
  SQLite's own rule; after an apply that answers a key error in such a
  transaction, the transaction can only roll back.
- [A session capture holds the net change since the attach](gotchas.md#a-session-capture-holds-the-net-change-since-the-attach):
  a capture clears nothing; ship changes with a new session per capture.
- [Delete sessions before the connection](gotchas.md#delete-sessions-before-the-connection):
  a session still referenced when its connection closes leaks one small
  object.
- Inside a transaction opened with a plain `Xqlite.begin/2`,
  `XqliteNIF.changeset_apply/3` answers a lock another connection holds at
  once, as `{:error, {:database_busy, %{retry: :transaction}}}`, even
  through `Xqlite.retry_busy/3`: the apply reads before it writes, and
  SQLite does not wait for the write lock once a transaction has read.
  Open the transaction with `Xqlite.begin(conn, :immediate)`.
- `XqliteNIF.changeset_apply/3` skips the changes for a table that the target's
  `main` database lacks, that has fewer columns there, or whose primary key is
  laid out differently there, under every strategy, and still answers `:ok`. It
  is SQLite's own rule (`sessionChangesetApply` in `sqlite3.c`), and the only
  trace is a line in SQLite's log, which `Xqlite.register_log_hook/2` sends you
  as `{:xqlite_log, %{code: 17, message: _, tag: _}}`. Compare the tables before
  you apply.
- A target table with no primary key is not skipped when the changeset's key is
  its first column alone: SQLite takes the table's rowid for that column, so
  the key becomes the rowid, every other value lands one column too early, and
  the apply can answer `:ok`. Give the target the same primary key.

## Values

- [Non-finite floats read back as sentinel atoms](gotchas.md#non-finite-floats-read-back-as-sentinel-atoms):
  the BEAM has no infinite float, so none can be bound either.
- [NaN is stored as NULL](gotchas.md#nan-is-stored-as-null): SQLite's own
  rule.
- [A non-finite `Decimal` is rejected](gotchas.md#a-non-finite-decimal-is-rejected-not-written-as-a-word),
  and so is a number whose plain form needs more than 6178 digits.
- [DateTimes stored with an offset sort lexically](gotchas.md#datetimes-stored-with-an-offset-sort-lexically-not-chronologically):
  store UTC at one precision, or use `Xqlite.TypeExtension.Instant`.
- [A keyword list stops at 2 048 parameters](gotchas.md#a-keyword-list-stops-at-2-048-parameters-write-for-more):
  above that, write `?` and bind a positional list.

## Streams

- [A stream row is a map](gotchas.md#a-stream-row-is-a-map-alias-columns-that-share-a-name):
  give columns that share a name an alias.
- [A stream needs exactly one statement](gotchas.md#a-stream-needs-exactly-one-statement).

## Transactions, cancellation and contention

- [Parallel writes on the BEAM](parallel_writes.md): a call that meets
  another connection's lock waits in its own process; the guide says which
  calls wait, which answer at once, and what each busy answer leaves.
- [A write cancelled while it runs rolls back the whole transaction](gotchas.md#a-write-cancelled-while-it-runs-rolls-back-the-whole-transaction):
  SQLite's own rule; a `BEGIN` you issued goes with it.
- [A write stopped by the `:length` limit can roll back the whole transaction](gotchas.md#a-write-stopped-by-the-length-limit-can-roll-back-the-whole-transaction):
  SQLite's own rule; ask `Xqlite.autocommit/1` after
  `{:error, {:too_big, %{code: 18, message: _}}}`.
- [Cancel tokens are single-use](gotchas.md#cancel-tokens-are-single-use):
  create a fresh token per operation.
- [`PRAGMA busy_timeout` read in SQL answers 0](gotchas.md#pragma-busy_timeout-read-in-sql-answers-0):
  read the wait with `Xqlite.get_busy_timeout/1`.
- [A shared handle serializes](gotchas.md#give-each-process-its-own-connection-a-shared-handle-serializes):
  open one connection per process.
- A `BEGIN` sent as SQL, through any function but a batch (`Xqlite.execute_batch/3`,
  `XqliteNIF.execute_batch/2`), is not checked the way `Xqlite.begin/2` is: while
  another process has a write of the same connection stepped but not finished, the
  `BEGIN` succeeds, SQLite takes that write into the new transaction, and a
  `ROLLBACK` then undoes rows the writer was told were written. Open transactions
  with `Xqlite.begin/2`, which answers `{:error, :statement_mid_run}` in that state.
- **A call waiting for another process's call on the same connection holds
  a dirty I/O thread.** A wait for a lock never does: a call that meets
  another connection's lock waits in its own process. But a connection used
  by several processes runs their calls one at a time, and a call waiting
  for the connection keeps one of the VM's dirty I/O threads (10 by
  default) until the call ahead of it ends, so long statements on a shared
  connection can fill them: with the default 10 threads, nine processes
  waiting for one connection behind a 1.5 s call stalled every other
  connection and file read in the node for 1.4 s, in 20 of 20 runs; eight
  stalled nothing. Give each process its own connection, or raise the
  count with the `+SDio` emulator flag.
- In rollback-journal mode, a write in autocommit mode whose commit meets
  readers is rolled back and run again from the start at each attempt, so
  a steady stream of new readers can keep it waiting for its whole busy
  budget: on the test machine one writer beside 4 steady readers made 21
  writes per second, against 1 696 while SQLite's wait inside the call kept
  new readers out. Use WAL mode, the default, or write inside
  `begin(conn, :immediate)` and `commit/1`: a commit that waits keeps its
  transaction and keeps new readers out until it succeeds. The
  [Parallel writes](parallel_writes.md#rollback-journal-mode) guide has the
  numbers.
- In rollback-journal mode, a write that has handed back rows, through
  `Xqlite.step/1`, `Xqlite.multi_step/3` or a stream, and a read-write blob
  commit when they end. If another connection reads the file at that
  moment, SQLite rolls the write back and the call that ended it answers
  `{:error, {:database_busy, %{retry: :none}}}` at once, without waiting.
  Run such writes inside a transaction, or use WAL mode.
- `Xqlite.last_insert_rowid/1` is SQLite's own value and keeps a rowid through a
  rollback: after a statement that inserted rows and then failed, or a
  rolled-back transaction, it can name a row the table no longer holds. Take the
  rowids an insert made from its `RETURNING` rows.
- A `RETURNING` write runs before its column names are checked again: when
  another connection, or for `Xqlite.stream/4` the same one, changes the table
  between the write's prepare and its first step so that the result columns
  change, `Xqlite.query/4` and `Xqlite.stream/4`
  answer `{:error, {:columns_changed, _}}`, or `{:column_name_not_utf8, _}`, after
  the write ran, and in autocommit mode it is committed. Nothing is lost, but a
  caller that retries on this error writes again: read the table first, or run
  such a write inside a transaction and roll back on this error.
- When SQLite declines `Xqlite.close/1`, the connection stays open as it was,
  with its hooks, its progress handler (progress hooks and cancel tokens) and
  its authorizer; only its prepared statements, streams and blobs are gone, as
  after any close. Only a statement or backup a loaded extension keeps open
  makes SQLite decline; close the connection again once the extension has
  released it.
- xqlite releases the handles the garbage collector frees on one release
  thread for all connections, or in a call on the handle's connection, before
  that call returns, and a release never waits on a lock. A write statement
  stopped after a step, a stream not read to its end, or a read-write blob
  that you leave to the collector commits its write, in autocommit mode, when
  it is released; when another connection holds a lock that commit needs (in
  rollback-journal mode, any reader of the file), SQLite rolls the write back
  at once, and only the connection's rollback-hook subscribers hear it, as
  `{:xqlite_rollback, %{tag: _}}`. A connection dropped without `close/1` runs
  its WAL checkpoint on the release thread, and sends the same message from
  there for a transaction it left open. A release finishes after the collection
  returns, so another connection can meet the handle's lock right after the
  collection. Finalize your write statements, close streams and blobs, and
  close connections with `close/1` yourself.
- A write statement stopped after a step (an `INSERT … RETURNING` whose rows
  you did not read to the end, through `prepare/2` or a stream) and a
  read-write blob keep their write uncommitted until they end, and in
  autocommit mode so does every write their connection makes meanwhile.
  `finalize/1`, `reset/1`, `XqliteNIF.stream_close/1` and
  `XqliteNIF.blob_close/1` end them and answer a commit that fails there.
  When `close/1` ends such a handle, no call answers: SQLite rolls the writes
  back, and only the connection's rollback-hook subscribers hear it, as
  `{:xqlite_rollback, %{tag: _}}`. End such handles yourself. A blob read,
  write or size call that meets a row its own connection has changed since the
  open ends the handle too: inside that call SQLite finalizes the blob's
  statement and drops the result (`blobReadWrite` in `sqlite3.c`). In autocommit mode that commits
  the connection's pending writes, or rolls them back when the commit fails,
  and the call answers code 4 either way.
- A statement, stream or blob that has started and not finished stops some schema
  changes on its own connection, which then answer
  `{:error, {:database_locked, %{code: 6, message: _}}}`. A write (a `RETURNING`
  write not read to its end, or a read-write blob) stops `CREATE INDEX` and
  `ALTER TABLE` with `ADD COLUMN`, `ADD CONSTRAINT` or
  `ALTER COLUMN … SET NOT NULL` on the table it writes. Any of them, a read of
  another table included, stops `ALTER TABLE … DROP COLUMN`. After a
  `DROP COLUMN` that a write stopped, every statement on the connection that uses
  a table answers `{:error, {:schema_changed, %{code: 17, message: _}}}`, or
  another error of the table without that column, until the write ends; the
  database itself is unchanged. These are SQLite's own rules and no wait
  helps: finish, reset or close the handle first, then change the schema.
- After a `ROLLBACK`, or a `ROLLBACK TO`, that undid a schema change, finalize or
  reset the connection's statements and close its streams before the next
  `CREATE INDEX`. A statement still reading a table that the rollback took away
  should end with
  `{:error, {:sqlite_failure, %{code: 4, extended_code: 516, message: _}}}`. A
  `CREATE INDEX` on the same connection, on any table, takes that mark off it.
  If the statement then opens its table again, as a join inside a recursive query does for each
  row, it reads whatever now lies in the lost table's place: it hands back the
  rows of a table created since, with no error, or answers code 11, a malformed
  database, when there is none. It is SQLite's own behaviour: a `CREATE INDEX`
  lets running statements finish (`sqlite3CreateIndex` and
  `sqlite3ExpirePreparedStatements` in `sqlite3.c`), also those the rollback had
  ended. The other schema statements leave the error in place.
- [After a blob call answers code 4, close the handle](gotchas.md#after-a-blob-call-answers-code-4-close-the-handle):
  SQLite has ended it; open a new one.

## Limits

- **SQLite runs on a large stack of its own, and four limits bound how deep SQL can
  go.** SQLite compiles SQL with C functions that call themselves, so deep SQL needs a
  lot of stack, the memory a thread uses for function calls. A stack that overflows ends
  the whole VM: no error comes back and no supervisor can help. The VM's dirty I/O
  threads, where xqlite runs SQLite, have a stack of 320 KB by default, which is too
  little. So xqlite gives each of these threads a second stack of 256 MB, on every
  platform it supports. A thread gets it at its first call on a connection and keeps it.

  The 256 MB are address space, not memory in use. The VM's ten dirty I/O threads take
  2.5 GB of addresses, which tools such as `ps` show as virtual size, and on Linux an
  ordinary query uses 8 to 16 KB of its stack. The exception is a VM started with `+Mlpm all`,
  which locks its memory: there all 256 MB of each stack are in use.

  The limits a connection opens with bound how much of that stack, and how much compile
  time, one statement can take:

  | Limit | xqlite | SQLite | The smallest SQL it rejects |
  |---|---|---|---|
  | `:expr_depth` | 200 | 1000 | a sum of 201 terms; 200 conditions joined with `OR` or `AND`; 200 nested function calls; 201 generated columns that each read the one before; a `count(*)` over a view of 200 `VALUES` rows |
  | `:compound_select` | 120 | 500 | 121 selects joined with `UNION`, `UNION ALL`, `EXCEPT` or `INTERSECT` |
  | `:trigger_depth` | 100 | 1000 | an `INSERT` that sets off a chain of 101 triggers |
  | `:like_pattern_length` | 2000 | 50000 | a `LIKE` or `GLOB` pattern of 2001 bytes, in the SQL or in a parameter |

  Past a limit the answer is `{:error, {:sqlite_failure, %{code: 1, extended_code: 1,
  message: _}}}`, and the connection stays usable. `:trigger_depth` also counts rows: a
  `DELETE` that cascades through 100 or more levels of rows in a table that refers to
  itself, such as a deep tree of comments, answers the same error until you open the
  connection with a higher limit, such as `limits: [trigger_depth: 1000]`. `IN` lists and
  the `VALUES` rows of an `INSERT` are not affected.

  Each limit counts one kind of depth, but the stack a statement needs grows with their
  product: subqueries, views and generated columns nested in each other, with a deep
  expression in each. The deepest statement we found within the four limits uses 69 MB.
  That is a measurement, not a proof. An extension you load runs on the same stack, and no
  limit bounds how deep its own C functions call themselves.

- **The system can refuse the stack: `:cannot_allocate_stack`.** The call then answers
  `{:error, {:cannot_allocate_stack, %{byte_size: 268_435_456, os_code: 12, message: _}}}`,
  where `os_code` is the operating system's own error number; 12 is Linux's "Cannot
  allocate memory". Linux with its default settings does not count the stacks as used
  memory. These settings can refuse them:

  - strict memory accounting (`vm.overcommit_memory=2`), which counts all 256 MB of each
    stack as used;
  - a limit on the address space or the data of the process: `ulimit -v` and `ulimit -d`,
    or `LimitAS` and `LimitDATA` in a systemd unit;
  - a limit on locked memory (`ulimit -l`) for a VM started with `+Mlpm all`.

  A container's memory limit does not: it counts only the part of a stack that was used.
  Loosen the setting, or start the VM with fewer dirty I/O threads: `+SDio 4` in `vm.args`
  needs 1 GB instead of 2.5 GB, and lets four calls into SQLite run at once instead of
  ten. Each thread asks for its own stack, so the same call can work on one thread and
  fail on another. In a quiet application a repeat mostly lands on the same thread. The
  next call on a refused thread asks again, so nothing needs a restart once the system has
  room.

  `Xqlite.commit/1` and `Xqlite.rollback/1` can answer this error too, and the transaction
  is then still open. Some calls never answer it: those that release something or end a
  run, such as `Xqlite.close/1`, `Xqlite.finalize/1`, `Xqlite.reset/1` and
  `Xqlite.clear_bindings/1`, and the reads `Xqlite.column_names/1`, `Xqlite.changes/1`,
  `Xqlite.total_changes/1`, `Xqlite.last_insert_rowid/1`, `Xqlite.autocommit/1` and
  `Xqlite.txn_state/2`. A call that answers this error did nothing.

- **A statement as deep as the limits allow compiles for seconds, and nothing interrupts a
  compile.** The deepest one we found, 713 KB of SQL, took about 8 seconds to compile on
  our test machine. A cancel sent after one second was answered when the compile ended,
  so a timeout that cancels comes late too. The statement also leaves the stack it used,
  up to 69 MB, in memory on its thread until the VM ends. If you run SQL that you did not
  write, a lower `:expr_depth` helps: at 100 the deepest statement took half a second and
  17 MB.

- **Raised limits can let SQL end the VM again.** Set a limit with the option `:limits` of
  `Xqlite.open/2` and `Xqlite.open_in_memory/1`, as in `limits: [expr_depth: 300]`, or
  later with `Xqlite.put_limit/3`. What we measured on Linux:

  | Limits | The deepest SQL we tried |
  |---|---|
  | `:expr_depth` 200, the other three at SQLite's own values | 88 MB of stack |
  | `:expr_depth` 300 | 160 MB of stack, 39 seconds to compile |
  | `:expr_depth` 400 | ended the VM: a chain of 398 views, each with 398 `BETWEEN` tests nested in each other |

  A chain of 1000 triggers or cascading keys alone uses under 2 MB, so raising
  `:trigger_depth` for one is safe. A single statement at `:expr_depth` 400 used 152 MB,
  because SQLite's `:parser_depth` limit, 2500 by default, stops it there; with that limit
  raised as well we calculate 280 MB, more than the stack holds. So raise `:expr_depth`
  only as far as your own SQL needs, leave `:parser_depth` alone, and raise neither on a
  connection that runs SQL or opens files you did not write.

- **A view that calls `rtreecheck()` on itself ends the VM if SQLite runs it. By default
  xqlite refuses every such view but a `TEMP` one.** `rtreecheck` is SQLite's check of an
  R-Tree table, and it reads the table it is given with a statement of its own. Give it a
  view of three or more columns whose own `SELECT` calls `rtreecheck` on that view, or two
  such views that name each other, and SQLite calls itself without an end. The stack is
  used up at any size, and no error comes back. No limit counts this kind of nesting.

  Every connection opens with SQLite's setting `trusted_schema` off. `CREATE VIEW` works
  then, and a read of the view answers `{:error, {:sqlite_failure, %{code: 1,
  extended_code: 1, message: _}}}`. So a view stored in a database file cannot do this.
  Two things bring it back:

  - The setting turned on, by the option `trusted_schema: true`, by `Xqlite.Pragma.put/3`,
    or by SQL that runs `PRAGMA trusted_schema = 1`.
  - A `TEMP` view. SQLite does not apply the setting to the views and triggers of a
    connection's own temporary database. No file holds them, but SQL that runs on the
    connection can create one.

  Nobody writes such a view by accident. So if a connection runs SQL you did not write,
  deny the statements that lead there:

  ```elixir
  :ok = Xqlite.set_authorizer(conn, [:pragma, :create_view, :create_temp_view])
  ```

  `:create_view` is in the list because `CREATE VIEW temp.v` counts as one. A deny of
  `:pragma` stops more than that PRAGMA; the
  [Security guide](security.md#restricting-untrusted-sql-the-authorizer) says what.

- **A database file with a deeper stored definition needs the option `:limits`.** SQLite
  reads the definitions in a file under the same limits. One `CHECK` of 200 conditions, or
  one view of 121 selects, makes `Xqlite.open/2` answer
  `{:error, {:cannot_execute_pragma, %{code: 11, pragma: "auto_vacuum", message: _}}}`,
  where 11 is SQLite's code for a malformed schema. If the file is not damaged, it opens
  with the limit raised. `Xqlite.open_readonly/1` opens it, and every statement
  that reads a table answers code 11 until `Xqlite.put_limit/3` raises the limit; an
  `ATTACH` of such a file answers the same. `Xqlite.deserialize/4` and `Xqlite.restore/3`
  read their source under the limits of your connection. They reject such an image or file
  with code 11, and replace nothing, until you raise the limit there.

  A definition that is deep only when it is used is not rejected: 300 views that each read
  the one before, 300 generated columns that each read the one before, or a chain of 150
  triggers. `Xqlite.restore/3` and `Xqlite.deserialize/4` answer `:ok` for a file or image
  that holds one, and its other tables read. Only a statement that uses the deep
  definition answers `{:error, {:sqlite_failure, %{code: 1}}}`.

- A `:sql_length` limit below 71 bytes, SQLite's own schema-table
  definition, or below the longest `CREATE` text of the connection's
  schemas, makes any statement that needs the schema answer SQLite's own
  error until the limit is raised: SQLite reads a schema under the
  caller's limit. A load (`Xqlite.deserialize/4`) on a connection whose
  schema SQLite has not read yet answers `{:error, {:sqlite_failure,
  %{code: 11, extended_code: 11, message: _}}}` under such a limit and
  replaces nothing. On any other connection
  the load can answer `:ok`, but it drops the schemas SQLite had read, and
  SQLite reads them again at your next statement that needs one, under your
  limit. That statement then answers the same error; raise the limit, and
  it reads the loaded tables.
- Inside a transaction, a `CREATE TRIGGER` that passes the `:schema` limit
  answers `{:error, {:sqlite_failure, %{code: 4, extended_code: 4, message: _}}}`,
  yet a `COMMIT` after it stores the trigger, which fires once the limit is
  raised. Only a rollback removes it: call `Xqlite.rollback/1`, or `Xqlite.rollback_to_savepoint/2`
  with a savepoint made before the statement. SQLite checks this limit when
  it loads the new object, after the statement wrote it to `sqlite_schema`,
  and it keeps no statement journal for this one statement, so nothing undoes
  the write (`sqlite3FinishTrigger` in `sqlite3.c`). In autocommit mode, and
  for every other `CREATE`, nothing stays stored.

## Deployment

- [Hot code upgrades are not supported](gotchas.md#hot-code-upgrades-are-not-supported-restart-the-node):
  restart the node to load a new xqlite.

## Elsewhere in these docs

- The README's [Known limitations](../README.md#known-limitations): a
  generated column's `default_value`, user-defined functions, and the
  limits SQLite itself sets (one writer per file, no network access, no
  row-level locks, no schemas).
- A raw `PRAGMA wal_autocheckpoint = N` statement takes the callback that WAL
  subscribers use, and `Xqlite.Pragma.get/2` and `XqliteNIF.get_pragma/2` keep
  answering the library's threshold while SQLite checkpoints at that N, or never
  for 0 or less; set the value with `Xqlite.Pragma.put/3` instead, as the
  README's [Transaction lifecycle hooks](../README.md#transaction-lifecycle-hooks)
  says.
- The authorizer decides on the action kind alone and can only deny, and a deny
  of `:function` answers an error with SQLite's code 1, not
  `:authorization_denied`: see
  [Restricting untrusted SQL](security.md#restricting-untrusted-sql-the-authorizer)
  in the Security guide.
