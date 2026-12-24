//! Multi-subscriber dispatch for SQLite's update hook.
//!
//! One raw C callback, registered with `sqlite3_update_hook` at open, fans
//! each write out to a `HookList<HookSubscriber>` and reads the database
//! and table names as bytes. rusqlite's wrapper is not used: it panics on a
//! name that is not UTF-8 and drops the event. Register / unregister NIFs
//! only modify the HookList; they never touch SQLite.

use crate::atoms;
use crate::hook_util::{self, HookList, HookSubscriber};
use rusqlite::{Connection, ffi};
use rustler::sys::enif_make_int64;
use std::os::raw::{c_char, c_int, c_void};

/// The update hook SQLite calls for each row a statement writes.
///
/// # Safety
///
/// `user_data` is the update `HookList` inside the connection's resource,
/// registered once at open. Its destructor removes the hook before the
/// `Connection` leaves it, a poisoned slot's `conn` field drops first, and
/// `close/1` closes the connection inside the live resource, so the
/// list outlives every call. The two names are NUL-terminated strings
/// SQLite keeps valid for the call; `make_binary` copies them into the
/// message environment before the send.
unsafe extern "C" fn update_callback(
    user_data: *mut c_void,
    code: c_int,
    db_name: *const c_char,
    table_name: *const c_char,
    rowid: ffi::sqlite3_int64,
) {
    hook_util::guard_ffi_callback("update_callback", 0, move || {
        let action = match code {
            ffi::SQLITE_INSERT => atoms::insert(),
            ffi::SQLITE_UPDATE => atoms::update(),
            ffi::SQLITE_DELETE => atoms::delete(),
            _ => atoms::unknown(),
        };

        // SAFETY: see the doc comment above.
        unsafe {
            let list = &*(user_data as *const HookList<HookSubscriber>);
            let db = hook_util::c_bytes(db_name).unwrap_or_default();
            let table = hook_util::c_bytes(table_name).unwrap_or_default();
            list.for_each_snapshot(|entry| {
                hook_util::send_hook_message(&entry.state, atoms::xqlite_update(), |env| {
                    [
                        (atoms::action(), action.as_c_arg()),
                        (atoms::db_name(), hook_util::make_binary(env, db)),
                        (atoms::table(), hook_util::make_binary(env, table)),
                        (atoms::rowid(), enif_make_int64(env, rowid)),
                    ]
                });
            });
        }
        0
    });
}

/// Register the update callback on a freshly opened connection, once;
/// subscriber register / unregister never touches SQLite.
///
/// # Safety
///
/// `list` lives in the same `XqliteConn` as the Connection, whose destructor
/// removes the hook before the Connection leaves it (a poisoned slot's
/// Connection drops first by declaration order). Caller holds the connection
/// Mutex.
pub(crate) unsafe fn install_callback(conn: &Connection, list: &HookList<HookSubscriber>) {
    let user_data = list as *const HookList<HookSubscriber> as *mut c_void;
    // SAFETY: see the doc comment.
    unsafe {
        ffi::sqlite3_update_hook(conn.handle(), Some(update_callback), user_data);
    }
}
