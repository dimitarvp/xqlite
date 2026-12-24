//! Multi-subscriber dispatch for SQLite's rollback hook.

use crate::atoms;
use crate::hook_util::{self, HookList, HookSubscriber};
use rusqlite::{Connection, ffi};
use std::os::raw::c_void;

/// # Safety
/// `user_data` is the list `install_callback` was given, alive while the hook is on.
unsafe extern "C" fn rollback_callback(user_data: *mut c_void) {
    hook_util::guard_ffi_callback("rollback_callback", 0, move || {
        // SAFETY: see the doc comment above.
        unsafe {
            let list = &*(user_data as *const HookList<HookSubscriber>);
            list.for_each_snapshot(|entry| {
                hook_util::send_hook_message(&entry.state, atoms::xqlite_rollback(), |_env| {
                    []
                });
            });
        }
        0
    });
}

/// # Safety
/// The caller holds the connection Mutex, and `list` is the `Arc` of the `XqliteConn`:
/// a dropped one's close job shares it until the close has ended or the hook is off.
pub(crate) unsafe fn install_callback(conn: &Connection, list: &HookList<HookSubscriber>) {
    let user_data = list as *const HookList<HookSubscriber> as *mut c_void;
    // SAFETY: see the doc comment.
    unsafe {
        ffi::sqlite3_rollback_hook(conn.handle(), Some(rollback_callback), user_data);
    }
}

pub(crate) fn remove_callback(conn: &Connection) {
    // SAFETY: only clears the callback slot of a connection no other thread is in.
    unsafe { ffi::sqlite3_rollback_hook(conn.handle(), None, std::ptr::null_mut()) };
}
