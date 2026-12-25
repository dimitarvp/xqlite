# Gotchas and sharp edges

This page is a catalogue of xqlite's *surprising-but-defined* behaviors — the
places where the library (or the SQLite engine underneath it) does something
correct that you might not predict from the API alone. None of these is a bug.
Each is stable, deliberate, and written down here so it never catches you out
mid-debugging: "surprising, but here is exactly what happens and what to do."

It is the DX-focused sibling of the [Security](security.md) guide. That page
owns the *threats* — arbitrary code execution through extensions, the
thread-safety and trust model, SQL injection, panic-freedom. This page owns the
*quirks*: value round-trips that change shape, sort orders that read oddly,
handles that leak if torn down in the wrong order. The two cross-reference each
other; when a sharp edge has a security dimension, this page points you there.

## Types and values

### Non-finite floats read back as sentinel atoms

A `REAL` value that is not a finite number does not come back as a float:

- `+Infinity` reads back as the atom `:positive_infinity`
- `-Infinity` reads back as the atom `:negative_infinity`
- `NaN` reads back as `nil`

```elixir
{:ok, conn} = Xqlite.open_in_memory()

{:ok, %{rows: [[value]]}} = XqliteNIF.query(conn, "SELECT 1e308 * 10", [])
value
#=> :positive_infinity
```

Why atoms, and not floats? A BEAM float is an IEEE 754 double, but the runtime
will not *construct* a non-finite one — there is no `+Inf`/`-Inf`/`NaN` term,
and the encoder that would build one rejects the value rather than returning it.
Mapping the non-finite cases onto atoms keeps a read on the ordinary `{:ok, _}`
path instead of turning a legitimate query into a raised exception.

You can only ever hit this on the **read** side. There is no way to *bind* a
non-finite float as a parameter — since the BEAM cannot hold one, one can never
reach the bind path — so `±Infinity` appears only as the result of SQL: SQL
that overflows the double range (`1e308 * 10`, the literal `9e999`, a `SUM()`
that runs past the maximum), or SQL that reads the text `Inf` as a number, in
any letter case and with or without a sign (`CAST('Inf' AS REAL)`,
`'-inf' + 0`). If a column can produce these, match the two atoms explicitly
before treating the value as a number.

`NaN` is the odd one out, and it connects to the next gotcha: you will not see a
sentinel atom for it, because SQLite converts a `NaN` to `NULL` *before* it ever
reaches xqlite's encoder — so a `NaN` reads back as `nil`, straight from the
NULL.

### NaN is stored as NULL

This one is **SQLite's** behavior, not xqlite's, but it surfaces through xqlite
so it belongs here. SQLite has only five storage classes — NULL, INTEGER, REAL,
TEXT, BLOB — and none of them is `NaN`. When a `NaN` would be written to (or
computed into) a column, SQLite stores `NULL` instead:

```elixir
{:ok, conn} = Xqlite.open_in_memory()
:ok = XqliteNIF.execute_batch(conn, "CREATE TABLE t (x REAL);")
{:ok, _} = XqliteNIF.execute(conn, "INSERT INTO t VALUES (9e999 - 9e999)", [])

{:ok, %{rows: [[type, value]]}} = XqliteNIF.query(conn, "SELECT typeof(x), x FROM t", [])
{type, value}
#=> {"null", nil}
```

So a round-trip through a `REAL` column cannot preserve `NaN`: it comes back
`nil` and `typeof` reports `"null"`. If you need a "not a number" marker that
survives storage, encode it yourself — a sentinel row, a companion boolean
column, or a TEXT tag. See
[SQLite — Datatypes](https://www.sqlite.org/datatype3.html) for the five storage
classes.

### A non-finite `Decimal` is rejected, not written as a word

`Xqlite.TypeExtension.Decimal` has the same problem one level up, and answers
it the other way. `Decimal` *can* hold `NaN` and the infinities, and
`Decimal.to_string/2` writes them as the words `"NaN"`, `"-NaN"`, `"Infinity"`
and `"-Infinity"` — text no later reader could tell apart from data somebody
stored on purpose. So the extension rejects them:

```elixir
{:ok, conn} = Xqlite.open_in_memory()
:ok = XqliteNIF.execute_batch(conn, "CREATE TABLE t (amount TEXT);")

{value, ""} = Decimal.parse("Infinity")

Xqlite.execute(conn, "INSERT INTO t VALUES (?1)", [value],
  type_extensions: [Xqlite.TypeExtension.Decimal])
#=> {:error, {:type_extension_refused,
#=>   %{position: 1, extension: Xqlite.TypeExtension.Decimal,
#=>     reason: {:non_finite, :infinity}}}}
```

The same rejection covers a number whose plain form would need more than 6178
digit characters, as `{:too_many_digits, %{digits: n, maximum: 6178}}`. Both
happen in Elixir, before any SQL runs, so the table is untouched. Round the
value, store its scientific form as your own TEXT, or keep a companion column
that says "this one was not a number".

### `length()` stops at the first interior NUL

xqlite hands you the *entire* stored TEXT value on read, interior NUL bytes
(`\0`) included — the read paths size every value with `sqlite3_column_bytes`,
so nothing is truncated. SQLite's own `length()` SQL function, however, is
C-string-based: for a text value it counts code points only up to the first NUL.
So `SELECT length(col)` and `byte_size/1` of the value you read back can
disagree:

```elixir
{:ok, conn} = Xqlite.open_in_memory()
:ok = XqliteNIF.execute_batch(conn, "CREATE TABLE t (s TEXT);")
{:ok, _} = XqliteNIF.execute(conn, "INSERT INTO t VALUES (?1)", ["a\0b\0c"])

{:ok, %{rows: [[len, s]]}} = XqliteNIF.query(conn, "SELECT length(s), s FROM t", [])
len            #=> 1   — SQLite counts only up to the first NUL
byte_size(s)   #=> 5   — xqlite returns the whole value
```

This is a SQLite behavior, not an xqlite one, so there is nothing to fix — but
it is worth knowing before you `ORDER BY length(...)`, size-check in SQL, or
trust `length()` as a byte count. (`length()` also counts code points rather
than bytes for multi-byte UTF-8; the interior-NUL rule is the one that surprises
people.) The SQLite docs are explicit: *"For a string value X, the length(X)
function returns the number of Unicode code points (not bytes) in input string X
prior to the first U+0000 character."* See
[SQLite — Core Functions](https://www.sqlite.org/lang_corefunc.html#length).

### DateTimes stored with an offset sort lexically, not chronologically

`Xqlite.TypeExtension.DateTime` stores a `DateTime` as ISO 8601 TEXT via
`DateTime.to_iso8601/1`, which **writes the original UTC offset** (`...Z`,
`...+02:00`, and so on). Reading it back gives you the same instant as a UTC
`DateTime` — the offset itself is applied and then dropped. But when rows
carry *different* offsets, an `ORDER BY` on that column sorts the strings
lexically — and lexical order is not chronological order:

```text
"2024-06-01T23:00:00+00:00"   # 2024-06-01 23:00 UTC
"2024-06-02T00:00:00+02:00"   # 2024-06-01 22:00 UTC — one hour EARLIER
```

`ORDER BY ts ASC` returns the first row before the second, because the date
field `06-01` sorts ahead of `06-02` — yet the second instant is chronologically
*earlier*. Only the sort is affected; reading either value back gives you the
instant you stored, as a UTC `DateTime`.

If you need `ORDER BY` to be chronological, store a sort-stable form:

- **UTC-normalize before storing, at one precision**, so every value carries
  the same offset (`...Z`) and the same number of fraction digits
  (`DateTime.truncate(dt, :second)` on every value). A value with a fraction sorts ahead of one
  without in the same second, `"...00:00:00.500000Z"` before
  `"...00:00:00Z"`, because `.` sorts before `Z`. Once all rows share one
  offset and one precision, lexical order *is* chronological.
- **Use `Xqlite.TypeExtension.Instant`**, which stores a `DateTime` as an int64
  nanosecond count since the Unix epoch. Integers sort numerically, which is
  always chronological. (`Instant` is encode-only — it deliberately has no
  decode, because a stored integer is indistinguishable from any other integer,
  so read-side conversion back to a `DateTime` is yours to do.)

### A keyword list stops at 2 048 parameters; write `?` for more

SQLite resolves a parameter name by walking the statement's own list of
names, one string comparison per name (`sqlite3_bind_parameter_index`). xqlite
does not call that for each key: it reads the statement's names into a map
once per call and binds by index. Reading the name at one index is itself a
walk of the same list, so the map's cost grows faster than the number of
names — 7.1 ms at 2 048 parameters on one machine. A keyword list is
therefore taken only on a statement of at most 2 048 parameters; above that
it is rejected with
`{:error, {:too_many_named_parameters, %{count: n, limit: 2048}}}` before any
value is read. A positional list has no such cap: it binds each value
straight at its index.

The map is not the whole cost. SQLite's own prepare of SQL holding that many
names costs about twice as much, grows the same way, and no parameter list
avoids it: 14 ms at 2 048 names, 193 ms at 8 192 and 3 023 ms at 32 766. The
same statement written with bare `?` prepares in 1.0, 4.7 and 20.7 ms. For a
statement with thousands of parameters, write `?` and bind a positional list.

### A double-quoted name that is no column is an error

In SQL, single quotes hold a text and double quotes hold a name. SQLite as it
ships forgives the mix-up: a double-quoted word that matches no column is read
as a text. xqlite's bundled SQLite is built with `SQLITE_DQS=0`, which turns
that off, so a mistyped name is an error:

```elixir
{:ok, conn} = Xqlite.open_in_memory()
:ok = Xqlite.execute_batch(conn, "CREATE TABLE users (name TEXT)")

{:error, {:sql_input_error, details}} = Xqlite.query(conn, ~s|SELECT "nmae" FROM users|)
Map.delete(details, :message)
#=> %{code: 1, offset: 7, sql: "SELECT \"nmae\" FROM users"}
```

`details.message` is SQLite's own text, which ends with a hint: "should this be
a string literal in single-quotes?".

Without the flag that query returns the text `nmae` once per row, and
`CREATE INDEX i ON users("nmae")` builds an index on a constant and returns
`:ok`. One place still reads a double-quoted word as a text, because SQLite's
grammar does so whatever the flag says: the word after `DEFAULT` in a column
definition (`b TEXT DEFAULT "word"`).

A database file made by another program can hold such a text in its stored
schema. The file opens and its tables read and write, but:

- a view that holds such a text returns an error when it is queried, and a
  trigger that holds one when it fires. The reason is `:sqlite_failure`, not
  `:sql_input_error`: the text is not in the statement you sent, so SQLite has
  no offset to give.
- while such a text stands in a `CHECK` or an index, `VACUUM` and
  `Xqlite.enable_strict_table/2` return an error.
- while one stands anywhere in the stored schema, `ALTER TABLE` with `RENAME`
  or `DROP COLUMN` returns an error, on every table. Its message names the
  object: `error in index i: no such column: "none" ...`.

To repair such a file, drop each view, trigger and index that holds such a text
and create it again with single quotes; for a `CHECK`, create the table again
under a new name, copy the rows, drop the old table and rename the new one.
SQLite does not look up the names in the body of a view or a trigger when it is
created, so one created today with a wrong name in it, quoted or bare, is
stored and returns these errors later.

SQLite's own page calls the fallback a misfeature and recommends the flag:
*"Application developers are encouraged to compile using -DSQLITE_DQS=0 in
order to disable the double-quoted string literal misfeature by default."* See
[SQLite — Quirks, Caveats, and Gotchas](https://www.sqlite.org/quirks.html#dblquote).

### `unsafe use of …`: a view or a trigger cannot call every function

A function that works in your own SQL can be refused in a view or a trigger. Here
`my_slug` is a function of an extension the connection has loaded:

```elixir
:ok = Xqlite.execute_batch(conn, "CREATE VIEW slugs AS SELECT my_slug(title) AS slug FROM posts")

Xqlite.query(conn, "SELECT my_slug(title) FROM posts")
#=> {:ok, %Xqlite.Result{...}}

Xqlite.query(conn, "SELECT slug FROM slugs")
#=> {:error, {:sqlite_failure, %{code: 1, extended_code: 1, message: "unsafe use of my_slug()"}}}
```

Every xqlite connection opens with SQLite's setting `trusted_schema` off. SQLite then lets
the stored schema call only functions that are marked as safe for that. Refused in a view
and in a trigger are:

- the functions of an extension, unless the extension marks them as safe;
- the full-text operator `MATCH`, and `bm25`, `highlight`, `snippet`, `offsets` and
  `matchinfo`. The message for the first is `unsafe use of MATCH()`;
- PRAGMA functions such as `pragma_table_info`, and `fts5vocab` tables. The message is
  `unsafe use of virtual table "pragma_table_info"`.

An extension's function is refused in a `CHECK`, a default, a generated column and an
index too. A default fails at the `INSERT` that uses it; the other three fail when you
create them. If a database holds such a `CHECK` or index from before, a write to that table
fails, and so do `VACUUM` and `ALTER TABLE` on every table.

What to do:

- If you wrote the schema, or trust whoever did, turn the setting on when you open:
  `Xqlite.open(path, trusted_schema: true)`. On a connection that is open,
  `Xqlite.Pragma.put(conn, :trusted_schema, true)` does the same. Such a connection trusts
  every schema it opens; the [Security](security.md) guide says what that means.
- For an FTS5 table named `docs`, write `FROM docs('word')` or `WHERE docs = 'word'` in the
  view or trigger, instead of `WHERE docs MATCH 'word'`. Both work with the setting off.
- If the extension is yours and the function is safe for anyone to call, register it with
  the flag [`SQLITE_INNOCUOUS`](https://www.sqlite.org/c3ref/c_deterministic.html).
- Create the view or trigger as `TEMP`. SQLite does not apply the setting to those, and
  they last as long as the connection.

## Streaming

### A stream row is a map: alias columns that share a name

`Xqlite.stream/4` hands each row back as a map keyed by column name, and a
map cannot hold two entries under one key. A statement whose column names
repeat is therefore rejected when the stream opens, before any row is read:

```elixir
Xqlite.stream(conn, "SELECT a.id, o.id FROM accounts a, orders o")
#=> {:error, {:duplicate_column_name, "id"}}

Xqlite.stream(conn, "SELECT a.id AS account_id, o.id AS order_id FROM accounts a, orders o")
#=> a stream over %{"account_id" => _, "order_id" => _}
```

The name in the error is the first one that repeats, in SQLite's own order.
A join of two tables that share a column is the usual way to hit this, but
SQLite also names a column that has no name of its own after the text that
produced it, so `SELECT 1, 1` and `SELECT ?, ?` repeat as well. Give each
column an alias and the statement streams.

`Xqlite.query/4` and the raw stream functions (`XqliteNIF.stream_open/3` and
friends) answer rows as lists, so they keep both values and take any names.

### Mid-stream errors surface via `:on_error`

`Xqlite.stream/4` fetches rows lazily, so a failure can land *mid-stream* — an
invalid-UTF-8 TEXT value in row three, the connection lost half-way through.
Because `Stream.resource/3` cannot hand an error back to the consumer as a
return value, xqlite makes you choose how such a failure is surfaced, through
the `:on_error` option. The choice also fixes the stream's **element shape**:

- **`:raise`** (the default) — the happy path yields raw row maps; a mid-fetch
  error raises `Xqlite.StreamError`, whose `:reason` field holds the structured
  error term. A broken read can never masquerade as a completed stream.
- **`:halt`** — the happy path yields raw row maps; a mid-fetch error is logged
  and the stream stops. This mode is **lossy**: the result set is silently
  truncated and the consumer receives no error signal, so `Enum.to_list/1`
  cannot tell a complete run from one that aborted at row three. Reach for it
  only when a partial result is genuinely acceptable.
- **`:emit_error`** — a uniformly tagged stream: every row arrives as
  `{:ok, row}`, and a failure arrives as a single terminal `{:error, reason}`
  before the stream ends.

Whichever mode you pick, the rows read before the failing one are delivered
first, whatever the `:batch_size`. Only the failing row and everything after
it are never read. A cancellation is the one exception: signalling a token
from `:cancel_tokens` throws away the rows read in the batch it lands in,
along with the rest of the result set.

`:emit_error` is the mode to use when you want to handle failure inside the
pipeline rather than with a `try`:

```elixir
case Xqlite.stream(conn, "SELECT id, name FROM users", [], on_error: :emit_error) do
  {:error, reason} ->
    {:error, reason}

  stream ->
    stream
    |> Enum.reduce_while([], fn
      {:ok, row}, acc -> {:cont, [row | acc]}
      {:error, reason}, acc ->
        {:halt, {:error, {:stream_failed, %{reason: reason, rows: Enum.reverse(acc)}}}}
    end)
    |> case do
      {:error, _} = error -> error
      rows -> {:ok, Enum.reverse(rows)}
    end
end
```

The `case` matters: when the statement cannot be prepared (a missing
table, an unsupported option) `Xqlite.stream/4` returns a plain
`{:error, reason}` instead of a stream, so piping straight into `Enum`
would raise. An unsupported `:on_error` value returns
`{:error, {:invalid_on_error, value}}` at stream open — before any row is
fetched — like any other setup failure.

### A stream needs exactly one statement

`Xqlite.stream/4` compiles its SQL by the same rule as `Xqlite.prepare/2`
and `Xqlite.query/4`. SQL that holds no statement at all — an empty
string, whitespace, only comments — is a setup failure,
`{:error, :no_statement}`, not a stream
that yields nothing. Build the string dynamically and it can come out
empty, so match the result rather than assuming an enumerable. A second
statement after the first is `{:error, :multiple_statements}`; a trailing
comment, extra semicolons and whitespace are fine.

## Resource lifecycle

### Cancel tokens are single-use

A cancellation token (`Xqlite.create_cancel_token/0`) wraps a flag that is set
**once** and never reset. `Xqlite.cancel_operation/1` flips it to "cancelled,"
and it stays that way for the life of the token — signalling twice is
idempotent, but there is no un-signal. So a token you have already signalled is
*spent*: hand it to another cancellable operation and that operation is
cancelled before its statement runs, so it does no work at all — unless the
statement is already mid-run, as the next section explains.

```elixir
{:ok, token} = Xqlite.create_cancel_token()
:ok = Xqlite.cancel_operation(token)

# Reusing the SAME, already-signalled token cancels the next op at once:
Xqlite.query(conn, "SELECT * FROM big_table", [], cancel_tokens: token)
#=> {:error, :operation_cancelled}
```

A stream makes this louder, because `Xqlite.stream/4`'s `:cancel_tokens` are
handed to *every* fetch the stream makes, not just the first. So a signal ends
whichever batch it lands in — the stream stops there and its statement is
finalized — and a token you have already signalled kills the *next* stream on
its very first fetch, before a single row comes back. A `Repo.stream` retry
that reuses one token looks like an empty result set with no obvious cause.

```elixir
{:ok, token} = Xqlite.create_cancel_token()
:ok = Xqlite.cancel_operation(token)

conn
|> Xqlite.stream("SELECT * FROM big_table", [], cancel_tokens: token)
|> Enum.to_list()
#=> raises Xqlite.StreamError with reason: :operation_cancelled
```

The rule is simple: **create a fresh token per cancellable operation.** A token
is cheap; do not cache one and reuse it across calls. (Passing a *list* of
tokens to one cancellable op is a separate, supported feature — OR-semantics
across several live tokens — and unrelated to reuse; each token in the list is
still single-use.)

A cancel token *is* an Erlang reference, and so is any other reference, so
Elixir alone cannot tell one from the other — the NIF is asked instead
(`XqliteNIF.is_cancel_token/1`). Every entry point that takes tokens checks
before it does any work: anything that is not a live token, a plain
`make_ref()` and `:bogus` alike, and any list holding one, answers
`{:error, {:invalid_cancel_tokens, rejection}}`, where `rejection` is
`%{reason: :bad_element, position: n, value_type: type}` naming the
one-based position of the element that is no token and the kind of term it
is, or `%{reason: :improper_tail, value_type: type}` for a list whose tail
stops being one part-way through. `Xqlite.stream/4` answers it at stream
open, the others at the call. The raw `XqliteNIF` functions take a list and
nothing else: they answer the same map, and a term that is no list at all
as `%{reason: :not_a_list, value_type: type}`.

### A write cancelled while it runs rolls back the whole transaction

A token that is already signalled when a cancellable call starts cancels the
call before its statement runs, as long as that statement has not started:
the one-shot calls such as `Xqlite.execute/4` with `:cancel_tokens`,
`Xqlite.multi_step/3` on a statement not started or finished, and
a stream's first fetch. Nothing is written then, and a transaction you opened
stays as it was. A statement already mid-run is stepped, and so is every
statement once it starts: a signal takes effect at SQLite's next progress
check, and SQLite
does not check on a clock. It checks at certain jumps (the bottom of a loop,
a trigger's entry, the end of a statement's setup) and at the end of every
step, once at least 8 VM instructions have run since the last check, counting
across runs of the same prepared statement. A one-row `UPDATE` run through a
one-shot call is first checked after it has ended; a signal that lands then
changes nothing, and the call answers its normal result with the write in
place. SQLite also checks while it compiles a statement, but xqlite lets the
compile finish: a signal during a long compile takes effect once the
statement runs. A signal also ends a wait for a lock another connection
holds: the call waits in your process, between attempts, and its tokens are
read before each sleep and before each attempt, so the call answers
`{:error, :operation_cancelled}` within one sleep, with nothing of it run.

A signal that stops a write while it runs undoes more than that statement.
SQLite rolls back the whole transaction, a `BEGIN` you issued included, and
turns autocommit back on: every statement you run afterwards commits on its
own, and a later `Xqlite.commit/1` or `Xqlite.rollback/1` answers
`{:error, :no_transaction}`. `Xqlite.autocommit/1` tells you whether the
transaction survived. A cancelled read rolls back nothing.
`Xqlite.execute_batch/3` also reads its `:cancel_tokens` between
statements, so a signal stops a batch of short statements before the next
one starts. SQLite rolls back nothing there: the statements before it stay
committed in autocommit mode, the library rolls back a transaction the batch
opened itself, and a transaction you opened before the call stays open. Rows
that a `RETURNING` write handed out before the cancel, through
`Xqlite.multi_step/3` or a stream, describe changes the cancel
took back.

### A write stopped by the `:length` limit can roll back the whole transaction

A write in which SQLite builds or reads a value over the connection's `:length`
limit (one billion bytes unless `Xqlite.put_limit/3` lowers it) answers
`{:error, {:too_big, %{code: 18, message: _}}}`, as
`INSERT INTO t VALUES (zeroblob(2000))` does under a limit of 1000. What SQLite
then undoes depends on the write:

- A write that SQLite keeps a statement journal for, such as an `INSERT` of
  several rows, is undone alone. Your transaction stays open with everything
  before that write in it.
- A write without one, such as an `INSERT` of one row or an `UPDATE` of one row
  by its key, takes the whole transaction with it, as a cancelled write does.
  Autocommit is on again, and a later `Xqlite.commit/1` or `Xqlite.rollback/1`
  answers `{:error, :no_transaction}`.

SQLite chooses which writes get a journal, so ask `Xqlite.autocommit/1` after
this error. A parameter over the limit is another case: it answers
`{:error, {:value_too_large, _}}` before the statement runs and undoes nothing.

### A failed commit leaves the transaction open

SQLite keeps the transaction open when a `COMMIT` fails on a deferred
foreign key that is still broken, on a lock another connection holds, or on
a write of the same connection that is still mid-run. `Xqlite.commit/1`
answers the error —
`{:constraint_violation, %{kind: :constraint_foreign_key}}`,
`{:database_busy, %{retry: :call}}` once the busy settings give up, or
`:statement_mid_run` — and rolls
nothing back: the writes and the locks stay, and no
`{:xqlite_rollback, %{tag: _}}` message is sent. Repair and commit again, or
call `Xqlite.rollback/1`. `Xqlite.autocommit/1` answers `{:ok, false}` while
the transaction is open.

```elixir
# child.parent_id is a DEFERRABLE INITIALLY DEFERRED foreign key to parent.id
:ok = Xqlite.begin(conn)
{:ok, %Xqlite.Result{changes: 1}} = Xqlite.execute(conn, "INSERT INTO child (parent_id) VALUES (7)")
{:error, {:constraint_violation, %{kind: :constraint_foreign_key}}} = Xqlite.commit(conn)
{:ok, %Xqlite.Result{changes: 1}} = Xqlite.execute(conn, "INSERT INTO parent (id) VALUES (7)")
:ok = Xqlite.commit(conn)
```

`:statement_mid_run` is no lock, so a retry answers it again until the
statement is run to its end, reset or finalized, or the blob is closed. A
constraint error inside the transaction, under the default `ABORT`, undoes
only its own statement. `Xqlite.close/1` rolls an open transaction back and
sends `{:xqlite_rollback, %{tag: _}}` to the rollback subscribers.

### Delete sessions before the connection

Prepared statements, streams, incremental blobs, and sessions each hold a handle
*into* their connection's SQLite state. Closing the connection first is fine for
the first three: `Xqlite.close/1` finalizes every statement, stream and blob
still open on the connection and then frees the `sqlite3` handle. Afterwards
those handles answer `{:error, :connection_closed}` to any operation, and
`Xqlite.finalize/1`, `XqliteNIF.stream_close/1` and `XqliteNIF.blob_close/1`
answer `:ok`.

A live **session** is the one exception: closing the connection while a session
handle is still referenced leaks the (small) session object, because xqlite will
not risk tearing it down against a database that has already been freed. That
leak does not grow without bound — it is one object per mis-ordered teardown,
reclaimed when the OS process exits — but in a long-lived system that churns
connections it is a slow drip worth designing out. Call
`XqliteNIF.session_delete/1` before `Xqlite.close/1`.

This is the DX face of a lifecycle rule the [Security](security.md) guide covers
in full under "Resource lifecycle: what close cleans up, and what it cannot" —
see there for the mechanism and the surrounding trust model.

### A session capture holds the net change since the attach

A capture — `XqliteNIF.session_changeset/1` or `session_patchset/1` — clears
nothing, so shipping every changeset of one session to the same replica ships
again each earlier change that still has a net effect: `:abort` answers
`{:error, {:sqlite_failure, %{code: 4, extended_code: 4, message: _}}}` and
applies nothing when the later capture holds such a change, and `:ok` when it
holds none; `:omit` skips a later update of a row shipped before; and a row
inserted, shipped and then deleted is never deleted on the replica, since no
capture holds a row with no net change. Ship changes in rounds with a new
session per capture (`XqliteNIF.session_delete/1`, `XqliteNIF.session_new/1`,
`XqliteNIF.session_attach/2`); a write made between the capture and the new
attach reaches no capture.

### An apply turns `defer_foreign_keys` off

`XqliteNIF.changeset_apply/3` turns the connection's `defer_foreign_keys` off
under every strategy, as SQLite does at the end of every apply. In a
transaction that turned it on and holds a row breaking an immediate foreign
key, an apply that answers the key error leaves a transaction that can only
roll back: after the missing parent row is added, `COMMIT` still answers
`{:error, {:constraint_violation, %{kind: :constraint_foreign_key}}}` while
`PRAGMA foreign_key_check` lists nothing.

### After a blob call answers code 4, close the handle

Once SQLite has ended a blob handle — a read, write or size call met its
changed row, a reopen failed, or a transaction or savepoint rolled back while
it was open (any rollback for a read-write handle, even one opened before the
`BEGIN` that wrote nothing; a rollback that undid a schema change for a
read-only one) — every read, write, size and reopen answers
`{:error, {:sqlite_failure, %{code: 4, extended_code: _, message: _}}}`. Close
it with `XqliteNIF.blob_close/1` and open a new one.

## Concurrency and busy handling

### A busy policy's two ceilings bound one call's wait

`Xqlite.set_busy_policy/2` takes two independent give-up ceilings, and both
are scoped to the wait of one call: each starts again for every call that
meets a lock.

- **`:max_retries`** caps how many times the call runs again after a busy
  answer.
- **`:max_elapsed_ms`** caps the wall-clock time the call spends waiting.
  Its clock starts at the call's first busy answer — it is *not* an
  absolute ceiling measured from when the policy was installed — and no
  sleep runs past it: the last sleep is cut to what is left.

The effective budget of one call is whichever fires first: roughly
`sleep_ms × max_retries`, capped at `max_elapsed_ms`. A long-lived, pooled
connection — the always-open handles an Ecto-style adapter keeps — gets its
full budget on *every* call that waits, no matter how long it has been open.
The wait runs in the calling process, so a long budget costs that process's
time and nothing else. Size `:max_retries` and `:sleep_ms` to the retry
count and per-attempt pause you want, and `:max_elapsed_ms` as the hard
wall-time cap per call.

```elixir
# 1000 retries × 5 ms is the retry budget; max_elapsed_ms caps it at 400 ms of
# wall time per call. The clock starts at each call's first busy answer, so this
# behaves identically whether the connection is fresh or has been open for hours.
:ok = Xqlite.set_busy_policy(conn, max_retries: 1_000, max_elapsed_ms: 400, sleep_ms: 5)
```

### `PRAGMA busy_timeout` read in SQL answers 0

SQLite has exactly **one** busy-handler slot per connection, and xqlite
takes it on every connection as the connection opens: the busy policy
(`Xqlite.set_busy_policy/2`), the busy observers
(`Xqlite.register_busy_observer/3`) and the busy timeout all live behind
that one callback, which answers SQLite at once so that a call waits in its
own process. SQLite zeroes the timeout it stores whenever another callback
holds the slot, so `PRAGMA busy_timeout` read in SQL answers `0` on every
connection. `Xqlite.get_busy_timeout/1` answers the wait the connection
keeps, and so do `Xqlite.Pragma.get(conn, :busy_timeout)` and
`XqliteNIF.get_pragma(conn, "busy_timeout")`.

Writing works every way. `Xqlite.put_busy_timeout/2`, `open/2`'s
`:busy_timeout`, `Xqlite.Pragma.put(conn, :busy_timeout, ms)`,
`XqliteNIF.set_pragma(conn, "busy_timeout", ms)` and a
`PRAGMA busy_timeout = N` sent as SQL, in any spelling, all set the wait the
connection keeps. For the PRAGMA, SQLite applies the value as it compiles
the statement and puts its own sleeping handler in the slot; xqlite takes
the slot back with the new value in the same call, before the next
statement runs, so the wait still happens in the calling process. The
statement's own row answers `N`, and a value of `0` or less means no wait.
Like every PRAGMA SQLite applies while compiling, the write takes effect
even when a syntax error follows it in the same statement, as in
`PRAGMA busy_timeout = 7 garbage`, which answers
`{:error, {:sql_input_error, _}}` and still sets the wait (see
[Known limitations](known_limitations.md#a-pragma-stays-applied-when-a-syntax-error-follows-it)).
A deny of `:pragma` (`Xqlite.set_authorizer/2`) stops every form that sends
the PRAGMA with the authorization error; `put_busy_timeout/2` sends none and
still works.

### The WAL autocheckpoint pins the connection

In WAL mode, xqlite's emulated autocheckpoint runs a passive checkpoint —
real file I/O — inside its WAL hook on the committing thread, with the
connection's mutex held, so while it runs *other operations on the same
connection wait*. It is not a bug; it is simply where SQLite invokes the
callback. It is called out because a large checkpoint can make a *shared*
connection feel stalled to its other callers. A busy wait does not pin the
connection: a call that meets another connection's lock sleeps in its own
process between attempts and holds the mutex only while an attempt runs.
The [Security](security.md) guide's "Thread-safety model" section is the
canonical home for this — it explains the per-connection mutex model this
case sits inside.

### A hook message costs time in the call that causes it

A hook message is built and sent inside the call that causes it, and costs
that call about one microsecond. Two hooks can send a great many:

- The update hook sends one message for every changed row to every
  subscriber. On one machine, one `INSERT` of a million rows into an
  in-memory database took 0.10 s with no subscriber and 1.1 s with one.
- The progress hook's `:every_n` decides how many callback runs make one
  message. On the same machine, a recursive count to a million took 0.07 s
  with no subscriber and 1.7 s with one at `every_n: 1`, which sent
  2.1 million messages.

With no subscriber, a hook costs nothing that was measured. So unregister a
subscriber you no longer need, and leave `:every_n` at its default of 1000
or higher unless you need a message for every tick.

### Give each process its own connection — a shared handle serializes

Every operation that touches a connection runs on the BEAM's *dirty* schedulers:
the heavy ones (`query`, `execute`, `stream`, blob read/write, session and
changeset work, `backup`, `serialize`, …) *and* the cheap state readers
(`changes/1`, `total_changes/1`, `db_path/1`, `autocommit/1`,
`txn_state/2`, …). The readers are sub-microsecond in the intended usage,
but they take the connection mutex and so can block; keeping them on a dirty
scheduler means a slow operation on a shared handle never ties up a *normal*
scheduler, so the VM's normal-scheduler latency is protected however connections
are used. A handle the garbage collector frees, and a connection dropped without
`close/1`, are released on xqlite's release thread or by the call that holds the
connection, never on a normal scheduler. There are three exceptions, all in the
destructor of a dropped connection, which runs on a normal scheduler: it first
removes the WAL, progress, update and commit callbacks, which point into the
connection's own memory (each removal only clears a pointer inside SQLite); it
closes the connection itself when a panic has left the connection's lock
poisoned; and it closes the connection itself when the release thread has
stopped. Those two closes run with the rollback callback off as well, so no
subscriber hears a transaction they roll back.

The intended usage is still **one connection per process** — a pool of
independent handles, which is exactly how the Ecto adapter uses xqlite. If you
instead *share a single connection handle across processes*, every call to it is
serialized by that connection's mutex (by design). The sharp edge that remains:
if one process is mid-way through a slow operation on the shared handle, another
process calling even a trivial reader on the same handle **blocks for the slow
operation's entire duration**. That block now sits on a dirty scheduler rather
than a normal one, so it no longer degrades unrelated normal-scheduler work — but
the caller still waits, and it holds one of the VM's dirty I/O threads (10 by
default; the `+SDio` emulator flag sets the count) while it waits. A call waiting
for a lock another connection holds does not: it waits in its own process, between
attempts, and no call keeps the connection while it waits for a lock. Every other
connection and the VM's file operations use the same threads, so once that many
callers wait for busy shared connections at once, calls on other connections and
file reads wait too: with the default 10 threads, nine processes waiting for one
connection behind a 1.5 s call stalled every other connection and file read in the
node for 1.4 s. Keep the processes that share one connection below the dirty I/O
thread count, or raise the count with `+SDio`.

The transaction belongs to the connection, not to the process that began it: when
that process exits or crashes, the transaction stays open, every later statement on
the connection, from any process, runs inside it, a write answering as it would in
autocommit mode, and `Xqlite.close/1` rolls it all back. `Xqlite.autocommit/1`
answers `{:ok, false}` while it is open; any process that shares the connection can
end it with `Xqlite.commit/1` or `Xqlite.rollback/1`.

The fix is the design: don't share a connection handle between processes for
concurrency. Open one connection per process (or use a pool of independent
handles). If you genuinely must share a handle, treat *every* call on it —
including the cheap readers — as something that can block for as long as the
longest operation currently running on that connection.

## Memory and binaries

### `query` materializes the whole result; `stream` bounds the peak

`Xqlite.query/4` builds the *entire* result set in memory before it returns —
every row, every value, all at once. For a large result that is a large, if
transient, allocation: a 100 000-row result of ~0.5 KB rows is ~50 MB of BEAM
binaries held live until you drop the result. `Xqlite.stream/4` instead fetches
in batches, so if you *consume and discard* rows as they arrive (rather than
`Enum.to_list/1`-ing them back into one list) the peak stays bounded to roughly
one batch, independent of how many rows the query returns — measured at ~68×
smaller peak binary memory for a 100 000-row scan. The rule of thumb is the
usual one, now with a number behind it: **if a result set is large and you don't
need it all at once, stream it and process each batch, don't `query` it.**

There is no memory leak on either path — once you drop the result (or the
consuming process dies), all of it is reclaimed at the next GC.

### BLOB values are copied once on every row path

A subtlety only worth knowing if you are profiling memory for a blob-heavy
workload. `query`, `query_with_changes`, `stream`, a prepared statement's
`step` and `multi_step`, and `blob_read` all copy a `BLOB` value once out of
SQLite into a fresh binary: one of **64 bytes or fewer** lands on the process
heap, a larger one in an ordinary reference-counted binary, which
`:erlang.memory(:binary)` counts. The one exception is a value a PRAGMA
answers: over 64 bytes it comes back as a resource binary that wraps the
copy rusqlite already made, so its bytes sit outside that count.

## Deployment and releases

### Hot code upgrades are not supported — restart the node

xqlite is a NIF library, and its native code **cannot be hot-upgraded in place.**
A release that ships a new version of xqlite (or of any library that embeds it)
must **restart the BEAM** to pick it up — a full node restart, not a live
`relup`/`appup` code swap. This is the norm for NIF-heavy deployments, but it is
worth stating plainly because the failure mode is silent-to-the-uninitiated: an
in-place upgrade of the xqlite module simply *does not take*.

Here is exactly what the VM does if you try. Attempting to reload the NIF module
while it is already loaded is **rejected, cleanly**:

```elixir
:code.load_file(XqliteNIF)
#=> {:error, :on_load_failure}

# and the VM logs, from the module's on_load:
#   The on_load function for module Elixir.XqliteNIF returned:
#   {:error, {:upgrade, ~c"Upgrade not supported by this NIF library."}}
```

The reason is structural. The BEAM will not load a new NIF library into a module
that already has old code with a loaded NIF library *unless the library provides
an `upgrade` callback* — and the Rustler version xqlite builds against generates a
NIF entry whose `upgrade` (and `reload`, and `unload`) callback is absent (NULL).
So the second load is rejected before it can take effect. There is no way around it:
calling `:erlang.load_nif/2` directly from another module is rejected too
(`{:error, {:bad_lib, ...}}`) — the only load path is the module's own `on_load`,
which is exactly the path that fails.

The important half is that **it fails safe.** The rejected reload leaves the old
code — and its loaded NIF — running untouched; it does not crash the VM and it
does not corrupt anything. Any connections, prepared statements, streams, blobs,
and sessions you were already holding **keep working normally** across the failed
attempt. Worst case, an accidental hot-upgrade attempt makes your deploy fail
loudly (`{:error, :on_load_failure}`) and you restart the node — you never end up
with two native library instances fighting over the same handles, and you never
lose data to a half-applied swap.

Practical guidance:

- **Deploy xqlite upgrades with a node restart.** Rolling restarts across a
  cluster are fine; in-place BEAM code upgrades are not.
- **Libraries and adapters that wrap xqlite must not assume upgrade-in-place.**
  Treat a new xqlite version as requiring a fresh VM, and document that for your
  own users.
- If your release tooling runs `relup`s, exclude xqlite (and anything statically
  linking it) from the in-place-upgrade set; let it ride the restart instead.
