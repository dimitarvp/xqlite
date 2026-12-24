# Wiring xqlite telemetry

xqlite emits `:telemetry` events for every observable operation
(query / execute / transaction / stream / backup / wal_checkpoint /
serialize / pragma / extension / cancellation) plus an opt-in bridge
that turns multi-subscriber hook deliveries (`commit` / `rollback` /
`update` / `wal` / `progress` / `log`) into telemetry. Everything is
**compile-time opt-in** — when telemetry is disabled (the default),
no `:telemetry` calls exist in the bytecode at all.

## Enable telemetry

In your application's `config/config.exs`:

```elixir
config :xqlite, :telemetry_enabled, true
```

Rebuild the xqlite dep so the flag takes effect:

```bash
mix deps.compile xqlite --force
```

To verify at runtime:

```elixir
iex> Xqlite.Telemetry.enabled?()
true
```

When `false`, every emission site in xqlite compiles to a no-op —
including `:telemetry.execute/3` calls that would otherwise be a few
hundred nanoseconds each. Designed for resource-constrained
environments (Nerves, embedded, hot loops where every nanosecond
counts).

## Conventions

* **Time units:** every time-valued measurement — `monotonic_time`,
  `system_time`, `duration`, `total_duration`, `elapsed` — is an
  integer **nanosecond** count. Convert at handler time (`/1_000` for
  µs, `/1_000_000` for ms). Counts such as `rows_returned`, `wal_pages`
  and `retries` ride in the same map and are not times.
* **Time source:** `System.monotonic_time(:nanosecond)` for every
  measurement but `system_time`, which is
  `System.system_time(:nanosecond)`, and `elapsed`, which the NIF
  measures with a monotonic clock in whole milliseconds. Stable across
  NTP drift; consumers convert to wall-clock at handler time if needed.
* **Identifiers:** raw refs (`reference()`) for connections, tokens,
  streams. No abstraction layer — map at attach time if you need
  stable IDs.
* **Cancellation:** an operation that was cancelled fires
  `:stop` with `metadata.error_reason == :operation_cancelled` —
  NOT `:exception`. A separate `[:xqlite, :cancel, :honored]` event
  also fires.

## Event surface — operation events (always-on)

`Xqlite.Telemetry.events/0` returns this list as data, and the
`Xqlite.Telemetry` moduledoc carries the complete schema with every
measurement and metadata key. A `:*` below stands for the span's
`:start`, `:stop` and `:exception` events.

| Event | Trigger | Metadata (every start key, plus the stop-only ones worth naming) |
|---|---|---|
| `[:xqlite, :open, :*]` | `Xqlite.open/2` and the other `open_*` functions | `:path`, `:mode` |
| `[:xqlite, :close, :*]` | `Xqlite.close/1` | `:conn`, `:path` |
| `[:xqlite, :query, :*]` | `Xqlite.query/4` | `:sql`, `:params_count`, `:cancellable?`, `:num_rows` (on stop) |
| `[:xqlite, :execute, :*]` | `Xqlite.execute/4` | `:sql`, `:params_count`, `:cancellable?`, `:affected_rows` (on stop) |
| `[:xqlite, :execute_batch, :*]` | `Xqlite.execute_batch/3` | `:sql_batch_size_bytes`, `:cancellable?` |
| `[:xqlite, :explain_analyze, :*]` | `Xqlite.explain_analyze/4` | `:params_count`, `:wall_time_ns`, `:rows_produced`, `:scan_count` |
| `[:xqlite, :transaction, :begin / :commit / :rollback]` | `Xqlite.begin/2`, `commit/1`, `rollback/1` | `:mode` (begin), `:reason` (rollback) |
| `[:xqlite, :savepoint, :create / :release / :rollback_to]` | `Xqlite.savepoint/2` etc. | `:name` |
| `[:xqlite, :stream, :open, :*]` | `Xqlite.stream/4` opens a NIF stream | `:batch_size`, `:type_extensions_count`, `:cancellable?` |
| `[:xqlite, :stream, :fetch]` | every batch (potentially thousands per stream) | `:stream_handle`, `:done?` |
| `[:xqlite, :stream, :close]` | stream consumed / dropped | `:stream_handle`, `:reason` (`:drained` / `:halted` / `:errored`), `:close_error` (only when the close itself failed) |
| `[:xqlite, :backup, :*]` | `Xqlite.backup/3` | `:db_name`, `:dest_path`, `:byte_size` |
| `[:xqlite, :restore, :*]` | `Xqlite.restore/3` | `:db_name`, `:src_path` |
| `[:xqlite, :wal_checkpoint, :*]` | `Xqlite.wal_checkpoint/3` | `:db_name`, `:mode`, `:wal_pages`, `:checkpointed_pages`, `:busy?` |
| `[:xqlite, :serialize, :*]` | `Xqlite.serialize/2` | `:db_name`, `:byte_size` |
| `[:xqlite, :deserialize, :*]` | `Xqlite.deserialize/4` | `:db_name`, `:read_only?`, `:byte_size` |
| `[:xqlite, :extension, :load, :*]` | `Xqlite.load_extension/3` | `:path`, `:entry_point` |
| `[:xqlite, :extension, :enable / :disable]` | `Xqlite.enable_load_extension/1`, `disable_load_extension/1` | `:conn` |
| `[:xqlite, :cancel, :token_created]` | `Xqlite.create_cancel_token/0` | `:token` |
| `[:xqlite, :cancel, :signalled]` | `Xqlite.cancel_operation/1` | `:token` |
| `[:xqlite, :cancel, :honored]` | a cancellable operation observed cancellation | `:conn`, `:operation`, `:tokens` |

The table lists the functions that emit. Every other `Xqlite` function hands its
work straight to `XqliteNIF` without an event of its own — `prepare/2`,
`bind/3`, `reset/1`, `changes/1` and the rest of the statement, blob and
schema functions among them. Two are worth naming because a reader goes
looking for them: `Xqlite.backup_with_progress/4` reports its progress to
a pid instead of emitting, and `Xqlite.get_limit/2` and
`Xqlite.put_limit/3` are pass-throughs that read and set SQLite's
per-connection limits.

Some errors are answered before the span opens, so the call emits neither
a start nor a stop:

- a wrong option list on `query/4`, `execute/4`, `execute_batch/3`,
  `stream/4`, `explain_analyze/4`, `deserialize/4` and `load_extension/3`:
  an unknown or repeated key, an element that is no `{key, value}` pair, a
  `:type_extensions` value that is no proper list of extension modules, and
  a `:read_only` or `:entry_point` of the wrong type;
- on `wal_checkpoint/3`, a mode other than the four and a `db_name` that
  is no string.

`open/2` and `open_in_memory/1` judge their options inside the span, and
so do the other option values of the functions above (`:cancel_tokens`,
`:on_error`, `:batch_size`): every other error of a span ends it. The
transaction and savepoint events are sent on success only, so a failed
`commit/1` emits nothing.

## Event surface — hook bridge events (opt-in)

The hook bridge turns the multi-subscriber hook fan-out (commit,
rollback, update, wal, progress, busy) into telemetry events. NOT
attached automatically — call `Xqlite.Telemetry.bridge/2`:

```elixir
{:ok, bridge} =
  Xqlite.Telemetry.bridge(conn,
    hooks: [:wal, :commit, :rollback, :update, :progress, :busy],
    tag: :my_app_replica_a
  )

# The hook events below now fire with `tag: :my_app_replica_a` in
# their metadata.

:ok = Xqlite.Telemetry.unbridge(bridge)
```

Pass `hooks: :all` for the full set. For the global SQLite log hook,
use `Xqlite.Telemetry.bridge_log/1` — it is process-wide, not
per-connection, so it takes no `conn`.

| Event | Fires when | Metadata (every key, and the measurements named) |
|---|---|---|
| `[:xqlite, :hook, :commit]` | a transaction commits on the bridged connection | `:conn`, `:tag` |
| `[:xqlite, :hook, :rollback]` | a transaction rolls back, also when closing the connection ends it | `:conn`, `:tag` |
| `[:xqlite, :hook, :update]` | SQLite reports a row change to the update hook (`XqliteNIF.register_update_hook/3` says which it does not) | `:conn`, `:tag`, `:action`, `:db_name`, `:table`, `:rowid`; `:db_name` and `:table` hold the names' bytes, which need not be UTF-8: a handler that treats them as strings checks them first (`String.valid?/1`), since the `telemetry` library detaches a handler that raises |
| `[:xqlite, :hook, :wal]` | a commit appends frames to the WAL | `:conn`, `:tag`, `:db_name`, the name's bytes, which need not be UTF-8 (check it as for `:update`); measurement `wal_pages` |
| `[:xqlite, :hook, :progress]` | once per `every_n` runs of SQLite's progress callback | `:conn`, `:tag`, `:hook_tag`; measurements `ticks` (the runs before this one, 0 in the first event), `elapsed` |
| `[:xqlite, :hook, :busy]` | a call on the connection waiting for a lock another connection holds retries, once per retry | `:conn`, `:tag`; measurements `retries`, `elapsed` |
| `[:xqlite, :hook, :log]` | SQLite writes a diagnostic (global) | `:tag`, `:code`, `:base_code`, `:message`, the bytes SQLite wrote, which need not be UTF-8 (check it as for `:update`) |

Only the *observer* half of busy handling is bridged. The retry
policy stays a single slot per connection and is set with
`Xqlite.set_busy_policy/2`.

## Sample handlers

### Datadog / StatsD

```elixir
:telemetry.attach_many(
  "xqlite-statsd",
  [
    [:xqlite, :query, :stop],
    [:xqlite, :execute, :stop]
  ],
  fn _name, %{duration: ns}, %{result_class: class}, _ ->
    duration_ms = ns / 1_000_000
    StatsD.histogram("xqlite.query.duration_ms", duration_ms, tags: [class])
  end,
  nil
)
```

### Properly-named database attributes (semantic conventions)

Database-aware backend features (Datadog DB monitoring, latency-by-
statement views) key off OpenTelemetry's [stable database
semantic-convention names](https://opentelemetry.io/docs/specs/semconv/database/database-spans/)
— `db.system.name`, `db.query.text`, `db.operation.name`,
`db.namespace`, `error.type`. `Xqlite.Telemetry.OpenTelemetry` is the
pure mapping from xqlite's events to exactly that vocabulary — no
OpenTelemetry dependency; you call it from your own handler:

```elixir
def handle_event([:xqlite | _] = event, measurements, metadata, _cfg) do
  attrs = Xqlite.Telemetry.OpenTelemetry.attributes(event, measurements, metadata)
  # set `attrs` on the span you create; span_name/2 suggests the span name
end
```

Every mapped name is cited to its spec page in that module's docs.

### Honeycomb / OpenTelemetry

xqlite does NOT depend on `:opentelemetry` — that's a downstream
concern. What it ships is the mapping: `Xqlite.Telemetry.OpenTelemetry`
turns an event into the stable OpenTelemetry database attributes (the
`handle_event` above), and its span events carry a stable
`telemetry_span_context` in their metadata (see `Xqlite.Telemetry`).
To turn those into OTel spans, write a handler that calls the
`opentelemetry_telemetry` package's `:otel_telemetry.start_telemetry_span/4`
on `:start` and `:otel_telemetry.end_telemetry_span/2` on `:stop` and
`:exception`. That package is a toolkit for handlers you write; it has
no attach call that subscribes on its own.

### Logger

```elixir
require Logger

:telemetry.attach(
  "xqlite-log",
  [:xqlite, :cancel, :honored],
  fn _, _measurements, %{operation: op, tokens: tokens}, _ ->
    Logger.warning("xqlite #{op} cancelled, tokens: #{inspect(tokens)}")
  end,
  nil
)
```

### Prometheus

Use `:telemetry_metrics` and `:telemetry_metrics_prometheus_core` —
the standard pipeline. Define metrics declaratively:

```elixir
# In your supervisor:
def metrics do
  [
    Telemetry.Metrics.distribution("xqlite.query.duration",
      event_name: [:xqlite, :query, :stop],
      measurement: :duration,
      unit: {:native, :millisecond}
    ),
    Telemetry.Metrics.counter("xqlite.cancel.honored",
      event_name: [:xqlite, :cancel, :honored]
    )
  ]
end
```

## Composing with `xqlite_ecto3`

The Ecto adapter emits its own `[:xqlite_ecto3, :*]` events at the
`DBConnection` callback layer. Both layers fire — pick the layer
that matches your observability needs:

* `[:my_app, :repo, :query]` (Ecto's own) — the high-level Repo
  event, ideal for "how long did this Repo.all/insert take?"
* `[:xqlite_ecto3, :handle_execute, :*]` — adapter-internal,
  pre-DBConnection-pool wrap.
* `[:xqlite, :query, :*]` — xqlite-internal, raw NIF timing.

Together they give a layered view: pool → adapter → driver.

## Performance

Per-event cost when no handler is attached: ~hundreds of nanoseconds
(`:telemetry.execute/3` fast-path). When handlers are attached, the
cost depends on the handler. xqlite emits aggressively (every stream
fetch, every cancel signal) — a heavy handler attached to a hot
event will measurably slow queries down. If you need fine-grained
instrumentation in production, consider:

* Sampling at the handler (`if :rand.uniform() < 0.01, do: ...`)
* Buffering measurements and flushing in batches
* Using `:telemetry_metrics` (already does buffered aggregation)

## Verifying disabled-mode

If you've set `:telemetry_enabled, false`:

```elixir
iex> Xqlite.Telemetry.enabled?()
false
```

In this mode, `:telemetry.execute/3` is never called. Verify by
attaching a global handler and running queries:

```elixir
iex> :telemetry.attach("debug", [:xqlite, :query, :stop], fn _, _, _, _ ->
...>   IO.puts("event fired")
...> end, nil)
iex> {:ok, conn} = Xqlite.open_in_memory()
iex> Xqlite.query(conn, "SELECT 1", [])
# (no "event fired" output)
```
