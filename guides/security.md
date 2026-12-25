# Security

This page is xqlite's threat model: what the library guards for you, what
it deliberately leaves in your hands, and the sharp edges worth knowing
before you point untrusted input at a database. It is not a hardening
checklist you tick once — it is a description of where the trust boundary
sits and how xqlite behaves on either side of it.

## The trust boundary

SQLite is an in-process library, not a server. xqlite links it straight
into the BEAM (bundled, statically) and talks to it over a NIF — there is
no socket, no daemon, no listening port of xqlite's own. That removes an
entire class of attack surface: nothing to authenticate to, nothing to
firewall. What replaces it is closer to home. The database *file*, the
*SQL* you hand the engine, and any *extension* you load all run with the
full privileges of your BEAM OS process. Those three inputs are the trust
boundary. The rest of this page is about controlling them.

The upstream project keeps a matching document worth reading alongside
this one: [SQLite — Security](https://www.sqlite.org/security.html). The
[Gotchas](gotchas.md) guide covers the surprising-but-defined behaviours,
and [Known limitations](known_limitations.md) what the library cannot do
yet, including the ways a read-only connection can still write.

## Thread-safety model

Every connection handle is a `reference()` backing a `Mutex<Connection>`
on the Rust side (inside a `ResourceArc`, which gives it `Arc` sharing
semantics). The mutex serializes access: a handle may be passed between
BEAM processes freely, and concurrent calls on the same handle take turns
rather than racing. There is no shared mutable SQLite state exposed to
Elixir that the mutex does not cover.

This mutex is not redundant with SQLite's own locking — the two are
complementary. rusqlite opens every connection with
`SQLITE_OPEN_NO_MUTEX`, which disables SQLite's internal per-connection
mutex for speed. That is *safe precisely because* xqlite's
`Mutex<Connection>` is the thing serializing access instead. Removing one
without the other would be a data race. Read concurrency is meant to come
from a pool of independent handles (as the Ecto adapter does), not from
sharing one handle across schedulers.

One by-design operation holds this mutex across a blocking call, pinning
the connection for that call's duration: in WAL mode xqlite runs the
emulated autocheckpoint — a passive checkpoint, i.e. real file I/O — inside
its WAL hook on the committing thread while the mutex is held. It is not a
bug (it is simply where SQLite invokes the callback), but it makes other
operations on the *same* connection wait. A wait for a lock another
connection holds does not hold the mutex: the call sleeps in its own
process between attempts ([Parallel writes on the BEAM](parallel_writes.md)).

Prepared statements, streams, and incremental-blob handles all hold a
pointer into their connection's SQLite state, and closing the connection
first is safe: `Xqlite.close/1` finalizes them itself, under the same
mutex, before it frees the handle. Sessions are the exception — delete
those *before* `Xqlite.close/1` (see the next section).

## Resource lifecycle: what close cleans up, and what it cannot

**Statements, streams and blobs are closed for you.** The connection
keeps a registry of every prepared statement, stream and incremental blob
xqlite opened on it. `Xqlite.close/1` finalizes each of them while holding
the connection mutex and only then frees the `sqlite3` handle, so the
handle is freed whatever order you tore things down in — and a WAL
database's `-wal` sidecar disappears with it. The handles stay usable as
terms afterwards: an operation on one returns
`{:error, :connection_closed}`, and finalizing or closing one returns
`:ok`. Doing it yourself first is still tidier, and it frees the SQLite
memory earlier.

**Delete sessions before the connection.** A session object
(`XqliteNIF.session_new/1`) is torn down under the connection mutex. If
you explicitly close the connection while a session handle is still
referenced, xqlite cannot safely run the session's teardown against a
freed database, so it leaks the (small) session object rather than risk a
use-after-free. Call `XqliteNIF.session_delete/1` before `Xqlite.close/1`.

That leak does not grow without bound — it is one small object per
mis-ordered teardown, reclaimed when the OS process exits. But in a
long-lived system that opens and closes many connections it is a slow
leak worth designing out.

## Loading an extension runs native code in your process

This is the single most consequential capability in the library.

> #### An extension is arbitrary code execution {: .warning}
>
> `Xqlite.load_extension/3` maps a native shared library into your BEAM
> OS process and calls its init function. From that moment the extension
> runs with the full privileges of your application — it can read and
> write any file the process can, open sockets, and corrupt process
> memory. There is no sandbox. **Only load extensions you fully trust**,
> from paths an attacker cannot influence.

Because of that, extension loading is off by default and gated twice: the
SQLite build has the capability compiled in, but it stays disabled until
you explicitly turn it on with `Xqlite.enable_load_extension/1`, and the
recommended pattern is to disable it again immediately after loading (the
path below is a placeholder — point it at an extension you actually ship):

```elixir
{:ok, conn} = Xqlite.open("app.db")

:ok = Xqlite.enable_load_extension(conn)
:ok = Xqlite.load_extension(conn, "/opt/ext/mod_spatialite")
:ok = Xqlite.disable_load_extension(conn)
```

Re-disabling shrinks the window in which a later `load_extension` — yours
or one smuggled in through SQL — can pull in code. Never enable extension
loading on a connection that also runs untrusted SQL. See
[SQLite — Loadable Extensions](https://www.sqlite.org/loadext.html).

## Restricting untrusted SQL: the authorizer

When you must run SQL you did not write — a reporting console, a
user-supplied filter — install a deny-list authorizer. SQLite consults it
while *preparing* every statement, before any row is touched, and xqlite
turns a denied action into a structured
`{:error, {:authorization_denied, %{code: 23, message: message}}}`, except a
denied `:function`, which SQLite reports as an error with code 1 (see
`Xqlite.set_authorizer/2`):

```elixir
{:ok, conn} = Xqlite.open_in_memory()
{:ok, _} = XqliteNIF.execute(conn, "CREATE TABLE audit_log (id INTEGER PRIMARY KEY, entry TEXT)", [])

# A read-only console: forbid every mutating and structural action.
:ok =
  Xqlite.set_authorizer(conn, [
    :insert,
    :update,
    :delete,
    :drop_table,
    :alter_table,
    :attach,
    :pragma
  ])

{:error, {:authorization_denied, %{code: 23}}} =
  XqliteNIF.execute(conn, "DELETE FROM audit_log", [])
```

`Xqlite.remove_authorizer/1` clears it. Two limits are worth stating
plainly, because they shape what the authorizer can and cannot promise:

- **Action-kind granularity only.** The decision is made on the action
  *kind* (`:delete`, `:pragma`, `:attach`, …). The table, column, and
  database arguments SQLite passes are ignored, so you cannot yet allow
  `DELETE` on one table while denying it on another.
- **Deny-only.** An action is allowed or denied; SQLite's `IGNORE`
  disposition is not exposed.

One caveat with security relevance: denying `:pragma` also disables
`Xqlite.Pragma.get/2`, `Xqlite.Pragma.put/3`, `Xqlite.optimize/1`,
`Xqlite.shrink_memory/1`, `XqliteNIF.changeset_apply/3` and the
schema-introspection helpers, since those run `PRAGMA` statements. Deny it
only when you intend to lock those paths out too. `Xqlite.optimize/1` is
stopped by more kinds than `:pragma`, since the `ANALYZE` it runs is
authorized too; its doc lists them. A deny of `:transaction` also stops
`XqliteNIF.changeset_apply/3` outside a transaction on a connection that can
write, since it opens its own transaction there with `BEGIN IMMEDIATE`; its
doc says when. A deny of `:attach` also stops `VACUUM`, which attaches a
temporary database of its own, and `Xqlite.deserialize/4`: SQLite prepares an
`ATTACH` inside `sqlite3_deserialize`, and the deny list judges it. The load
answers `{:error, {:authorization_denied, %{code: 23, message: _}}}` and
replaces nothing.

Three reads slip past a `:pragma` deny, because none runs a `PRAGMA`
statement for SQLite to reject:

- `Xqlite.Pragma.get(conn, :wal_autocheckpoint)` still answers. xqlite's own
  WAL callback owns that setting and serves the value out of its own state.
  Writing it with `Xqlite.Pragma.put/3` does run a `PRAGMA` and is denied.
- `Xqlite.Pragma.get(conn, :busy_timeout)` still answers, from the timeout
  xqlite's busy slot keeps; xqlite holds that slot on every connection from
  the open on.
- `Xqlite.get_create_sql/2` still answers. It is a `SELECT` over
  `sqlite_schema`, so it obeys the `:read` and `:select` actions instead —
  deny either of those to stop it.

`Xqlite.serialize/2` and `Xqlite.deserialize/4` answer under a `:pragma`
deny too. The PRAGMAs they run on their own, `page_count` in one and
`encoding` and `writable_schema = RESET` in the other, pass the authorizer
while the call holds the connection; the same PRAGMAs in your own SQL stay
denied. A copy that SQLite refuses for its page size reads `page_size` the
same way.

The authorizer restricts *what* untrusted SQL
may do; it is not a substitute for parameterizing *values* — use both. See
[SQLite — Compile-time Authorization](https://www.sqlite.org/c3ref/set_authorizer.html).

## A schema you did not write: `trusted_schema` is off

A database file carries its views, triggers, `CHECK` constraints, defaults, generated
columns and indexes, and SQLite runs them when your statements touch them. Every
connection xqlite opens has SQLite's setting `trusted_schema` off. SQLite then refuses, in
those places, every function and virtual table that is not marked as safe for use there,
and a statement that reaches one answers
`{:error, {:sqlite_failure, %{code: 1, extended_code: 1, message: _}}}`. One built-in
function shows why: a view that calls `rtreecheck()` on itself ends the VM when SQLite
runs it, as [Known limitations](known_limitations.md#limits) describes. The functions of
an extension you load are refused too, unless the extension marks them as safe.

SQLite itself keeps the setting on for old schemas and
[encourages every application to turn it off](https://www.sqlite.org/pragma.html#pragma_trusted_schema).

A connection that turns the setting on trusts every schema it opens: that of its own file,
and that of each database it attaches, restores or deserializes later. Turn it on only
where you know who wrote all of them:

```elixir
{:ok, conn} = Xqlite.open(path, trusted_schema: true)
```

The setting protects you from a file you did not write, not from SQL you did not write.
Such SQL can turn it on with `PRAGMA trusted_schema = 1`, and SQLite does not apply it to
`TEMP` views and `TEMP` triggers. For that SQL, use the authorizer; Known limitations has
the list to deny.

## SQL injection: always parameterize

Every query and execute function takes a parameter list. Use it. Never
build SQL by interpolating user input into the statement string —
string interpolation is how a value becomes executable syntax.

```elixir
# WRONG — the value is now part of the SQL grammar.
XqliteNIF.query(conn, "SELECT * FROM users WHERE email = '#{email}'", [])

# RIGHT — the value is bound, never parsed as SQL.
XqliteNIF.query(conn, "SELECT * FROM users WHERE email = ?1", [email])
```

Bound parameters are passed to SQLite out-of-band from the SQL text, so
no contents of `email` — quotes, semicolons, comment markers — can change
what the statement does. This holds everywhere xqlite accepts a parameter
list, including the match term of an FTS5 query and the arguments of an
extension function. Identifiers (table and column *names*) cannot be
parameterized in SQL; when those are dynamic, validate them against an
allow-list you control rather than interpolating raw input.

## Panic-freedom, and where it ends

xqlite's standing guarantee is that a call into the library does not crash
the BEAM. It holds through two layers.

First, every NIF invocation is wrapped so a Rust panic is caught before it
can unwind into C. The wrapper covers the whole call — reading the
arguments, the body, and encoding the return value back to an Elixir term
— and turns a panic into a `raise` of `:nif_panicked` *in the calling
process*, which that process can catch like any other error; the VM stays
up. (This is Rustler's documented behavior, and xqlite relies on it.)

That wrapper works by catching an unwinding panic, so it is only as good
as the panic strategy the library was built with: a build that aborts on a
panic kills the operating-system process instead, VM and all. The crate
pins `panic = "unwind"` in `native/xqlitenif/.cargo/config.toml`, where it
outranks any machine-wide cargo setting, and `mix verify` reads the built
library's symbols to check that the pin held.

The SQLite callbacks xqlite installs on a connection — the authorizer and
the update, commit, rollback, WAL, busy and progress hooks — run inside
SQLite's C code, out of that wrapper's reach, so each catches its own panic
before it can unwind there: the authorizer then denies the statement it was
judging, the busy hook stops waiting, and the others let the statement go on,
and the connection stays usable. None of them decodes a name as UTF-8, so a
table or database whose stored name is not UTF-8 reaches them as its bytes.

Two limits to that guarantee are worth naming. A panic the NIF wrapper
catches costs you the connection it happened on, not just the call: the
Rust lock that serialises access to it is left poisoned, and every later
call on that connection — `close/1` included — answers
`{:error, {:lock_error, _}}`.
And nothing in xqlite panics on purpose: an input it cannot read is a
structured error, so a panic would be a bug, not a documented answer.

Second, and distinct from panics: xqlite's own *expected* failures are
never raised and never panics. They come back as structured `{:error,
reason}` tuples — `:connection_closed`,
`{:utf8_error, %{column: column, message: message}}`,
`{:authorization_denied, %{code: code, message: message}}`, and the rest of
the error vocabulary.
A panic means "a bug reached a place it shouldn't"; an `{:error, _}` tuple
means "a thing you asked for could not be done." They are not the same
channel, and you should match on the tuples.

The one place the per-call guard does not reach is a **resource
destructor** — the teardown that runs when a connection, statement, stream,
blob, or session handle is garbage-collected. Destructors are invoked by
the BEAM's own memory management, outside any call. Rustler catches a panic
there too, from 0.39 on, the version this library is built with, so the VM
stays up; but no process is told, and what the destructor had not done yet
stays undone. That boundary is known and designed around: every destructor
xqlite ships is written to be panic-proof — a destructor only queues its
handle; the teardown runs under the connection mutex, on xqlite's release
thread or in the call that holds it, failures are logged rather than
unwrapped, and nothing in the drop path calls an operation that can panic.

Neither layer covers an overflow of the stack, the memory a thread uses for function
calls: it ends the VM. SQLite compiles SQL with C functions that call themselves, so
SQL you did not write can use up a stack by its depth, and so can the views and triggers
of a database file you did not create. Two things stand against that. xqlite runs SQLite
on a stack of 256 MB of its own, and every connection opens with limits on how deep SQL
can go. The deepest statement we found within those limits uses 69 MB. This is a
measurement, not a proof. For such SQL and such files:

- Do not raise the four limits a connection opens with. With `:expr_depth` raised to 400,
  a chain of views used up the 256 MB and ended the VM in our tests.
- Expect a statement that compiles for seconds. One as deep as the limits allow took
  about 8 seconds here, and a cancel stops a running statement but not a compile. A
  lower `:expr_depth` shortens it: at 100, set with `limits: [expr_depth: 100]`, the
  deepest took half a second.
- Load no extension you do not trust with the VM. Its C code runs on the same stack, and
  no limit bounds how deep its own functions call themselves.

The authorizer does not help here: it judges what a statement does, not how deep it is.
The [Known limitations](known_limitations.md#limits) guide has the details.

## Defense in depth: API_ARMOR

xqlite's raw FFI paths — the code in the stream, statement, and blob
resources that calls `sqlite3_step`, `sqlite3_bind_*`, `sqlite3_column_*`,
and `sqlite3_finalize` on raw pointers — are guarded on the Rust side by a
mutex, `Option`, and `AtomicPtr`. Beneath that, the bundled SQLite is
compiled with
[`SQLITE_ENABLE_API_ARMOR`](https://www.sqlite.org/compile.html#enable_api_armor),
which adds NULL-pointer and invalid-argument checks at every SQLite C API
entry point. The effect is a safety net: were a bug ever to reach the C
API with a bad argument, API_ARMOR turns it into a returned
`SQLITE_MISUSE` error instead of undefined behavior. The cost is
negligible and it is always on.

## Data-handling edges

A few smaller behaviors that occasionally surprise, all deliberate:

- **NUL bytes in SQL text are rejected, not truncated.** SQL passed to the
  engine is converted to a C string; a statement string containing an
  interior NUL (`\0`) byte returns `{:error, :null_byte_in_string}` rather
  than being silently cut off at the NUL. Silent truncation is a classic
  way for a crafted value to shorten a statement into something
  unintended; xqlite rejects the statement instead.
- **Invalid UTF-8 in a TEXT column is surfaced, not mangled.** Reading a
  `TEXT` value whose bytes are not valid UTF-8 returns
  `{:error, {:utf8_error, %{column: column, message: message}}}`, `column`
  being its zero-based place in the row. xqlite does not lossily transcode; you
  learn that the stored bytes are not the text they claim to be.
- **Binary parameters dispatch on validity.** An Elixir binary bound as a
  parameter is stored as SQLite `TEXT` when it is valid UTF-8 and as a
  `BLOB` otherwise. Raw bytes therefore land in two storage classes: about
  one in fourteen thousand random 16-byte values — a UUID, a key, a piece of
  ciphertext — happens to decode as UTF-8 and is stored as `TEXT`, which
  sorts before and compares unequal to the same bytes stored as a `BLOB`, so
  a `UNIQUE` column accepts them twice and a STRICT table with a `BLOB`
  column rejects the `TEXT` one. Bind such a value as
  `%Xqlite.Blob{bytes: bytes}` and it is a `BLOB` whatever the bytes are.
  A value read back is a plain binary with nothing to say which class it
  came from, so wrap it again when you write it back.
- **`:memory:` vs file is a trust and durability choice.** An in-memory
  database (`Xqlite.open_in_memory/1`) has no on-disk footprint and is
  gone when its connection closes — nothing to leak to the filesystem, and
  nothing to persist. A file-backed database is exactly as trustworthy as
  the file: xqlite opens whatever image the path points at, so treat the
  database file itself as an input under your control, and deserialize
  only images you trust (`Xqlite.deserialize/4` replaces a connection's
  contents wholesale with the bytes you hand it).
