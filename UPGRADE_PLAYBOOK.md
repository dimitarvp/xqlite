# Upgrade playbook: bundled SQLite / rusqlite / rustler

The checklist to run when bumping the bundled SQLite version (which
arrives via rusqlite's `bundled` feature), rusqlite itself, or
rustler — plus the follow-up steps in the xqlite_ecto3 adapter repo.
Every step is either a command to run or a claim to re-check; nothing
here is optional on a bump that changes the bundled SQLite version.

## A. In this repo (xqlite)

1. **Bump the crate deps** in `native/xqlitenif/Cargo.toml`
   (rusqlite, and libsqlite3-sys if pinned). Note which SQLite
   version the new rusqlite bundles — the release notes of
   rusqlite/libsqlite3-sys say it.
2. **Re-derive the Rust floor** after any rustler or rusqlite bump.
   Cargo enforces the highest `rust-version` declared by any package
   in the resolved graph, so a dep bump can raise the minimum
   toolchain a source build needs. From the crate directory:

   ```bash
   cargo metadata --format-version 1 --locked --filter-platform x86_64-unknown-linux-gnu | jq -r '[.packages[] | select(.rust_version != null)] | max_by(.rust_version | split(".") | map(tonumber)) | "\(.name) \(.rust_version)"'
   ```

   That number is a metadata-wide maximum — an upper bound, not a
   proof. If it moved, confirm it with a build on that toolchain,
   then update `rust-version` in `native/xqlitenif/Cargo.toml` and the
   toolchain sentence in the README, and add a CHANGELOG line. A source
   build also needs libclang: the `session` feature generates SQLite's
   bindings while the crate builds.
3. **Expect `error.rs` to break first.** rusqlite's error enum is the
   historical breakage point (e.g. `Error::Utf8Error` gaining a
   field, `From<ValueRef>` becoming `TryFrom`). Fix the
   `From<RusqliteError>` match; `row.get::<_, Value>()` call sites
   usually survive untouched. Also re-read `rusqlite::session::Session`'s
   fields: xqlite erases its lifetime and, on a closed connection,
   leaks the session instead of deleting it (`session.rs`). That is
   sound only while `Session<'conn>` holds `PhantomData<&'conn
   Connection>` plus a raw pointer and never a live reference — a
   rusqlite that stores `&'conn Connection` turns that leak path into
   undefined behaviour.
4. **Re-check the compile-option contract.** Tests and docs depend on
   exact build flags; run a connection and read
   `PRAGMA compile_options`, then confirm:
   - `ENABLE_STMT_SCANSTATUS` present (explain_analyze needs it; set
     via the cargo `[env]` section, and cargo must run from the crate
     directory, not via `--manifest-path`).
   - `DQS=0` present (set in the same place; with it a double-quoted
     name that is no column is an error, never a text.
     `test/double_quoted_name_law_test.exs` fails without it).
   - `ENABLE_MATH_FUNCTIONS` present (set in the same place; `sqrt`,
     `power` and the rest of SQLite's math list.
     `test/math_functions_law_test.exs` fails without it).
   - `SQLITE_TRUSTED_SCHEMA=0` in force (set in the same place).
     `PRAGMA compile_options` does not list it: read
     `PRAGMA trusted_schema` on a new connection, which answers 0.
     `test/nif/trusted_schema_test.exs` fails without it.
   - The four limits in `limits.rs:set_opening` still fit the stack of
     256 MB (`stack.rs:STACK_BYTES`). With SQLite 3.55.0 the deepest
     statement found within them takes 69 MB. A new SQLite, or a new
     compiler, can use more stack for the same SQL.
     `test/nif/deep_sql_law_test.exs` runs the deep shapes, alone and
     nested in each other. If a test file ends with exit code 139, measure
     the depths again, then lower the values or raise the size.
   - `ENABLE_MEMORY_MANAGEMENT` ABSENT (with it, the page caches of all
     connections in a process form one group behind one lock; without it,
     each cache is its own group and has no such lock. The price: SQLite
     frees no cached page at a heap limit. `test/heap_limits_test.exs`
     fails if the option is back).
   - `ENABLE_API_ARMOR` present (the safety net under the raw FFI
     paths — never remove).
   - `THREADSAFE=1` present (the shared-globals contention story in
     CLAUDE.md depends on it).
   - `LIKE_DOESNT_MATCH_BLOBS` ABSENT (the adapter's
     `:like_match_blob` tests pass because LIKE matches blobs; if a
     bump flips this, those tests and their rationale must flip too).
   - `MAX_MMAP_SIZE` re-measured: it is the ceiling of `mmap_size`'s
     domain in `pragma.ex`, which the schema carries as one number for
     every shipped build, so a bump that moves it moves the schema too.
5. **Read the SQLite release notes for the surfaces we pin.** The
   library asserts specific SQLite behaviors; a bump can move them
   legitimately, and the fix is updating our pins knowingly, not
   suppressing failures. The load-bearing surfaces:
   - constraint-violation message grammar (`constraint_parse.rs`
     splits on `", "` and the first `"."`; the adapter re-anchors 10
     parse shapes against it),
   - column-affinity determination rules (the adapter's REAL→NUMERIC
     rewrite mirrors SQLite's rule order),
   - `ALTER TABLE RENAME` reference-rewriting behavior (the
     adapter's rebuild dance and its dependent-object refusals),
   - pragma semantics for everything `Xqlite.Pragma` types,
   - JSON function behavior (json_extract/json_each — the adapter's
     array type and path translation),
   - `sqlite3_set_authorizer` expiring every prepared statement, which
     SQLite's docs do not promise, and `sqlite3_deserialize` leaving TEMP
     triggers bound to the schema it frees, which `PRAGMA writable_schema =
     RESET` repairs: `deserialize/4` relies on both, and the stale-statement
     and TEMP-trigger tests in `test/nif/serialize_test.exs` guard them,
   - the authorizer's action codes, which `authorizer.rs:ActionKind::of`
     maps by number, one arm per code: a code a newer SQLite adds reads as
     `:unknown` until it gets an arm and a kind, so compare the
     `SQLITE_*` action codes in `sqlite3.h` with those arms,
   - `sqlite3_changes`/`total_changes` stickiness (the
     `query_with_changes` contract),
   - `SQLITE_CONFIG_LOG` staying an option `sqlite3_config` takes at any time
     and storing the log callback and its argument as two separate stores:
     `log_hook.rs:register` installs the callback while other threads may run
     SQLite, and its `SAFETY` comment rests on both,
   - where SQLite calls the progress handler and when a statement counts
     as running, which cancellation rests on (`progress_dispatch.rs`,
     `cancel.rs`): the handler runs at certain jumps (a loop's bottom, a
     trigger's entry, the `Goto` that ends a statement's setup), at the end
     of every step (the loop at `vdbe_return` in `sqlite3VdbeExec`, after a
     write has committed) and while a statement compiles;
     `sqlite3_stmt_busy` turns false inside `sqlite3VdbeHalt`, before that
     end-of-step call, and stays true for a statement SQLite keeps for a
     retry after `SQLITE_BUSY`; a `RETURNING` write makes all its changes at
     its first step. `test/nif/statement_cancel_test.exs` and
     `test/nif/stream_cancel_test.exs` guard these.
6. **`cargo fmt` + `cargo clippy -- -D warnings`** from the crate
   directory.
7. **`mix verify`** — the full local CI gate. The test suite includes
   the property/law suites at ≥2000 runs each (type round-trips,
   session changeset algebra); these are the fuzz layer that catches
   behavioral drift a unit test misses. A red law suite after a bump
   means SQLite behavior moved — investigate before touching the law.
8. **Update the version claims**: README's bundled-SQLite badge and
   prose, CHANGELOG entry naming old → new SQLite and rusqlite
   versions, and any doc line citing the version number.
9. **Release day only** (see CLAUDE.md's Release Checklist for the
   full mechanics): triple version bump, tag, precompiled-NIF
   workflow, `rm -f checksum-*.exs`, `mix clean && mix compile`
   before the checksum download, `mix hex.publish`.

## B. In the adapter repo (xqlite_ecto3), after the xqlite release

1. **Bump the dep** in `mix.exs` (the bound is patch-level,
   `~> 0.X.0` — each adapter release pins one xqlite minor).
2. **Run the full suite in hex mode**: `mix xqlite_ecto3.test.seq`
   with `XQLITE_PATH` UNSET. A path override masks dep breakage —
   never trust a green suite that ran against the local checkout.
3. **Re-anchor the error surface**: the constraint parse shapes (the
   suite's structured-error tests cover them; if the message grammar
   moved in step A5, these go red first) and a byte-compare of
   `constraint_parse.rs`/`error.rs` against the previous release when
   nothing red shows — silence plus an unchanged surface is the
   passing grade, silence plus a changed surface needs a look.
4. **Run the vendored integration census** and compare against the
   recorded anchor (currently 441 passed / 25 excluded, exit 0). Any
   delta means either a behavior moved or an exclusion rationale went
   stale — `ECTO_INTEGRATION_TAGS.md` and `test/test_helper.exs`
   must be re-trued against reality, not patched to green.
5. **Re-check the compile-option-dependent rationales**:
   `:like_match_blob` (step A4's flag), the `:concat`/`:right_join`
   version-feature rows, and the tags-doc header's SQLite version
   string.
6. **Update version claims**: README's SQLite version mentions, the
   tags-doc header, CHANGELOG.

## C. On an ecto/ecto_sql bump (different trigger, same discipline)

1. Re-run the vendored census; expect the counts to move only by
   upstream test additions/removals — account for every delta.
2. Sweep every `{:location, {file, line}}` exclusion tuple against
   the new test lines (each tuple must name the `test` line itself;
   the trace-run census in the B2 probes is the instrument).
3. Re-read each excluded test's body: an upstream rewrite can change
   what an exclusion's rationale claims.
4. The migration-conditional tags (`:bitstring_type`,
   `:duration_type`) cannot be checked by include-runs — drive the
   shared migration directly with the tag lifted (the adapter-owned
   probe pattern in the review ledger, Run 38).
