use crate::atoms;
use crate::authorizer;
use crate::blob::{self, XqliteBlob};
use crate::busy_handler;
use crate::cancel::{ProgressHandlerGuard, XqliteCancelToken, cancel_if_signalled};
use crate::connection::{self, ChildHandle, XqliteConn, XqliteQueryResult};
use crate::error::XqliteError;
use crate::explain_analyze::{self, ExplainAnalyze};
use crate::hook_util::HookSubscriber;
use crate::pragma;
use crate::query;
use crate::schema::{
    ColumnInfo, DatabaseInfo, ForeignKeyInfo, IndexColumnInfo, IndexInfo, SchemaObjectInfo,
};
use crate::session::{self, XqliteSession};
use crate::statement::{self, PreparedStmt, XqliteStatement};
use crate::stream::{self, XqliteStream, finalize_stream_stmt_locked};
use crate::transaction;
use crate::util::{MaybeTextArg, NameOrAll, TextArg, singular_ok_or_error_tuple};
use rusqlite::Connection;
use rusqlite::ffi;
use rusqlite::serialize::OwnedData;
use rusqlite::session::ConflictAction;
use rustler::{
    Atom, Encoder, Env, NifResult, ResourceArc, Term, TermType,
    types::{
        atom::{error, ok},
        map::map_new,
    },
};
use std::io::Cursor;
use std::mem::DropGuard;
use std::ptr::{NonNull, null_mut};
use std::sync::Arc;
use std::sync::atomic::{AtomicPtr, Ordering};

#[rustler::nif(schedule = "DirtyIo")]
fn open(path: TextArg) -> Result<ResourceArc<XqliteConn>, XqliteError> {
    connection::open_connection(path.into_string(), rusqlite::OpenFlags::default())
}

#[rustler::nif(schedule = "DirtyIo")]
fn open_in_memory(uri: TextArg) -> Result<ResourceArc<XqliteConn>, XqliteError> {
    let flags = match uri.as_str() {
        ":memory:" => rusqlite::OpenFlags::default(),
        _ => rusqlite::OpenFlags::default() | rusqlite::OpenFlags::SQLITE_OPEN_MEMORY,
    };
    connection::open_connection(uri.into_string(), flags)
}

#[rustler::nif(schedule = "DirtyIo")]
fn open_readonly(path: TextArg) -> Result<ResourceArc<XqliteConn>, XqliteError> {
    let flags = rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY
        | rusqlite::OpenFlags::SQLITE_OPEN_NO_MUTEX
        | rusqlite::OpenFlags::SQLITE_OPEN_URI;
    connection::open_connection(path.into_string(), flags)
}

#[rustler::nif(schedule = "DirtyIo")]
fn open_in_memory_readonly(uri: TextArg) -> Result<ResourceArc<XqliteConn>, XqliteError> {
    let flags = rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY
        | rusqlite::OpenFlags::SQLITE_OPEN_NO_MUTEX
        | rusqlite::OpenFlags::SQLITE_OPEN_MEMORY
        | rusqlite::OpenFlags::SQLITE_OPEN_URI;
    connection::open_connection(uri.into_string(), flags)
}

/// Sets `query_only` on a read-only open whose main database SQLite still
/// reports writable: a shared cache another connection opened read-write, or a
/// URI whose `mode=memory` replaced the read-only flag. A private read-only
/// connection keeps its TEMP tables.
pub(crate) fn keep_read_only(conn: Connection) -> rusqlite::Result<Connection> {
    match conn.is_readonly(rusqlite::MAIN_DB)? {
        true => Ok(conn),
        false => conn.pragma_update(None, "query_only", 1).map(|()| conn),
    }
}

#[rustler::nif(schedule = "DirtyIo")]
fn open_temporary() -> Result<ResourceArc<XqliteConn>, XqliteError> {
    connection::open_connection(String::new(), rusqlite::OpenFlags::default())
}

#[rustler::nif(schedule = "DirtyIo")]
fn close(env: Env<'_>, handle: ResourceArc<XqliteConn>) -> Term<'_> {
    let result = connection::close_connection(&handle);
    singular_ok_or_error_tuple(env, result)
}

#[rustler::nif(schedule = "DirtyIo")]
fn db_path(handle: ResourceArc<XqliteConn>) -> Result<Option<String>, XqliteError> {
    connection::with_conn(&handle, |conn| {
        // SQLite reports an empty filename for in-memory and temporary
        // databases; normalize that to None so Elixir sees nil.
        Ok(conn.path().filter(|p| !p.is_empty()).map(String::from))
    })
}

#[rustler::nif(schedule = "DirtyIo")]
fn query<'a>(
    env: Env<'a>,
    handle: ResourceArc<XqliteConn>,
    sql: TextArg,
    params_term: Term<'a>,
) -> Result<XqliteQueryResult<'a>, XqliteError> {
    connection::with_conn(&handle, |conn| {
        query::core_query(env, conn, &sql, params_term)
    })
}

#[rustler::nif(schedule = "DirtyIo")]
fn execute<'a>(
    env: Env<'a>,
    handle: ResourceArc<XqliteConn>,
    sql: TextArg,
    params_term: Term<'a>,
) -> Result<u64, XqliteError> {
    connection::with_conn(&handle, |conn| {
        query::core_execute(env, conn, &sql, params_term)
    })
}

#[rustler::nif(schedule = "DirtyIo")]
fn execute_batch(
    env: Env<'_>,
    handle: ResourceArc<XqliteConn>,
    sql_batch: TextArg,
) -> Term<'_> {
    let execution_result = connection::with_conn(&handle, |conn| {
        query::core_execute_batch(conn, Some(&handle), &sql_batch, &[])
    });
    singular_ok_or_error_tuple(env, execution_result)
}

/// The batch's `BEGIN IMMEDIATE` takes the write lock of every attached database, not only
/// main's. A database `deserialize/4` loaded read-only counts as writable here, since
/// `sqlite3_db_readonly` answers 0 for it: it takes the batch, answering `SQLITE_READONLY`
/// when SQLite refuses the write and `StatementMidRun` beside a running statement.
#[rustler::nif(schedule = "DirtyIo")]
fn optimize(env: Env<'_>, handle: ResourceArc<XqliteConn>) -> Term<'_> {
    let result = connection::with_conn(&handle, |conn| {
        let query_only = || conn.pragma_query_value(None, "query_only", |row| row.get(0));
        let locked = "BEGIN IMMEDIATE; PRAGMA optimize; COMMIT";
        let no_params = rustler::types::atom::nil().to_term(env);
        match conn.is_autocommit() && !conn.is_readonly(rusqlite::MAIN_DB)? && !query_only()? {
            true => query::core_execute_batch(conn, None, locked, &[]),
            false => query::core_execute(env, conn, "PRAGMA optimize", no_params).map(|_| ()),
        }
    });
    singular_ok_or_error_tuple(env, result)
}

#[rustler::nif(schedule = "DirtyIo")]
fn query_with_changes<'a>(
    env: Env<'a>,
    handle: ResourceArc<XqliteConn>,
    sql: TextArg,
    params_term: Term<'a>,
) -> Term<'a> {
    let result = connection::with_conn(&handle, |conn| {
        query::core_query_with_changes(env, conn, &sql, params_term)
    });

    match result {
        Ok((qr, changes)) => encode_query_result_with_changes(env, &qr, changes),
        Err(err) => (error(), err).encode(env),
    }
}

#[rustler::nif(schedule = "DirtyIo")]
fn query_with_changes_cancellable<'a>(
    env: Env<'a>,
    handle: ResourceArc<XqliteConn>,
    sql: TextArg,
    params_term: Term<'a>,
    tokens_term: Term<'a>,
) -> Term<'a> {
    let token_bools = match crate::cancel::decode_tokens(tokens_term) {
        Ok(flags) => flags,
        Err(e) => return (error(), e).encode(env),
    };
    let result = connection::with_conn(&handle, |conn| {
        cancel_if_signalled(&token_bools)?;
        let _guard =
            ProgressHandlerGuard::new(&handle.progress_dispatch, null_mut(), token_bools);
        query::core_query_with_changes(env, conn, &sql, params_term)
    });

    match result {
        Ok((qr, changes)) => encode_query_result_with_changes(env, &qr, changes),
        Err(err) => (error(), err).encode(env),
    }
}

#[rustler::nif(schedule = "DirtyIo")]
fn query_cancellable<'a>(
    env: Env<'a>,
    handle: ResourceArc<XqliteConn>,
    sql: TextArg,
    params_term: Term<'a>,
    tokens_term: Term<'a>,
) -> Result<XqliteQueryResult<'a>, XqliteError> {
    let token_bools = crate::cancel::decode_tokens(tokens_term)?;
    connection::with_conn(&handle, |conn| {
        cancel_if_signalled(&token_bools)?;
        let _guard =
            ProgressHandlerGuard::new(&handle.progress_dispatch, null_mut(), token_bools);
        query::core_query(env, conn, &sql, params_term)
    })
}

#[rustler::nif(schedule = "DirtyIo")]
fn execute_cancellable<'a>(
    env: Env<'a>,
    handle: ResourceArc<XqliteConn>,
    sql: TextArg,
    params_term: Term<'a>,
    tokens_term: Term<'a>,
) -> Result<u64, XqliteError> {
    let token_bools = crate::cancel::decode_tokens(tokens_term)?;
    connection::with_conn(&handle, |conn| {
        cancel_if_signalled(&token_bools)?;
        let _guard =
            ProgressHandlerGuard::new(&handle.progress_dispatch, null_mut(), token_bools);
        query::core_execute(env, conn, &sql, params_term)
    })
}

#[rustler::nif(schedule = "DirtyIo")]
fn execute_batch_cancellable<'a>(
    env: Env<'a>,
    handle: ResourceArc<XqliteConn>,
    sql_batch: TextArg,
    tokens_term: Term<'a>,
) -> Term<'a> {
    let token_bools = match crate::cancel::decode_tokens(tokens_term) {
        Ok(flags) => flags,
        Err(e) => return (error(), e).encode(env),
    };
    let execution_result = connection::with_conn(&handle, |conn| {
        cancel_if_signalled(&token_bools)?;
        let _guard = ProgressHandlerGuard::new(
            &handle.progress_dispatch,
            null_mut(),
            token_bools.clone(),
        );
        query::core_execute_batch(conn, Some(&handle), &sql_batch, &token_bools)
    });
    singular_ok_or_error_tuple(env, execution_result)
}

#[rustler::nif(schedule = "DirtyIo")]
fn explain_analyze<'a>(
    env: Env<'a>,
    handle: ResourceArc<XqliteConn>,
    sql: TextArg,
    params_term: Term<'a>,
) -> Result<ExplainAnalyze, XqliteError> {
    connection::with_conn(&handle, |conn| {
        let dispatch = &handle.progress_dispatch;
        explain_analyze::core_explain_analyze(env, conn, dispatch, &sql, params_term)
    })
}

#[rustler::nif(schedule = "DirtyIo")]
fn autocommit(handle: ResourceArc<XqliteConn>) -> Result<bool, XqliteError> {
    connection::with_handle_on_any_stack(&handle, |db| {
        // SAFETY: `db` is the open connection's handle, and its Mutex is held.
        Ok(unsafe { ffi::sqlite3_get_autocommit(db) } != 0)
    })
}

#[rustler::nif(schedule = "DirtyIo")]
fn get_limit(
    handle: ResourceArc<XqliteConn>,
    category: rustler::Atom,
) -> Result<std::os::raw::c_int, XqliteError> {
    connection::with_conn(&handle, |conn| crate::limits::read(conn, category))
}

#[rustler::nif(schedule = "DirtyIo")]
fn put_limit(
    handle: ResourceArc<XqliteConn>,
    category: rustler::Atom,
    value: i64,
) -> Result<std::os::raw::c_int, XqliteError> {
    connection::with_conn(&handle, |conn| crate::limits::write(conn, category, value))
}

#[rustler::nif(schedule = "DirtyIo")]
fn txn_state<'a>(
    env: Env<'a>,
    handle: ResourceArc<XqliteConn>,
    db_name: NameOrAll,
) -> Result<Term<'a>, XqliteError> {
    let state =
        connection::with_handle_on_any_stack(&handle, |db| match db_name.as_deref() {
            // SAFETY: `db` is the open connection's handle, and its Mutex is held.
            Some(name) => unsafe { crate::schema::txn_state_of(db, name) },
            // SAFETY: as above; a NULL name asks for the highest state over every
            // attached database.
            None => Ok(unsafe { ffi::sqlite3_txn_state(db, std::ptr::null()) }),
        })?;

    let atom = match state {
        ffi::SQLITE_TXN_NONE => atoms::none(),
        ffi::SQLITE_TXN_READ => atoms::read(),
        ffi::SQLITE_TXN_WRITE => atoms::write(),
        _ => atoms::unknown(),
    };

    Ok(atom.encode(env))
}

#[rustler::nif(schedule = "DirtyIo")]
fn set_busy_policy(
    env: Env<'_>,
    handle: ResourceArc<XqliteConn>,
    max_retries: u32,
    max_elapsed_ms: u64,
    sleep_ms: u64,
) -> Term<'_> {
    let policy = busy_handler::BusyPolicy {
        max_retries,
        max_elapsed_ms,
        sleep_ms,
    };
    let result = connection::with_conn(&handle, |conn| {
        busy_handler::set_policy(conn, &handle, policy)
    });
    singular_ok_or_error_tuple(env, result)
}

#[rustler::nif(schedule = "DirtyIo")]
fn remove_busy_policy(env: Env<'_>, handle: ResourceArc<XqliteConn>) -> Term<'_> {
    let result =
        connection::with_conn(&handle, |conn| busy_handler::remove_policy(conn, &handle));
    singular_ok_or_error_tuple(env, result)
}

#[rustler::nif(schedule = "DirtyIo")]
fn register_busy_observer(
    env: Env<'_>,
    handle: ResourceArc<XqliteConn>,
    pid: rustler::LocalPid,
    tag: Atom,
) -> Term<'_> {
    let result = connection::with_conn(&handle, |conn| {
        busy_handler::register_observer(conn, &handle, HookSubscriber { pid, tag })
    });
    match result {
        Ok(id) => (ok(), id).encode(env),
        Err(err) => (error(), err).encode(env),
    }
}

#[rustler::nif(schedule = "DirtyIo")]
fn unregister_busy_observer(
    env: Env<'_>,
    handle: ResourceArc<XqliteConn>,
    observer_handle: u64,
) -> Term<'_> {
    let result = connection::with_conn(&handle, |conn| {
        busy_handler::unregister_observer(conn, &handle, observer_handle)
    });
    singular_ok_or_error_tuple(env, result)
}

#[rustler::nif(schedule = "DirtyIo")]
fn set_busy_timeout<'a>(
    env: Env<'a>,
    handle: ResourceArc<XqliteConn>,
    ms: Term<'a>,
) -> NifResult<Term<'a>> {
    let in_range = |ms: u64| ms <= std::ffi::c_int::MAX as u64;
    if ms.get_type() == TermType::Integer && !ms.decode().is_ok_and(in_range) {
        let refused = crate::error::invalid_pragma_value(env, atoms::busy_timeout(), ms);
        return Ok((error(), refused).encode(env));
    }
    let ms = ms.decode()?;
    let result =
        connection::with_conn(&handle, |conn| busy_handler::set_timeout(conn, &handle, ms));
    Ok(singular_ok_or_error_tuple(env, result))
}

/// Takes its arguments as terms: a statement or stream stands for its connection,
/// and an argument out of its range is answered, never raised.
#[rustler::nif(schedule = "DirtyIo")]
fn busy_delay<'a>(
    env: Env<'a>,
    handle: Term<'a>,
    retries: Term<'a>,
    elapsed_ms: Term<'a>,
    tokens_term: Term<'a>,
) -> Term<'a> {
    let refused = |argument, value| {
        let reason = crate::error::invalid_busy_delay_argument(env, argument, value);
        (error(), reason).encode(env)
    };
    let conn = handle
        .decode::<ResourceArc<XqliteConn>>()
        .or_else(|_| {
            handle
                .decode::<ResourceArc<XqliteStatement>>()
                .map(|s| s.conn_resource_arc.clone())
        })
        .or_else(|_| {
            handle
                .decode::<ResourceArc<XqliteStream>>()
                .map(|s| s.conn_resource_arc.clone())
        });

    match (conn, retries.decode::<u32>(), elapsed_ms.decode::<u64>()) {
        (Err(_), _, _) => refused(atoms::handle(), handle),
        (_, Err(_), _) => refused(atoms::retries(), retries),
        (_, _, Err(_)) => refused(atoms::elapsed_ms(), elapsed_ms),
        (Ok(conn), Ok(retries), Ok(elapsed_ms)) => {
            let delay = crate::cancel::decode_tokens(tokens_term).and_then(|tokens| {
                connection::with_conn(&conn, |_locked| {
                    cancel_if_signalled(&tokens)?;
                    Ok(busy_handler::delay(&conn, retries, elapsed_ms))
                })
            });
            match delay {
                Ok(Some(delay_ms)) => (ok(), delay_ms).encode(env),
                Ok(None) => (ok(), atoms::give_up()).encode(env),
                Err(e) => (error(), e).encode(env),
            }
        }
    }
}

#[rustler::nif(schedule = "DirtyIo")]
fn set_authorizer<'a>(
    env: Env<'a>,
    handle: ResourceArc<XqliteConn>,
    denied_actions: Term<'a>,
) -> Term<'a> {
    // Validate the whole list before touching the connection, so an
    // unrecognized atom installs nothing.
    let denied = match authorizer::parse_denied(denied_actions) {
        Ok(set) => set,
        Err(e) => return (error(), e).encode(env),
    };
    let result = connection::with_conn(&handle, |conn| authorizer::set(conn, &handle, denied));
    singular_ok_or_error_tuple(env, result)
}

#[rustler::nif(schedule = "DirtyIo")]
fn remove_authorizer(env: Env<'_>, handle: ResourceArc<XqliteConn>) -> Term<'_> {
    let result = connection::with_conn(&handle, |conn| authorizer::remove(conn, &handle));
    singular_ok_or_error_tuple(env, result)
}

#[rustler::nif(schedule = "DirtyIo")]
fn wal_checkpoint<'a>(
    env: Env<'a>,
    handle: ResourceArc<XqliteConn>,
    mode: rustler::Atom,
    db_name: TextArg,
) -> Result<Term<'a>, XqliteError> {
    let mode_int = match () {
        _ if mode == atoms::passive() => ffi::SQLITE_CHECKPOINT_PASSIVE,
        _ if mode == atoms::full() => ffi::SQLITE_CHECKPOINT_FULL,
        _ if mode == atoms::restart() => ffi::SQLITE_CHECKPOINT_RESTART,
        _ if mode == atoms::truncate() => ffi::SQLITE_CHECKPOINT_TRUNCATE,
        _ => return Err(XqliteError::InvalidCheckpointMode { mode }),
    };

    connection::with_conn(&handle, |conn| {
        crate::schema::require_db_name(conn, &db_name)?;
        let c_db_name = std::ffi::CString::new(db_name.as_str())
            .map_err(|_| XqliteError::NulErrorInString)?;
        // SAFETY: with_conn holds the connection Mutex. db handle is
        // valid for the duration of the closure. zDb is a valid
        // NUL-terminated string whose lifetime spans the FFI call.
        unsafe {
            let db = conn.handle();
            let mut wal_pages: std::os::raw::c_int = 0;
            let mut ckpt_pages: std::os::raw::c_int = 0;
            let rc = ffi::sqlite3_wal_checkpoint_v2(
                db,
                c_db_name.as_ptr(),
                mode_int,
                &mut wal_pages,
                &mut ckpt_pages,
            );

            // SQLite leaves both counts at -1 for a database whose WAL it did
            // not checkpoint: one not in WAL mode as this connection sees it
            // (SQLITE_OK), or one whose checkpoint lock another connection
            // holds (SQLITE_BUSY).
            let counts_unwritten = wal_pages == -1 && ckpt_pages == -1;

            match rc {
                ffi::SQLITE_OK if counts_unwritten => Err(XqliteError::NotInWalMode),
                ffi::SQLITE_OK | ffi::SQLITE_BUSY if !counts_unwritten => map_new(env)
                    .map_put(atoms::wal_pages(), wal_pages as i64)
                    .and_then(|map| {
                        map.map_put(atoms::checkpointed_pages(), ckpt_pages as i64)
                    })
                    .and_then(|map| map.map_put(atoms::busy(), rc == ffi::SQLITE_BUSY))
                    .map_err(|_| XqliteError::InternalEncodingError {
                        context: "Failed map create for wal_checkpoint".to_string(),
                    }),
                _ => {
                    let ffi_err = ffi::Error::new(rc);
                    let err_msg_ptr = ffi::sqlite3_errmsg(db);
                    let message = if err_msg_ptr.is_null() {
                        format!("sqlite3_wal_checkpoint_v2 failed (code {rc})")
                    } else {
                        std::ffi::CStr::from_ptr(err_msg_ptr)
                            .to_string_lossy()
                            .into_owned()
                    };
                    Err(XqliteError::from(rusqlite::Error::SqliteFailure(
                        ffi_err,
                        Some(message),
                    )))
                }
            }
        }
    })
}

#[rustler::nif(schedule = "DirtyIo")]
fn connection_stats<'a>(
    env: Env<'a>,
    handle: ResourceArc<XqliteConn>,
) -> Result<Term<'a>, XqliteError> {
    connection::with_conn(&handle, |conn| {
        // SAFETY: with_conn holds the connection Mutex; db handle valid
        // for the closure. Each `sqlite3_db_status64` call writes into
        // stack-local integers we own.
        unsafe {
            let db = conn.handle();

            let ops: &[(rustler::Atom, i32)] = &[
                (atoms::lookaside_used(), ffi::SQLITE_DBSTATUS_LOOKASIDE_USED),
                (atoms::cache_used(), ffi::SQLITE_DBSTATUS_CACHE_USED),
                (atoms::schema_used(), ffi::SQLITE_DBSTATUS_SCHEMA_USED),
                (atoms::stmt_used(), ffi::SQLITE_DBSTATUS_STMT_USED),
                (atoms::lookaside_hit(), ffi::SQLITE_DBSTATUS_LOOKASIDE_HIT),
                (
                    atoms::lookaside_miss_size(),
                    ffi::SQLITE_DBSTATUS_LOOKASIDE_MISS_SIZE,
                ),
                (
                    atoms::lookaside_miss_full(),
                    ffi::SQLITE_DBSTATUS_LOOKASIDE_MISS_FULL,
                ),
                (atoms::cache_hit(), ffi::SQLITE_DBSTATUS_CACHE_HIT),
                (atoms::cache_miss(), ffi::SQLITE_DBSTATUS_CACHE_MISS),
                (atoms::cache_write(), ffi::SQLITE_DBSTATUS_CACHE_WRITE),
                (atoms::deferred_fks(), ffi::SQLITE_DBSTATUS_DEFERRED_FKS),
                (
                    atoms::cache_used_shared(),
                    ffi::SQLITE_DBSTATUS_CACHE_USED_SHARED,
                ),
                (atoms::cache_spill(), ffi::SQLITE_DBSTATUS_CACHE_SPILL),
                (atoms::tempbuf_spill(), ffi::SQLITE_DBSTATUS_TEMPBUF_SPILL),
            ];

            let mut map = map_new(env);
            for (atom, op) in ops {
                let mut current: i64 = 0;
                let mut highwater: i64 = 0;
                let rc = ffi::sqlite3_db_status64(db, *op, &mut current, &mut highwater, 0);

                if rc != ffi::SQLITE_OK {
                    return Err(XqliteError::SqliteFailure {
                        code: rc & 0xFF,
                        extended_code: rc,
                        message: None,
                    });
                }

                // SQLite defines only the high-water half of the three lookaside
                // counts, reporting current as 0, and DEFERRED_FKS is a 0/1 flag.
                let value = match *op {
                    ffi::SQLITE_DBSTATUS_LOOKASIDE_HIT
                    | ffi::SQLITE_DBSTATUS_LOOKASIDE_MISS_SIZE
                    | ffi::SQLITE_DBSTATUS_LOOKASIDE_MISS_FULL => highwater.encode(env),
                    ffi::SQLITE_DBSTATUS_DEFERRED_FKS => (current != 0).encode(env),
                    _ => current.encode(env),
                };

                map = map.map_put(atom.encode(env), value).map_err(|_| {
                    XqliteError::InternalEncodingError {
                        context: format!("connection_stats map_put for op {op} failed"),
                    }
                })?;
            }

            Ok(map)
        }
    })
}

#[rustler::nif]
fn create_cancel_token() -> Result<ResourceArc<XqliteCancelToken>, XqliteError> {
    Ok(ResourceArc::new(XqliteCancelToken::new()))
}

// Takes the term undecoded: a cancel token is a reference and so is every
// other resource handle, so only the resource decode can tell them apart, and
// a typed argument would raise instead of answering.
#[rustler::nif]
fn is_cancel_token(term: Term<'_>) -> bool {
    term.decode::<ResourceArc<XqliteCancelToken>>().is_ok()
}

#[rustler::nif]
fn cancel_operation(env: Env<'_>, token: ResourceArc<XqliteCancelToken>) -> Term<'_> {
    token.cancel();
    ok().encode(env)
}

#[rustler::nif(schedule = "DirtyIo")]
fn get_pragma<'a>(
    env: Env<'a>,
    handle: ResourceArc<XqliteConn>,
    pragma_name: rustler::Binary<'a>,
) -> Result<Term<'a>, XqliteError> {
    connection::with_conn(&handle, |conn| {
        // SQLite reads both as 0 while our own callback holds the slot the
        // setting belongs to: wal_autocheckpoint while the master WAL hook
        // emulates the autocheckpoint, busy_timeout always, the busy slot being
        // xqlite's from the open on. Report the value the slot keeps instead.
        let name = pragma_name.as_slice();
        if name.eq_ignore_ascii_case(b"wal_autocheckpoint") {
            let pages = handle.wal_hook.autocheckpoint_pages.load(Ordering::Relaxed);
            Ok((pages as i64).encode(env))
        } else if name.eq_ignore_ascii_case(b"busy_timeout")
            && let Some(ms) = busy_handler::kept_timeout(&handle)
        {
            Ok(ms.encode(env))
        } else {
            pragma::get(env, conn, name)
        }
    })
}

#[rustler::nif(schedule = "DirtyIo")]
fn set_pragma<'a>(
    env: Env<'a>,
    handle: ResourceArc<XqliteConn>,
    pragma_name: rustler::Binary<'a>,
    value_term: Term<'a>,
) -> Result<Term<'a>, Term<'a>> {
    // SQLite reads a busy_timeout past c_int::MAX as 0 and drops the wait.
    let in_range = |ms: i64| (0..=i64::from(std::ffi::c_int::MAX)).contains(&ms);
    if pragma_name.as_slice().eq_ignore_ascii_case(b"busy_timeout")
        && !value_term.decode::<i64>().is_ok_and(in_range)
    {
        let refused =
            crate::error::invalid_pragma_value(env, atoms::busy_timeout(), value_term);
        return Err(refused);
    }

    connection::with_conn(&handle, |conn| {
        let is_autocheckpoint = pragma_name
            .as_slice()
            .eq_ignore_ascii_case(b"wal_autocheckpoint");
        // `PRAGMA wal_autocheckpoint` puts SQLite's own autocheckpoint wal_hook
        // in the slot, or empties it for 0 or less, evicting our master callback.
        // It does so as it compiles, so a write that fails later evicts it too.
        let _slot_taken_back = is_autocheckpoint.then(|| {
            DropGuard::new(&handle.wal_hook, |dispatch| {
                // SAFETY: with_conn holds the connection Mutex for the
                // duration of this closure; the WalDispatch lives in the
                // same XqliteConn as `conn` (drop-order safe).
                unsafe { crate::wal_hook::install_callback(conn, dispatch) };
            })
        });
        let result = pragma::set(env, conn, pragma_name.as_slice(), value_term)?;

        if is_autocheckpoint && let Ok(pages) = result.decode::<i64>() {
            let clamped = pages.clamp(i32::MIN as i64, i32::MAX as i64) as i32;
            handle
                .wal_hook
                .autocheckpoint_pages
                .store(clamped, Ordering::Relaxed);
        }

        Ok(result)
    })
    .map_err(|e| e.encode(env))
}

#[rustler::nif(schedule = "DirtyIo")]
fn begin(env: Env<'_>, handle: ResourceArc<XqliteConn>, mode: rustler::Atom) -> Term<'_> {
    let mode = match transaction::TransactionMode::from_atom(mode) {
        Ok(m) => m,
        Err(e) => return (error(), e).encode(env),
    };
    let execution_result =
        connection::with_conn(&handle, |conn| transaction::begin(conn, mode));
    singular_ok_or_error_tuple(env, execution_result)
}

#[rustler::nif(schedule = "DirtyIo")]
fn commit(env: Env<'_>, handle: ResourceArc<XqliteConn>) -> Term<'_> {
    let execution_result = connection::with_conn(&handle, transaction::commit);
    singular_ok_or_error_tuple(env, execution_result)
}

#[rustler::nif(schedule = "DirtyIo")]
fn rollback(env: Env<'_>, handle: ResourceArc<XqliteConn>) -> Term<'_> {
    let execution_result = connection::with_conn(&handle, transaction::rollback);
    singular_ok_or_error_tuple(env, execution_result)
}

#[rustler::nif(schedule = "DirtyIo")]
fn savepoint(env: Env<'_>, handle: ResourceArc<XqliteConn>, name: TextArg) -> Term<'_> {
    let execution_result =
        connection::with_conn(&handle, |conn| transaction::savepoint(conn, &name));
    singular_ok_or_error_tuple(env, execution_result)
}

#[rustler::nif(schedule = "DirtyIo")]
fn rollback_to_savepoint(
    env: Env<'_>,
    handle: ResourceArc<XqliteConn>,
    name: TextArg,
) -> Term<'_> {
    let execution_result = connection::with_conn(&handle, |conn| {
        transaction::rollback_to_savepoint(conn, &name)
    });
    singular_ok_or_error_tuple(env, execution_result)
}

#[rustler::nif(schedule = "DirtyIo")]
fn release_savepoint(
    env: Env<'_>,
    handle: ResourceArc<XqliteConn>,
    name: TextArg,
) -> Term<'_> {
    let execution_result =
        connection::with_conn(&handle, |conn| transaction::release_savepoint(conn, &name));
    singular_ok_or_error_tuple(env, execution_result)
}

#[rustler::nif(schedule = "DirtyIo")]
fn transaction_status(handle: ResourceArc<XqliteConn>) -> Result<bool, XqliteError> {
    connection::with_handle_on_any_stack(&handle, |db| {
        // SAFETY: `db` is the open connection's handle, and its Mutex is held.
        Ok(unsafe { ffi::sqlite3_get_autocommit(db) } == 0)
    })
}

#[rustler::nif(schedule = "DirtyIo")]
fn schema_databases(
    handle: ResourceArc<XqliteConn>,
) -> Result<Vec<DatabaseInfo>, XqliteError> {
    connection::with_conn(&handle, crate::schema::databases)
}

#[rustler::nif(schedule = "DirtyIo")]
fn schema_list_objects(
    handle: ResourceArc<XqliteConn>,
    db_name: NameOrAll,
) -> Result<Vec<SchemaObjectInfo>, XqliteError> {
    connection::with_conn(&handle, |conn| {
        crate::schema::list_objects(conn, db_name.as_deref())
    })
}

#[rustler::nif(schedule = "DirtyIo")]
fn schema_columns(
    handle: ResourceArc<XqliteConn>,
    table_name: TextArg,
) -> Result<Vec<ColumnInfo>, XqliteError> {
    connection::with_conn(&handle, |conn| crate::schema::columns(conn, &table_name))
}

#[rustler::nif(schedule = "DirtyIo")]
fn schema_foreign_keys(
    handle: ResourceArc<XqliteConn>,
    table_name: TextArg,
) -> Result<Vec<ForeignKeyInfo>, XqliteError> {
    connection::with_conn(&handle, |conn| {
        crate::schema::foreign_keys(conn, &table_name)
    })
}

#[rustler::nif(schedule = "DirtyIo")]
fn schema_indexes(
    handle: ResourceArc<XqliteConn>,
    table_name: TextArg,
) -> Result<Vec<IndexInfo>, XqliteError> {
    connection::with_conn(&handle, |conn| crate::schema::indexes(conn, &table_name))
}

#[rustler::nif(schedule = "DirtyIo")]
fn schema_index_columns(
    handle: ResourceArc<XqliteConn>,
    index_name: TextArg,
) -> Result<Vec<IndexColumnInfo>, XqliteError> {
    connection::with_conn(&handle, |conn| {
        crate::schema::index_columns(conn, &index_name)
    })
}

#[rustler::nif(schedule = "DirtyIo")]
fn get_create_sql(
    handle: ResourceArc<XqliteConn>,
    object_name: TextArg,
) -> Result<Option<String>, XqliteError> {
    connection::with_conn(&handle, |conn| {
        crate::schema::create_sql(conn, &object_name)
    })
}

#[rustler::nif(schedule = "DirtyIo")]
fn strict_rebuild<'a>(
    env: Env<'a>,
    handle: ResourceArc<XqliteConn>,
    statements: Term<'a>,
    db_name: TextArg,
    table: TextArg,
    schema_version: i64,
    stored_texts: Term<'a>,
) -> Term<'a> {
    let result = query::reject_interior_nul(&table).and_then(|()| {
        let statements = query::text_list(statements)?;
        let stored = query::text_list(stored_texts)?;
        connection::with_conn(&handle, |conn| {
            query::strict_rebuild(conn, &statements, &db_name, &table, schema_version, &stored)
        })
    });
    singular_ok_or_error_tuple(env, result)
}

#[rustler::nif(schedule = "DirtyIo")]
fn last_insert_rowid(handle: ResourceArc<XqliteConn>) -> Result<i64, XqliteError> {
    connection::with_handle_on_any_stack(&handle, |db| {
        // SAFETY: `db` is the open connection's handle, and its Mutex is held.
        Ok(unsafe { ffi::sqlite3_last_insert_rowid(db) })
    })
}

#[rustler::nif(schedule = "DirtyIo")]
fn changes(handle: ResourceArc<XqliteConn>) -> Result<u64, XqliteError> {
    connection::with_handle_on_any_stack(&handle, |db| {
        // SAFETY: `db` is the open connection's handle, and its Mutex is held.
        Ok(unsafe { ffi::sqlite3_changes64(db) } as u64)
    })
}

#[rustler::nif(schedule = "DirtyIo")]
fn total_changes(handle: ResourceArc<XqliteConn>) -> Result<u64, XqliteError> {
    connection::with_handle_on_any_stack(&handle, |db| {
        // SAFETY: `db` is the open connection's handle, and its Mutex is held.
        Ok(unsafe { ffi::sqlite3_total_changes64(db) } as u64)
    })
}

#[rustler::nif(schedule = "DirtyIo")]
fn stmt_prepare(
    conn_handle: ResourceArc<XqliteConn>,
    sql: TextArg,
) -> Result<ResourceArc<XqliteStatement>, XqliteError> {
    let conn_resource_arc_clone = conn_handle.clone();

    connection::with_conn(&conn_handle, |conn| {
        // SAFETY: with_conn holds the connection mutex for the duration of
        // this closure. The statement is owned by a holder that finalizes it
        // on every path out of this closure, until the XqliteStatement takes
        // it over.
        unsafe {
            let db_handle = conn.handle();
            let held = PreparedStmt::new(statement::prepare_one(db_handle, &sql)?);
            let parameter_count =
                ffi::sqlite3_bind_parameter_count(held.as_ptr()).max(0) as usize;
            let column_names = statement::column_names(held.as_ptr())?;

            let cell = Arc::new(AtomicPtr::new(held.as_ptr()));
            conn_resource_arc_clone.register_child(ChildHandle::Stmt(Arc::clone(&cell)))?;
            held.release();

            Ok(XqliteStatement::new(
                cell,
                conn_resource_arc_clone,
                column_names,
                parameter_count,
            ))
        }
    })
    .map(ResourceArc::new)
}

#[rustler::nif(schedule = "DirtyIo")]
fn stmt_bind<'a>(
    env: Env<'a>,
    stmt_handle: ResourceArc<XqliteStatement>,
    params_term: Term<'a>,
) -> Term<'a> {
    let result = stmt_handle.with_live_stmt(|stmt_ptr, conn| {
        // SAFETY: with_live_stmt holds the connection mutex and proved stmt_ptr live.
        unsafe { bind_statement(env, &stmt_handle, stmt_ptr, conn, params_term) }
    });

    singular_ok_or_error_tuple(env, result)
}

/// # Safety
/// The caller holds the Mutex of `conn`, and `stmt_ptr` is `stmt_handle`'s live statement.
unsafe fn bind_statement<'a>(
    env: Env<'a>,
    stmt_handle: &XqliteStatement,
    stmt_ptr: *mut ffi::sqlite3_stmt,
    conn: &Connection,
    params_term: Term<'a>,
) -> Result<(), XqliteError> {
    use crate::stream::{BindFailure, bind_params};

    // SAFETY: forwarded from this function's own contract.
    unsafe {
        let mid_run = ffi::sqlite3_stmt_busy(stmt_ptr) != 0;

        if mid_run && stmt_handle.takes_parameters() {
            return Err(XqliteError::StatementMidRun);
        }

        // SQLite refuses a bind on a statement whose run has ended, though its
        // next step would reset that statement unasked; resetting here lets
        // the bind land. The return code repeats the last step's error.
        if !mid_run {
            ffi::sqlite3_reset(stmt_ptr);
        }

        // The flag moves under the same lock as the bind, so a step that took
        // the lock straight after a bind answered `:ok` never reads it unset.
        match bind_params(env, stmt_ptr, conn.handle(), params_term) {
            Ok(()) => {
                stmt_handle.mark_parameters_set();
                Ok(())
            }
            Err(BindFailure::NothingBound(e)) => Err(e),
            Err(BindFailure::PartlyBound(e)) => {
                stmt_handle.clear_parameters_set();
                Err(e)
            }
        }
    }
}

#[rustler::nif(schedule = "DirtyIo")]
fn stmt_step<'a>(env: Env<'a>, stmt_handle: ResourceArc<XqliteStatement>) -> Term<'a> {
    use crate::stream::{process_single_step, stepped_to_row};

    let result = stmt_handle.with_live_stmt(|stmt_ptr, conn| {
        // Behind the liveness check the lock did: a finalized statement, and
        // one whose connection is closed, are answered as such whether or
        // not anything ever bound their parameters.
        stmt_handle.require_parameters_set()?;

        // An earlier batch read a row it could not decode after it had handed
        // back the rows it already had. Every function that reads a row
        // answers that error first and empties the slot; the statement itself
        // carries on at the row after the one SQLite stepped past.
        match stmt_handle.take_pending_error() {
            Some(pending) => Err(pending),
            // SAFETY: with_live_stmt holds the connection mutex and proved
            // stmt_ptr live.
            None => unsafe {
                let idle = ffi::sqlite3_stmt_busy(stmt_ptr) == 0;
                let stepped = process_single_step(env, stmt_ptr, conn.handle());
                stmt_handle.set_holds_row(stepped_to_row(&stepped));
                stepped.map_err(|failed| statement::busy_step(failed.into(), stmt_ptr, idle))
            },
        }
    });

    match result {
        Ok(Some(row_terms)) => (atoms::row(), row_terms).encode(env),
        Ok(None) => atoms::done().encode(env),
        Err(e) => (error(), e).encode(env),
    }
}

#[rustler::nif(schedule = "DirtyIo")]
fn stmt_multi_step<'a>(
    env: Env<'a>,
    stmt_handle: ResourceArc<XqliteStatement>,
    batch_size: i64,
) -> Term<'a> {
    stmt_multi_step_impl(env, stmt_handle, batch_size, Vec::new())
}

#[rustler::nif(schedule = "DirtyIo")]
fn stmt_multi_step_cancellable<'a>(
    env: Env<'a>,
    stmt_handle: ResourceArc<XqliteStatement>,
    batch_size: i64,
    tokens_term: Term<'a>,
) -> Term<'a> {
    match crate::cancel::decode_tokens(tokens_term) {
        Ok(token_bools) => stmt_multi_step_impl(env, stmt_handle, batch_size, token_bools),
        Err(e) => (error(), e).encode(env),
    }
}

fn stmt_multi_step_impl<'a>(
    env: Env<'a>,
    stmt_handle: ResourceArc<XqliteStatement>,
    batch_size: i64,
    token_bools: Vec<std::sync::Arc<std::sync::atomic::AtomicBool>>,
) -> Term<'a> {
    if batch_size < 1 {
        let details = map_new(env)
            .map_put(atoms::provided(), batch_size)
            .and_then(|m| m.map_put(atoms::minimum(), 1_usize));
        return match details {
            Ok(details_map) => {
                (error(), (atoms::invalid_batch_size(), details_map)).encode(env)
            }
            Err(_) => {
                let e = XqliteError::InternalEncodingError {
                    context: "Failed to create details map for InvalidBatchSize".to_string(),
                };
                (error(), e).encode(env)
            }
        };
    }

    let result = stmt_handle.with_live_stmt(|stmt_ptr, conn| {
        // SAFETY: with_live_stmt holds the connection mutex and proved stmt_ptr live.
        unsafe { step_rows(env, &stmt_handle, stmt_ptr, conn, batch_size, token_bools) }
    });

    let answer = result.and_then(|(rows, done)| {
        map_new(env)
            .map_put(atoms::rows(), rows)
            .and_then(|map| map.map_put(atoms::done(), done))
            .map_err(|_| XqliteError::InternalEncodingError {
                context: "Failed to create result map for stmt_multi_step".to_string(),
            })
    });
    answer.encode(env)
}

/// # Safety
/// As `bind_statement`.
unsafe fn step_rows<'a>(
    env: Env<'a>,
    stmt_handle: &XqliteStatement,
    stmt_ptr: *mut ffi::sqlite3_stmt,
    conn: &Connection,
    batch_size: i64,
    token_bools: Vec<std::sync::Arc<std::sync::atomic::AtomicBool>>,
) -> Result<(Vec<Vec<Term<'a>>>, bool), XqliteError> {
    use crate::stream::{StepFailure, process_single_step, stepped_to_row};

    let mut rows: Vec<Vec<Term<'a>>> = Vec::new();
    let mut done = false;

    // SAFETY: forwarded from this function's own contract.
    unsafe {
        // Behind the liveness check the lock did, exactly as in `stmt_step`.
        stmt_handle.require_parameters_set()?;

        // An earlier batch ended on a row it could not decode after it had
        // handed back the rows it already had. Answer that error now and
        // empty the slot: the statement itself carries on at the row after
        // the one SQLite stepped past.
        if let Some(pending) = stmt_handle.take_pending_error() {
            return Err(pending);
        }

        let idle = ffi::sqlite3_stmt_busy(stmt_ptr) == 0;
        if idle {
            cancel_if_signalled(&token_bools)?;
        }

        // with_live_stmt holds the connection Mutex, satisfying the guard's
        // contract.
        let _guard = ProgressHandlerGuard::new(
            &stmt_handle.conn_resource_arc.progress_dispatch,
            stmt_ptr,
            token_bools,
        );

        for _ in 0..batch_size {
            let stepped = process_single_step(env, stmt_ptr, conn.handle());
            stmt_handle.set_holds_row(stepped_to_row(&stepped));
            match stepped {
                Ok(Some(row_terms)) => rows.push(row_terms),
                Ok(None) => {
                    done = true;
                    break;
                }
                // The step itself failed, so no row was stepped past and the run
                // is over: answer now and discard the batch's rows, exactly as a
                // cancellation does.
                Err(StepFailure::Failed(e)) => {
                    return Err(statement::busy_step(e, stmt_ptr, idle));
                }
                Err(StepFailure::Unreadable(e)) => {
                    // The row is lost either way. Hand back the rows this
                    // batch had already read and hold the error for the next
                    // call that reads a row — unless there are none, when it
                    // is answered now.
                    if rows.is_empty() {
                        return Err(e);
                    }

                    stmt_handle.store_pending_error(e);
                    break;
                }
            }
        }
        Ok((rows, done))
    }
}

#[rustler::nif(schedule = "DirtyIo")]
fn stmt_run_cancellable<'a>(
    env: Env<'a>,
    stmt_handle: ResourceArc<XqliteStatement>,
    params_term: Term<'a>,
    max_rows: i64,
    tokens_term: Term<'a>,
) -> Term<'a> {
    let token_bools = match crate::cancel::decode_tokens(tokens_term) {
        Ok(token_bools) if max_rows >= 1 => token_bools,
        // Refuses the size before it looks at the statement.
        Ok(unread) => return stmt_multi_step_impl(env, stmt_handle, max_rows, unread),
        Err(e) => return (error(), e).encode(env),
    };

    let result = stmt_handle.with_live_stmt(|stmt_ptr, conn| {
        let total_before = conn.total_changes();
        // SAFETY: with_live_stmt holds the connection mutex and proved stmt_ptr live.
        unsafe {
            // The bind alone lets a statement without parameters go on with its run.
            if ffi::sqlite3_stmt_busy(stmt_ptr) != 0 {
                return Err(XqliteError::StatementMidRun);
            }
            bind_statement(env, &stmt_handle, stmt_ptr, conn, params_term)?;
            let run = step_rows(env, &stmt_handle, stmt_ptr, conn, max_rows, token_bools)
                .and_then(|(rows, done)| Ok((statement::column_names(stmt_ptr)?, rows, done)));

            // Whether a busy answer can be retried is judged after this closure, so every
            // failed run ends here, with nothing left that the next call does not set anew.
            if !matches!(run, Ok((_, _, false))) {
                let ended = statement::end_run(conn.handle(), stmt_ptr, ffi::sqlite3_reset);
                ffi::sqlite3_clear_bindings(stmt_ptr);
                stmt_handle.mark_parameters_set();
                if stmt_handle.take_holds_row() {
                    ended?;
                }
            }
            let (columns, rows, done) = run?;
            let changes = match done {
                true => query::changes_since(conn, total_before),
                false => 0,
            };
            Ok((columns, rows, done, changes, total_before))
        }
    });

    let answer = result.and_then(|(columns, rows, done, changes, total_before)| {
        map_new(env)
            .map_put(atoms::columns(), columns)
            .and_then(|map| map.map_put(atoms::rows(), rows))
            .and_then(|map| map.map_put(atoms::done(), done))
            .and_then(|map| map.map_put(atoms::changes(), changes))
            .and_then(|map| map.map_put(atoms::total_changes_before(), total_before))
            .map_err(|_| XqliteError::InternalEncodingError {
                context: "Failed to create result map for stmt_run_cancellable".to_string(),
            })
    });
    answer.encode(env)
}

#[rustler::nif(schedule = "DirtyIo")]
fn stmt_reset(env: Env<'_>, stmt_handle: ResourceArc<XqliteStatement>) -> Term<'_> {
    let result = connection::with_handle_on_any_stack(&stmt_handle.conn_resource_arc, |db| {
        let stmt = NonNull::new(stmt_handle.atomic_raw_stmt.load(Ordering::Acquire))
            .ok_or(XqliteError::StatementFinalized)?;
        // The statement starts from the top, so an error held back from an
        // earlier batch belongs to a run that is over.
        let _ = stmt_handle.take_pending_error();
        let holds_row = stmt_handle.take_holds_row();

        // SAFETY: the Mutex of the connection `db` is held, and under it a cell that is
        // not null holds a live statement of that connection.
        let ended = unsafe { statement::end_run(db, stmt.as_ptr(), ffi::sqlite3_reset) };
        match holds_row {
            true => ended,
            false => Ok(()),
        }
    });
    singular_ok_or_error_tuple(env, result)
}

#[rustler::nif(schedule = "DirtyIo")]
fn stmt_clear_bindings(env: Env<'_>, stmt_handle: ResourceArc<XqliteStatement>) -> Term<'_> {
    let result = connection::with_handle_on_any_stack(&stmt_handle.conn_resource_arc, |_db| {
        let stmt_ptr = NonNull::new(stmt_handle.atomic_raw_stmt.load(Ordering::Acquire))
            .ok_or(XqliteError::StatementFinalized)?
            .as_ptr();
        // `sqlite3_clear_bindings` has no mid-run check where every
        // `sqlite3_bind_*` answers SQLITE_MISUSE, so a clear between two rows
        // releases the values in place and every row left in the run reads
        // NULL. The tell is read and answered under the same lock as the
        // clear, so the statement is in one state for both.
        //
        // SAFETY: the connection's Mutex is held, and under it a cell that is
        // not null holds a live statement of that connection.
        let mid_run = unsafe { ffi::sqlite3_stmt_busy(stmt_ptr) } != 0;

        match mid_run && stmt_handle.takes_parameters() {
            true => Err(XqliteError::StatementMidRun),
            false => {
                // SAFETY: as above. sqlite3_clear_bindings always returns SQLITE_OK.
                unsafe { ffi::sqlite3_clear_bindings(stmt_ptr) };
                stmt_handle.mark_parameters_set();
                Ok(())
            }
        }
    });

    singular_ok_or_error_tuple(env, result)
}

#[rustler::nif(schedule = "DirtyIo")]
fn stmt_column_names(
    stmt_handle: ResourceArc<XqliteStatement>,
) -> Result<Vec<String>, XqliteError> {
    let live = connection::with_handle_on_any_stack(&stmt_handle.conn_resource_arc, |_db| {
        let stmt = NonNull::new(stmt_handle.atomic_raw_stmt.load(Ordering::Acquire))
            .ok_or(XqliteError::StatementFinalized)?;
        // SAFETY: the connection's Mutex is held, and under it a cell that is
        // not null holds a live statement of that connection.
        unsafe { statement::column_names(stmt.as_ptr()) }
    });

    match live {
        Ok(names) => Ok(names),
        Err(XqliteError::StatementFinalized) | Err(XqliteError::ConnectionClosed) => {
            Ok(stmt_handle.column_names.clone())
        }
        Err(e) => Err(e),
    }
}

#[rustler::nif(schedule = "DirtyIo")]
fn stmt_finalize(env: Env<'_>, stmt_handle: ResourceArc<XqliteStatement>) -> Term<'_> {
    singular_ok_or_error_tuple(env, stmt_handle.take_and_finalize())
}

#[rustler::nif(schedule = "DirtyIo")]
fn stream_open<'a>(
    env: Env<'a>,
    conn_handle: ResourceArc<XqliteConn>,
    sql: TextArg,
    params_term: Term<'a>,
) -> Result<ResourceArc<XqliteStream>, XqliteError> {
    let conn_resource_arc_clone = conn_handle.clone();

    connection::with_conn(&conn_handle, |conn| {
        // SAFETY: with_conn holds the connection mutex for the duration of
        // this closure. All FFI calls below operate on the db_handle and
        // the statement prepare_one returned, both owned by this connection.
        // The statement is owned by a holder that finalizes it on every path
        // out of this closure, until the stream takes it over.
        unsafe {
            let db_handle = conn.handle();
            let held = PreparedStmt::new(statement::prepare_one(db_handle, &sql)?);
            let column_names = statement::column_names(held.as_ptr())?;
            stream::bind_params(env, held.as_ptr(), db_handle, params_term)?;

            let cell = Arc::new(AtomicPtr::new(held.as_ptr()));
            conn_resource_arc_clone.register_child(ChildHandle::Stmt(Arc::clone(&cell)))?;
            held.release();

            Ok(XqliteStream::new(
                cell,
                conn_resource_arc_clone,
                column_names,
            ))
        }
    })
    .map(ResourceArc::new)
}

#[rustler::nif(schedule = "DirtyIo")]
fn stream_get_columns(
    stream_handle: ResourceArc<XqliteStream>,
) -> Result<Vec<String>, XqliteError> {
    Ok(stream_handle.column_names.clone())
}

#[rustler::nif(schedule = "DirtyIo")]
fn stream_close(env: Env<'_>, stream_handle: ResourceArc<XqliteStream>) -> Term<'_> {
    singular_ok_or_error_tuple(env, stream_handle.take_and_finalize_atomic_stmt())
}

#[rustler::nif(schedule = "DirtyIo")]
fn stream_fetch<'a>(
    env: Env<'a>,
    stream_handle: ResourceArc<XqliteStream>,
    batch_size_term: Term<'a>,
) -> Term<'a> {
    stream_fetch_impl(env, stream_handle, batch_size_term, Vec::new())
}

#[rustler::nif(schedule = "DirtyIo")]
fn stream_fetch_cancellable<'a>(
    env: Env<'a>,
    stream_handle: ResourceArc<XqliteStream>,
    batch_size_term: Term<'a>,
    tokens_term: Term<'a>,
) -> Term<'a> {
    match crate::cancel::decode_tokens(tokens_term) {
        Ok(token_bools) => stream_fetch_impl(env, stream_handle, batch_size_term, token_bools),
        Err(e) => (error(), e).encode(env),
    }
}

fn stream_fetch_impl<'a>(
    env: Env<'a>,
    stream_handle: ResourceArc<XqliteStream>,
    batch_size_term: Term<'a>,
    token_bools: Vec<std::sync::Arc<std::sync::atomic::AtomicBool>>,
) -> Term<'a> {
    let create_and_encode_error = |env_closure: Env<'a>,
                                   final_provided_term: Term<'a>|
     -> Term<'a> {
        match map_new(env_closure)
            .map_put(atoms::provided(), final_provided_term)
            .and_then(|map| map.map_put(atoms::minimum(), 1_usize))
        {
            Ok(details_map) => {
                (error(), (atoms::invalid_batch_size(), details_map)).encode(env_closure)
            }
            Err(_map_create_err) => {
                let xql_err = XqliteError::InternalEncodingError {
                    context: "Failed to create details map for InvalidBatchSize".to_string(),
                };
                (error(), xql_err).encode(env_closure)
            }
        }
    };

    // `provided` is the caller's own term, whatever it was: this function takes
    // it and judges it, where the statement function's `i64` argument makes
    // rustler refuse a wrong type before the function runs.
    let batch_size_i64: i64 = match batch_size_term.decode::<i64>() {
        Ok(val) if val >= 1 => val,
        Ok(_) | Err(_) => return create_and_encode_error(env, batch_size_term),
    };

    let batch_size = match usize::try_from(batch_size_i64) {
        Ok(val) => val,
        Err(_) => {
            let xql_err = XqliteError::InternalEncodingError {
                context: format!(
                    "Failed to convert valid i64 batch_size ({batch_size_i64}) to usize"
                ),
            };
            return (error(), xql_err).encode(env);
        }
    };

    connection::with_conn_or_error(&stream_handle.conn_resource_arc, |conn| {
        Ok(fetch_batch(
            env,
            &stream_handle,
            conn,
            batch_size,
            token_bools,
        ))
    })
    .unwrap_or_else(|refused_stack| (error(), refused_stack).encode(env))
}

/// The part of a fetch that runs in the lock hold of `with_conn_or_error`, which gives `conn`.
fn fetch_batch<'a>(
    env: Env<'a>,
    stream_handle: &XqliteStream,
    conn: Result<&Connection, XqliteError>,
    batch_size: usize,
    token_bools: Vec<std::sync::Arc<std::sync::atomic::AtomicBool>>,
) -> Term<'a> {
    use crate::stream::step_under_names;

    // The connection is proven open before the statement pointer is read: a
    // connection that was closed finalized this stream on its way out, so a
    // null pointer alone can no longer tell an exhausted stream from a closed
    // connection, and the caller must still hear `:connection_closed`.
    //
    // Do NOT pre-size to `batch_size`: it is an unvalidated user integer, and
    // `Vec::with_capacity(huge)` aborts the VM via `handle_alloc_error` before a
    // single row is read (a pathological value requests petabytes up front).
    // Grow on demand instead, exactly like `stmt_multi_step_impl`.
    let mut fetched_rows: Vec<Vec<Term<'a>>> = Vec::new();
    let mut stream_definitively_exhausted = false;

    let conn_ref = match conn {
        Ok(conn) => conn,
        Err(closed_or_poisoned) => {
            // SAFETY: the Mutex is held, a poisoned one too, and a closed connection left the
            // cell null. The registry result is dropped: the caller has to hear about `conn`.
            let _ = unsafe { finalize_stream_stmt_locked(stream_handle) };
            return (error(), closed_or_poisoned).encode(env);
        }
    };

    // An earlier batch ended on a step error after handing back the rows it
    // had read. Answer that error now, before the loop: the statement is
    // already finalized, so its null pointer would otherwise report `:done`
    // and the stream would look complete.
    if let Some(pending) = stream_handle.take_pending_error() {
        return (error(), pending).encode(env);
    }

    // SAFETY: conn_ref is valid (checked above). The handle is used only
    // for sqlite3_errmsg within process_single_step.
    let db_handle_for_errors = unsafe { conn_ref.handle() };

    let stmt_ptr = stream_handle.atomic_raw_stmt.load(Ordering::Acquire);
    // SAFETY: the connection Mutex is held, and a non-null pointer is this stream's
    // live statement.
    let fresh = !stmt_ptr.is_null() && unsafe { ffi::sqlite3_stmt_busy(stmt_ptr) } == 0;
    if fresh && let Err(cancelled) = cancel_if_signalled(&token_bools) {
        // SAFETY: the connection Mutex is held. The registry result is dropped: a
        // cancelled fetch closes the stream, as a cancelled step does below.
        let _ = unsafe { finalize_stream_stmt_locked(stream_handle) };
        return (error(), cancelled).encode(env);
    }

    // The progress guard is a local of this function, whose return
    // drops it while the connection Mutex is still held, which is the guard's
    // contract: HookList frees the old subscriber vector right after its
    // atomic swap, while the C progress callback reads that vector without a
    // lock. Unregistering with the Mutex released would be a use-after-free
    // inside the callback.
    let _progress_guard = ProgressHandlerGuard::new(
        &stream_handle.conn_resource_arc.progress_dispatch,
        stmt_ptr,
        token_bools,
    );

    let fetch_outcome =
        connection::rearm_and_judge(conn_ref, &stream_handle.conn_resource_arc, || {
            for _ in 0..batch_size {
                let current_stmt_ptr = stream_handle.atomic_raw_stmt.load(Ordering::Acquire);
                if current_stmt_ptr.is_null() {
                    stream_definitively_exhausted = true;
                    break;
                }

                // SAFETY: current_stmt_ptr was loaded non-null from the AtomicPtr
                // above. The connection Mutex is held, so the db_handle is valid for
                // error reporting.
                match unsafe {
                    step_under_names(
                        env,
                        current_stmt_ptr,
                        db_handle_for_errors,
                        &stream_handle.column_names,
                        fresh && fetched_rows.is_empty(),
                    )
                } {
                    Ok(Some(row_terms)) => {
                        fetched_rows.push(row_terms);
                    }
                    Ok(None) => {
                        stream_definitively_exhausted = true;
                        // SAFETY: the connection Mutex is held for the whole loop. The
                        // registry result is dropped: the caller is being told the
                        // stream is done, which is the answer that matters here.
                        let _ = unsafe { finalize_stream_stmt_locked(stream_handle) };
                        break;
                    }
                    // A busy answer before any row of the run is answered at once
                    // with the statement reset and kept, so the next fetch starts
                    // it over. Every other error finalizes the statement, so a
                    // failed step and a row that cannot be read are both held
                    // back the same way: there is nothing left to carry on
                    // with, and the rows already read still belong to the
                    // caller. A cancellation is the exception below — it is
                    // answered at once and its batch's rows go with it.
                    Err(e) => {
                        let unread = fresh && fetched_rows.is_empty();
                        // SAFETY: the connection Mutex is held and current_stmt_ptr is live.
                        let e = unsafe { statement::busy_step(e, current_stmt_ptr, unread) };
                        if unread && matches!(e, XqliteError::DatabaseBusy { .. }) {
                            return Err(e);
                        }
                        stream_definitively_exhausted = true;
                        // SAFETY: the connection Mutex is held for the whole loop.
                        let e = match unsafe { finalize_stream_stmt_locked(stream_handle) } {
                            Ok(()) | Err(XqliteError::LockError(_)) => e,
                            // SAFETY: not idle, so the finalized statement is never touched.
                            Err(end) => unsafe { statement::busy_step(end, stmt_ptr, false) },
                        };

                        // A cancellation discards the batch, as the stream's
                        // contract says. Any other error hands back the rows
                        // this batch had already read and waits for the next
                        // fetch — unless there are none, when it answers now.
                        if fetched_rows.is_empty()
                            || matches!(e, XqliteError::OperationCancelled)
                        {
                            return Err(e);
                        }

                        stream_handle.store_pending_error(e);
                        break;
                    }
                }
            }

            Ok(())
        });

    if let Err(err) = fetch_outcome {
        return (error(), err).encode(env);
    }

    if !fetched_rows.is_empty() {
        match map_new(env).map_put(atoms::rows(), fetched_rows) {
            Ok(result_map) => (ok(), result_map).encode(env),
            Err(_) => (
                error(),
                XqliteError::InternalEncodingError {
                    context: "map_new fail for fetched rows".into(),
                },
            )
                .encode(env),
        }
    } else if stream_definitively_exhausted {
        atoms::done().encode(env)
    } else {
        match map_new(env).map_put(atoms::rows(), Vec::<Vec<Term<'a>>>::new()) {
            Ok(result_map) => (ok(), result_map).encode(env),
            Err(_) => (
                error(),
                XqliteError::InternalEncodingError {
                    context: "map_new fail for empty non-done".into(),
                },
            )
                .encode(env),
        }
    }
}

#[rustler::nif(schedule = "DirtyIo")]
fn compile_options(handle: ResourceArc<XqliteConn>) -> Result<Vec<String>, XqliteError> {
    connection::with_conn(&handle, |conn| {
        let mut stmt = conn.prepare("PRAGMA compile_options;")?;
        let opts: Vec<String> = stmt
            .query_map([], |row| row.get(0))?
            .collect::<Result<Vec<_>, _>>()?;
        Ok(opts)
    })
}

#[rustler::nif]
fn sqlite_version() -> Result<String, XqliteError> {
    // SAFETY: sqlite3_libversion() is thread-safe, requires no setup, and returns
    // a pointer to a static string compiled into SQLite. Never null in practice,
    // but we check defensively.
    let version_ptr = unsafe { rusqlite::ffi::sqlite3_libversion() };
    if version_ptr.is_null() {
        return Err(XqliteError::InternalEncodingError {
            context: "sqlite3_libversion returned a null pointer".to_string(),
        });
    }
    // SAFETY: version_ptr is non-null (checked above) and points to a valid,
    // null-terminated, static C string.
    let version_cstr = unsafe { std::ffi::CStr::from_ptr(version_ptr) };
    Ok(version_cstr.to_string_lossy().into_owned())
}

#[rustler::nif]
fn register_log_hook(env: Env<'_>, pid: rustler::LocalPid, tag: Atom) -> Term<'_> {
    match crate::log_hook::register(HookSubscriber { pid, tag }) {
        Ok(id) => (ok(), id).encode(env),
        Err(err) => (error(), err).encode(env),
    }
}

#[rustler::nif]
fn unregister_log_hook(env: Env<'_>, id: u64) -> Term<'_> {
    singular_ok_or_error_tuple(env, crate::log_hook::unregister(id))
}

#[rustler::nif(schedule = "DirtyIo")]
fn register_update_hook(
    env: Env<'_>,
    handle: ResourceArc<XqliteConn>,
    pid: rustler::LocalPid,
    tag: Atom,
) -> Term<'_> {
    let result = connection::with_conn(&handle, |_conn| {
        Ok(handle.update_hook.register(HookSubscriber { pid, tag }))
    });
    match result {
        Ok(id) => (ok(), id).encode(env),
        Err(err) => (error(), err).encode(env),
    }
}

#[rustler::nif(schedule = "DirtyIo")]
fn unregister_update_hook(env: Env<'_>, handle: ResourceArc<XqliteConn>, id: u64) -> Term<'_> {
    let result = connection::with_conn(&handle, |_conn| {
        handle.update_hook.unregister(id);
        Ok(())
    });
    singular_ok_or_error_tuple(env, result)
}

#[rustler::nif(schedule = "DirtyIo")]
fn register_wal_hook(
    env: Env<'_>,
    handle: ResourceArc<XqliteConn>,
    pid: rustler::LocalPid,
    tag: Atom,
) -> Term<'_> {
    let result = connection::with_conn(&handle, |_conn| {
        Ok(handle.wal_hook.list.register(HookSubscriber { pid, tag }))
    });
    match result {
        Ok(id) => (ok(), id).encode(env),
        Err(err) => (error(), err).encode(env),
    }
}

#[rustler::nif(schedule = "DirtyIo")]
fn unregister_wal_hook(env: Env<'_>, handle: ResourceArc<XqliteConn>, id: u64) -> Term<'_> {
    let result = connection::with_conn(&handle, |_conn| {
        handle.wal_hook.list.unregister(id);
        Ok(())
    });
    singular_ok_or_error_tuple(env, result)
}

#[rustler::nif(schedule = "DirtyIo")]
fn register_commit_hook(
    env: Env<'_>,
    handle: ResourceArc<XqliteConn>,
    pid: rustler::LocalPid,
    tag: Atom,
) -> Term<'_> {
    let result = connection::with_conn(&handle, |_conn| {
        Ok(handle.commit_hook.register(HookSubscriber { pid, tag }))
    });
    match result {
        Ok(id) => (ok(), id).encode(env),
        Err(err) => (error(), err).encode(env),
    }
}

#[rustler::nif(schedule = "DirtyIo")]
fn unregister_commit_hook(env: Env<'_>, handle: ResourceArc<XqliteConn>, id: u64) -> Term<'_> {
    let result = connection::with_conn(&handle, |_conn| {
        handle.commit_hook.unregister(id);
        Ok(())
    });
    singular_ok_or_error_tuple(env, result)
}

#[rustler::nif(schedule = "DirtyIo")]
fn register_rollback_hook(
    env: Env<'_>,
    handle: ResourceArc<XqliteConn>,
    pid: rustler::LocalPid,
    tag: Atom,
) -> Term<'_> {
    let result = connection::with_conn(&handle, |_conn| {
        Ok(handle.rollback_hook.register(HookSubscriber { pid, tag }))
    });
    match result {
        Ok(id) => (ok(), id).encode(env),
        Err(err) => (error(), err).encode(env),
    }
}

#[rustler::nif(schedule = "DirtyIo")]
fn unregister_rollback_hook(
    env: Env<'_>,
    handle: ResourceArc<XqliteConn>,
    id: u64,
) -> Term<'_> {
    let result = connection::with_conn(&handle, |_conn| {
        handle.rollback_hook.unregister(id);
        Ok(())
    });
    singular_ok_or_error_tuple(env, result)
}

#[rustler::nif(schedule = "DirtyIo")]
fn register_progress_hook(
    env: Env<'_>,
    handle: ResourceArc<XqliteConn>,
    pid: rustler::LocalPid,
    every_n: u32,
    tag: Atom,
) -> Term<'_> {
    if every_n == 0 {
        let err = XqliteError::InvalidOption {
            key: atoms::every_n(),
            value: every_n,
        };
        return (error(), err).encode(env);
    }

    let result = connection::with_conn(&handle, |_conn| {
        let subscriber = HookSubscriber { pid, tag };
        let progress_subscriber =
            crate::progress_dispatch::ProgressSubscriber::new(subscriber, every_n);
        Ok(handle
            .progress_dispatch
            .subscribers
            .register(progress_subscriber))
    });

    match result {
        Ok(id) => (ok(), id).encode(env),
        Err(err) => (error(), err).encode(env),
    }
}

#[rustler::nif(schedule = "DirtyIo")]
fn unregister_progress_hook(
    env: Env<'_>,
    handle: ResourceArc<XqliteConn>,
    id: u64,
) -> Term<'_> {
    let result = connection::with_conn(&handle, |_conn| {
        // Idempotent — true if removed, false if no matching id; both
        // are :ok at the API layer (the user shouldn't have to track
        // whether a particular handle is still live).
        let _ = handle.progress_dispatch.subscribers.unregister(id);
        Ok(())
    });
    singular_ok_or_error_tuple(env, result)
}

#[rustler::nif(schedule = "DirtyIo")]
fn serialize<'a>(
    env: Env<'a>,
    handle: ResourceArc<XqliteConn>,
    db_name: TextArg,
) -> Result<rustler::Binary<'a>, XqliteError> {
    connection::with_conn(&handle, |conn| {
        if crate::schema::require_db_name(conn, &db_name)? == ffi::SQLITE_TXN_WRITE {
            return Err(XqliteError::TransactionInProgress);
        }
        // Only the unused temp database has no B-tree yet; the page_count read would create it.
        conn.is_readonly(db_name.as_str())
            .map_err(|_no_btree| XqliteError::NoPages)?;
        let c_db_name = std::ffi::CString::new(db_name.as_str())
            .map_err(|_| XqliteError::NulErrorInString)?;
        let image = handle.busy_flags.own_read(|| {
            let pages: i64 =
                conn.pragma_query_value(Some(db_name.as_str()), "page_count", |row| {
                    row.get(0)
                })?;
            let mut size = 0;
            // SAFETY: with_conn holds the Mutex, so `handle()` is the live `sqlite3*`.
            let mut image_with = |flags| unsafe {
                ffi::sqlite3_serialize(conn.handle(), c_db_name.as_ptr(), &mut size, flags)
            };
            let shared = image_with(ffi::SQLITE_SERIALIZE_NOCOPY);
            let copied = if shared.is_null() {
                image_with(0)
            } else {
                null_mut()
            };
            // SAFETY: `copied` is NULL or a buffer SQLite allocated for this call alone.
            let _freed =
                DropGuard::new(copied, |buffer| unsafe { ffi::sqlite3_free(buffer.cast()) });
            let image = if shared.is_null() { copied } else { shared };
            if image.is_null() {
                return Err(serialize_failure(conn, pages));
            }
            let size =
                usize::try_from(size).map_err(|_| XqliteError::InternalEncodingError {
                    context: format!("sqlite3_serialize answered an image of {size} bytes"),
                })?;
            // SAFETY: `image` holds `size` bytes, unchanged until `_freed` or the Mutex goes.
            let bytes = unsafe { std::slice::from_raw_parts(image, size) };
            session::to_owned_binary(bytes, "serialized database")
        })?;
        Ok(image.release(env))
    })
}

/// What a NULL from `sqlite3_serialize` means. With no code SQLite ran out of
/// memory or could not read a page; SQLite's own code, fresh after xqlite's `page_count` read,
/// names the cause SQLite recorded, and no code with no pages is a database with
/// none to copy, such as an empty one whose first page SQLite cannot write.
pub(crate) fn serialize_failure(conn: &Connection, pages: i64) -> XqliteError {
    // SAFETY: the caller holds the connection Mutex, so `handle()` is the live
    // `sqlite3*` and no other call runs on it.
    let code = unsafe { ffi::sqlite3_extended_errcode(conn.handle()) };
    match (code, pages) {
        (ffi::SQLITE_OK, 0) => XqliteError::NoPages,
        (ffi::SQLITE_OK, _) => XqliteError::SqliteFailure {
            code: ffi::SQLITE_NOMEM,
            extended_code: ffi::SQLITE_NOMEM,
            message: Some("out of memory".to_string()),
        },
        (code, _) => busy_handler::ffi_rc_to_error(conn, "sqlite3_serialize", code),
    }
}

#[rustler::nif(schedule = "DirtyIo")]
fn deserialize<'a>(
    env: Env<'a>,
    handle: ResourceArc<XqliteConn>,
    db_name: TextArg,
    data: rustler::Binary<'a>,
    read_only: bool,
) -> Term<'a> {
    let result = connection::with_conn_mut(&handle, |conn| {
        crate::schema::require_db_name(conn, &db_name)?;
        if db_name.eq_ignore_ascii_case("temp") {
            return Err(XqliteError::InvalidDbName(db_name.to_string()));
        }
        let bytes = data.as_slice();
        judge_image(conn, bytes, read_only)?;
        judge_image_encoding(conn, &handle.busy_flags, &db_name, bytes)?;
        crate::progress_dispatch::require_idle(conn)?;
        conn.deserialize(db_name.as_str(), rollback_image(bytes)?, read_only)?;
        // SAFETY: with_conn_mut holds the Mutex, so `handle()` is the live `sqlite3*`.
        let swap_sql_length = |value| unsafe {
            ffi::sqlite3_limit(conn.handle(), ffi::SQLITE_LIMIT_SQL_LENGTH, value)
        };
        // RESET, whose own text the raised limit lets through, drops every cached schema, so the
        // next statement's read binds TEMP triggers to the loaded tables;
        // the authorizer re-install then expires every prepared statement.
        let reset = {
            let _caller_limit =
                DropGuard::new(swap_sql_length(std::os::raw::c_int::MAX), |limit| {
                    swap_sql_length(limit);
                });
            handle
                .busy_flags
                .own_read(|| conn.execute_batch("PRAGMA writable_schema = RESET"))
        };
        authorizer::sync(conn, &handle).and(reset.map_err(XqliteError::from))
    });
    singular_ok_or_error_tuple(env, result)
}

/// Rejects an image before it replaces anything: bytes without SQLite's
/// 16-byte header, the empty binary included, an image whose header and
/// schema SQLite cannot read on a scratch in-memory connection, and, for a
/// writable load, a write version (header byte 18) above 2, which SQLite opens
/// only read-only. Running out of memory in the scratch read says nothing
/// about the image and keeps its own error.
fn judge_image(conn: &Connection, bytes: &[u8], read_only: bool) -> Result<(), XqliteError> {
    if !bytes.starts_with(b"SQLite format 3\0") {
        return Err(XqliteError::InvalidImage {
            reason: atoms::not_a_database(),
            code: ffi::SQLITE_NOTADB,
        });
    }
    let mut scratch =
        connection::open_second_connection(conn, ":memory:", rusqlite::OpenFlags::default())?;
    crate::limits::set_opening(&scratch, Some(conn));
    scratch
        .deserialize("main", rollback_image(bytes)?, true)
        .and_then(|()| scratch.query_row("SELECT count(*) FROM sqlite_schema", [], |_| Ok(())))
        .map_err(|err| match err {
            rusqlite::Error::SqliteFailure(failure, _)
                if failure.code != ffi::ErrorCode::OutOfMemory =>
            {
                XqliteError::InvalidImage {
                    reason: match failure.code {
                        ffi::ErrorCode::DatabaseCorrupt => atoms::malformed(),
                        _ => atoms::not_a_database(),
                    },
                    code: failure.extended_code.get(),
                }
            }
            other => XqliteError::from(other),
        })?;
    match bytes.get(18) {
        Some(&version) if version > 2 && !read_only => Err(XqliteError::InvalidImage {
            reason: atoms::read_only_image(),
            code: ffi::SQLITE_READONLY,
        }),
        _ => Ok(()),
    }
}

/// Rejects an image whose text encoding, header bytes 56 to 59, is not the
/// connection's. SQLite checks an attached database against it, and a loaded
/// `main` resets it while the connection's other databases keep theirs, so
/// `main` takes only a UTF-8 image on a UTF-8 connection, the one pairing
/// that loads safely on every connection. A zero field, which SQLite leaves
/// unchecked, counts as the UTF-8 the scratch read checked the image in.
fn judge_image_encoding(
    conn: &Connection,
    flags: &busy_handler::BusySlotFlags,
    db_name: &str,
    bytes: &[u8],
) -> Result<(), XqliteError> {
    let field = bytes
        .get(56..60)
        .and_then(|field| field.try_into().ok())
        .map_or(0, u32::from_be_bytes);
    let image = match (field, field & 3) {
        (0, _) | (_, 1) => Some("UTF-8"),
        (_, 2) => Some("UTF-16le"),
        (_, 3) => Some("UTF-16be"),
        _ => None,
    };
    let connection: String =
        flags.own_read(|| conn.pragma_query_value(None, "encoding", |row| row.get(0)))?;
    let main = db_name.eq_ignore_ascii_case("main");
    match image == Some(connection.as_str()) && (!main || connection == "UTF-8") {
        true => Ok(()),
        false => Err(XqliteError::InvalidImage {
            reason: atoms::encoding_mismatch(),
            code: ffi::SQLITE_ERROR,
        }),
    }
}

/// The image as SQLite gets it: header bytes 18 and 19 set to 1 where they
/// read 2. A WAL database's image carries 2, which SQLite's memory storage
/// cannot open, and SQLite documents this change before a deserialize.
/// Its buffer is longer by the zeroed spare bytes SQLite's header advises, which
/// a malformed image can make SQLite read; they count in no size SQLite is told.
pub(crate) fn rollback_image(bytes: &[u8]) -> rusqlite::Result<OwnedData> {
    const SPARE_BYTES: usize = 20;
    let no_memory =
        || rusqlite::Error::SqliteFailure(ffi::Error::new(ffi::SQLITE_NOMEM), None);
    // SAFETY: the buffer is from `sqlite3_malloc64` and holds the image and the spare bytes.
    let mut image = unsafe {
        let buffer = ffi::sqlite3_malloc64((bytes.len() + SPARE_BYTES) as u64).cast::<u8>();
        let owned = NonNull::new(buffer).ok_or_else(no_memory)?;
        buffer.copy_from_nonoverlapping(bytes.as_ptr(), bytes.len());
        buffer.add(bytes.len()).write_bytes(0, SPARE_BYTES);
        OwnedData::from_raw_nonnull(owned, bytes.len())
    };
    for version in image.iter_mut().skip(18).take(2).filter(|v| **v == 2) {
        *version = 1;
    }
    Ok(image)
}

#[rustler::nif(schedule = "DirtyIo")]
fn enable_load_extension<'a>(
    env: Env<'a>,
    handle: ResourceArc<XqliteConn>,
    enabled: bool,
) -> Term<'a> {
    let result = connection::with_conn(&handle, |conn| {
        if enabled {
            // SAFETY: Caller has opted in to loading extensions. The risk of
            // arbitrary code execution is accepted by the user.
            unsafe { conn.load_extension_enable()? };
        } else {
            conn.load_extension_disable()?;
        }
        handle.extensions_enabled.store(enabled, Ordering::Release);
        Ok(())
    });
    singular_ok_or_error_tuple(env, result)
}

#[rustler::nif(schedule = "DirtyIo")]
fn load_extension<'a>(
    env: Env<'a>,
    handle: ResourceArc<XqliteConn>,
    path: TextArg,
    entry_point: MaybeTextArg,
) -> Term<'a> {
    let result = connection::with_conn(&handle, |conn| {
        if !handle.extensions_enabled.load(Ordering::Acquire) {
            return Err(XqliteError::ExtensionLoadingDisabled);
        }
        // SAFETY: Extension loading was explicitly enabled by the caller via
        // enable_load_extension. The path points to a user-provided shared
        // library — the user accepts the trust boundary.
        unsafe {
            conn.load_extension(path.as_str(), entry_point.as_deref())?;
        }
        Ok(())
    });
    singular_ok_or_error_tuple(env, result)
}

#[rustler::nif(schedule = "DirtyIo")]
fn backup<'a>(
    env: Env<'a>,
    handle: ResourceArc<XqliteConn>,
    db_name: TextArg,
    dest_path: TextArg,
) -> Term<'a> {
    let result = connection::with_conn(&handle, |conn| {
        crate::schema::require_db_name(conn, &db_name)?;
        let (flags, pages) = (&handle.busy_flags, crate::backup::ALL_PAGES);
        crate::backup::backup_to(conn, flags, &db_name, &dest_path, pages, &[], |_, _| ())
    });
    singular_ok_or_error_tuple(env, result)
}

#[rustler::nif(schedule = "DirtyIo")]
fn restore<'a>(
    env: Env<'a>,
    handle: ResourceArc<XqliteConn>,
    db_name: TextArg,
    src_path: TextArg,
) -> Term<'a> {
    let result = connection::with_conn_mut(&handle, |conn| {
        crate::schema::require_db_name(conn, &db_name)?;
        let flags = &handle.busy_flags;
        crate::backup::restore_from(conn, flags, &db_name, &src_path, handle.read_only)
    });
    singular_ok_or_error_tuple(env, result)
}

#[rustler::nif(schedule = "DirtyIo")]
fn backup_with_progress(
    handle: ResourceArc<XqliteConn>,
    db_name: TextArg,
    dest_path: TextArg,
    pid: rustler::types::LocalPid,
    pages_per_step: i32,
    cancel_tokens_term: Term<'_>,
    tag: Atom,
) -> Term<'_> {
    let env = cancel_tokens_term.get_env();
    let cancel_flags = match crate::cancel::decode_tokens(cancel_tokens_term) {
        Ok(flags) => flags,
        Err(e) => return (error(), e).encode(env),
    };

    // A non-positive step count is out of the documented `pos_integer()`
    // contract: `sqlite3_backup_step(0)` copies nothing yet reports "more", so
    // the loop would spin forever — pinning the connection Mutex and flooding
    // `pid` with progress messages.
    if pages_per_step < 1 {
        return (
            atoms::error(),
            (atoms::invalid_pages_per_step(), pages_per_step),
        )
            .encode(env);
    }

    let subscriber = HookSubscriber { pid, tag };
    let result = connection::with_conn(&handle, |conn| {
        crate::schema::require_db_name(conn, &db_name)?;
        let send = |counts, status| {
            // SAFETY: a NULL caller_env inside this DirtyIo NIF, the case "Sending from a
            // callback" in hook_util's module doc covers; all data is copied into msg_env.
            unsafe { send_backup_progress(&subscriber, &db_name, counts, status) }
        };
        crate::backup::backup_to(
            conn,
            &handle.busy_flags,
            &db_name,
            &dest_path,
            pages_per_step,
            &cancel_flags,
            send,
        )
    });
    singular_ok_or_error_tuple(env, result)
}

/// `counts` are the last copied step's `(remaining, total)`, `None` before a
/// step has copied pages, when SQLite has no counts yet; `nil` goes out then.
///
/// # Safety
///
/// Sends with a NULL `caller_env`, which `hook_util`'s module doc covers.
unsafe fn send_backup_progress(
    subscriber: &HookSubscriber,
    db_name: &str,
    counts: Option<(std::ffi::c_int, std::ffi::c_int)>,
    status: Atom,
) {
    use crate::hook_util::{make_binary, send_hook_message};
    use rustler::{sys::enif_make_int64, types::atom::nil};

    let (remaining, total) = counts.unzip();
    // SAFETY: All enif_* calls operate on a freshly allocated msg_env.
    unsafe {
        send_hook_message(subscriber, atoms::xqlite_backup_progress(), |msg_env| {
            let count = |value: Option<std::ffi::c_int>| match value {
                Some(value) => enif_make_int64(msg_env, i64::from(value)),
                None => nil().as_c_arg(),
            };
            [
                (atoms::db_name(), make_binary(msg_env, db_name.as_bytes())),
                (atoms::remaining(), count(remaining)),
                (atoms::total(), count(total)),
                (atoms::status(), status.as_c_arg()),
            ]
        });
    }
}

/// Encodes a query result with an additional `changes` key.
#[inline]
fn encode_query_result_with_changes<'a>(
    env: Env<'a>,
    qr: &XqliteQueryResult<'a>,
    changes: u64,
) -> Term<'a> {
    let result: Result<Term, String> = Ok(map_new(env))
        .and_then(|map| {
            map.map_put(atoms::columns(), &qr.columns)
                .map_err(|_| "Failed to insert :columns key".to_string())
        })
        .and_then(|map| {
            map.map_put(atoms::rows(), &qr.rows)
                .map_err(|_| "Failed to insert :rows key".to_string())
        })
        .and_then(|map| {
            map.map_put(atoms::num_rows(), qr.num_rows)
                .map_err(|_| "Failed to insert :num_rows key".to_string())
        })
        .and_then(|map| {
            map.map_put(atoms::changes(), changes)
                .map_err(|_| "Failed to insert :changes key".to_string())
        });

    match result {
        Ok(map) => (ok(), map).encode(env),
        Err(context) => {
            let err = XqliteError::InternalEncodingError { context };
            (error(), err).encode(env)
        }
    }
}

#[rustler::nif(schedule = "DirtyIo")]
fn session_new<'a>(env: Env<'a>, handle: ResourceArc<XqliteConn>) -> Term<'a> {
    let result = connection::with_conn(&handle, |conn| {
        let s = rusqlite::session::Session::new(conn)?;
        // SAFETY: We erase the connection lifetime. This is safe because
        // conn_resource_arc (stored in XqliteSession) prevents the connection
        // from being dropped while the session exists.
        let static_session: rusqlite::session::Session<'static> =
            unsafe { std::mem::transmute(s) };
        Ok(ResourceArc::new(XqliteSession {
            session: std::sync::Mutex::new(Some(static_session)),
            conn_resource_arc: handle.clone(),
        }))
    });
    match result {
        Ok(resource) => (ok(), resource).encode(env),
        Err(err) => (error(), err).encode(env),
    }
}

#[rustler::nif(schedule = "DirtyIo")]
fn session_attach<'a>(
    env: Env<'a>,
    session_handle: ResourceArc<XqliteSession>,
    table: NameOrAll,
) -> Term<'a> {
    let result = session::with_session(&session_handle, |s| {
        match table.as_deref() {
            Some(name) => s.attach(Some(name))?,
            None => s.attach(None::<&str>)?,
        }
        Ok(())
    });
    singular_ok_or_error_tuple(env, result)
}

#[rustler::nif(schedule = "DirtyIo")]
fn session_changeset<'a>(
    env: Env<'a>,
    session_handle: ResourceArc<XqliteSession>,
) -> Term<'a> {
    let result = session::with_session(&session_handle, |s| {
        let mut output = Vec::new();
        s.changeset_strm(&mut output)?;
        session::to_owned_binary(&output, "changeset")
    });
    match result {
        Ok(binary) => (ok(), binary.release(env)).encode(env),
        Err(err) => (error(), err).encode(env),
    }
}

#[rustler::nif(schedule = "DirtyIo")]
fn session_patchset<'a>(env: Env<'a>, session_handle: ResourceArc<XqliteSession>) -> Term<'a> {
    let result = session::with_session(&session_handle, |s| {
        let mut output = Vec::new();
        s.patchset_strm(&mut output)?;
        session::to_owned_binary(&output, "patchset")
    });
    match result {
        Ok(binary) => (ok(), binary.release(env)).encode(env),
        Err(err) => (error(), err).encode(env),
    }
}

#[rustler::nif(schedule = "DirtyIo")]
fn session_is_empty(session_handle: ResourceArc<XqliteSession>) -> Result<bool, XqliteError> {
    session::with_session(&session_handle, |s| Ok(s.is_empty()))
}

#[rustler::nif(schedule = "DirtyIo")]
fn session_delete<'a>(env: Env<'a>, session_handle: ResourceArc<XqliteSession>) -> Term<'a> {
    singular_ok_or_error_tuple(env, session::close(&session_handle))
}

#[rustler::nif(schedule = "DirtyIo")]
fn changeset_apply<'a>(
    env: Env<'a>,
    handle: ResourceArc<XqliteConn>,
    changeset_binary: rustler::Binary<'a>,
    conflict_strategy: rustler::Atom,
) -> Term<'a> {
    let strategy = if conflict_strategy == atoms::omit() {
        ConflictAction::SQLITE_CHANGESET_OMIT
    } else if conflict_strategy == atoms::replace() {
        ConflictAction::SQLITE_CHANGESET_REPLACE
    } else if conflict_strategy == atoms::abort() {
        ConflictAction::SQLITE_CHANGESET_ABORT
    } else {
        return (
            atoms::error(),
            (atoms::invalid_conflict_strategy(), conflict_strategy),
        )
            .encode(env);
    };

    let result = connection::with_conn(&handle, |conn| {
        session::apply_changeset(conn, changeset_binary.as_slice(), strategy)
    });
    singular_ok_or_error_tuple(env, result)
}

#[rustler::nif(schedule = "DirtyIo")]
fn changeset_invert<'a>(env: Env<'a>, changeset_binary: rustler::Binary<'a>) -> Term<'a> {
    let result = (|| -> Result<rustler::OwnedBinary, XqliteError> {
        let bytes = changeset_binary.as_slice();
        let mut input = Cursor::new(bytes);
        let mut output = Vec::new();
        rusqlite::session::invert_strm(&mut input, &mut output)?;
        session::to_owned_binary(&output, "inverted changeset")
    })();
    match result {
        Ok(binary) => (ok(), binary.release(env)).encode(env),
        Err(err) => (error(), err).encode(env),
    }
}

#[rustler::nif(schedule = "DirtyIo")]
fn changeset_concat<'a>(
    env: Env<'a>,
    a_binary: rustler::Binary<'a>,
    b_binary: rustler::Binary<'a>,
) -> Term<'a> {
    let result = (|| -> Result<rustler::OwnedBinary, XqliteError> {
        let mut input_a = Cursor::new(a_binary.as_slice());
        let mut input_b = Cursor::new(b_binary.as_slice());
        let mut output = Vec::new();
        rusqlite::session::concat_strm(&mut input_a, &mut input_b, &mut output)?;
        session::to_owned_binary(&output, "concatenated changeset")
    })();
    match result {
        Ok(binary) => (ok(), binary.release(env)).encode(env),
        Err(err) => (error(), err).encode(env),
    }
}

#[rustler::nif(schedule = "DirtyIo")]
fn blob_open<'a>(
    env: Env<'a>,
    handle: ResourceArc<XqliteConn>,
    db_name: TextArg,
    table: TextArg,
    column: TextArg,
    row_id: i64,
    read_only: bool,
) -> Term<'a> {
    match blob::open(&handle, &db_name, &table, &column, row_id, read_only) {
        Ok(resource) => (ok(), resource).encode(env),
        Err(err) => (error(), err).encode(env),
    }
}

#[rustler::nif(schedule = "DirtyIo")]
fn blob_read<'a>(
    env: Env<'a>,
    blob_handle: ResourceArc<XqliteBlob>,
    offset: usize,
    length: usize,
) -> Term<'a> {
    match blob::read(&blob_handle, offset, length) {
        Ok(binary) => (ok(), binary.release(env)).encode(env),
        Err(err) => (error(), err).encode(env),
    }
}

#[rustler::nif(schedule = "DirtyIo")]
fn blob_write<'a>(
    env: Env<'a>,
    blob_handle: ResourceArc<XqliteBlob>,
    offset: usize,
    data: rustler::Binary<'a>,
) -> Term<'a> {
    singular_ok_or_error_tuple(env, blob::write(&blob_handle, offset, data.as_slice()))
}

#[rustler::nif(schedule = "DirtyIo")]
fn blob_size(blob_handle: ResourceArc<XqliteBlob>) -> Result<usize, XqliteError> {
    blob::size(&blob_handle)
}

#[rustler::nif(schedule = "DirtyIo")]
fn blob_reopen<'a>(
    env: Env<'a>,
    blob_handle: ResourceArc<XqliteBlob>,
    row_id: i64,
) -> Term<'a> {
    singular_ok_or_error_tuple(env, blob::reopen(&blob_handle, row_id))
}

#[rustler::nif(schedule = "DirtyIo")]
fn blob_close<'a>(env: Env<'a>, blob_handle: ResourceArc<XqliteBlob>) -> Term<'a> {
    singular_ok_or_error_tuple(env, blob::close(&blob_handle))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_loaded_image_has_twenty_zeroed_bytes_behind_it() {
        let mut source = Connection::open_in_memory().expect("an open connection");
        source.execute_batch("CREATE TABLE t (a)").expect("a table");
        let bytes = source.serialize("main").expect("an image").to_vec();

        for read_only in [true, false] {
            let mut conn = Connection::open_in_memory().expect("an open connection");
            // SAFETY: the buffer is checked for NULL, filled to its size and freed once, so
            // that the load's own allocation most likely starts from bytes that are not zero.
            unsafe {
                let dirty = ffi::sqlite3_malloc64(bytes.len() as u64 + 20);
                assert!(!dirty.is_null());
                dirty.write_bytes(0xAA, bytes.len() + 20);
                ffi::sqlite3_free(dirty);
            }
            let image = rollback_image(&bytes).expect("a buffer");
            conn.deserialize("main", image, read_only)
                .expect("a loaded image");

            let mut told = 0;
            // SAFETY: NOCOPY answers the buffer SQLite keeps while `conn` is open, and the
            // bytes behind the image are read only once `sqlite3_msize` counts them in.
            let spare = unsafe {
                let flags = ffi::SQLITE_SERIALIZE_NOCOPY;
                let held =
                    ffi::sqlite3_serialize(conn.handle(), c"main".as_ptr(), &mut told, flags);
                assert!(ffi::sqlite3_msize(held.cast()) >= bytes.len() as u64 + 20);
                std::slice::from_raw_parts(held.add(bytes.len()), 20)
            };
            assert_eq!(told, bytes.len() as i64);
            assert_eq!(spare, [0; 20]);
        }
    }
}
