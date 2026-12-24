//! Multi-subscriber dispatch for SQLite's rollback hook.

use crate::error::XqliteError;
use crate::hook_util::{self, HookList};
use rusqlite::{Connection, ffi};
use rustler::sys::enif_make_tuple_from_array;
use rustler::types::LocalPid;
use std::os::raw::c_void;

#[derive(Clone)]
pub(crate) struct RollbackSubscriber {
    pub(crate) pid: LocalPid,
}

impl std::fmt::Debug for RollbackSubscriber {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("RollbackSubscriber").finish()
    }
}

impl RollbackSubscriber {
    pub(crate) fn new(pid: LocalPid) -> Self {
        Self { pid }
    }
}

/// # Safety
/// `user_data` is the list `install_callback` was given, alive while the hook is on.
unsafe extern "C" fn rollback_callback(user_data: *mut c_void) {
    hook_util::guard_ffi_callback("rollback_callback", 0, move || {
        // SAFETY: see the doc comment above.
        unsafe {
            let list = &*(user_data as *const HookList<RollbackSubscriber>);
            list.for_each_snapshot(|entry| {
                send_rollback_to_pid(&entry.state.pid);
            });
        }
        0
    });
}

/// # Safety
/// The caller holds the connection Mutex, and `list` is the `Arc` of the `XqliteConn`:
/// a dropped one's close job shares it until the close has ended or the hook is off.
pub(crate) unsafe fn install_callback(conn: &Connection, list: &HookList<RollbackSubscriber>) {
    let user_data = list as *const HookList<RollbackSubscriber> as *mut c_void;
    // SAFETY: see the doc comment.
    unsafe {
        ffi::sqlite3_rollback_hook(conn.handle(), Some(rollback_callback), user_data);
    }
}

pub(crate) fn remove_callback(conn: &Connection) {
    // SAFETY: only clears the callback slot of a connection no other thread is in.
    unsafe { ffi::sqlite3_rollback_hook(conn.handle(), None, std::ptr::null_mut()) };
}

/// # Safety
///
/// Sends with a NULL `caller_env`, which `hook_util`'s module doc covers.
unsafe fn send_rollback_to_pid(pid: &LocalPid) {
    // SAFETY: every enif_* call operates on a freshly allocated msg_env and no
    // references are retained across the send.
    unsafe {
        hook_util::send_message_to_pid(pid, |msg_env| {
            let tag = hook_util::make_atom(msg_env, b"xqlite_rollback");
            let elements = [tag];
            Some(enif_make_tuple_from_array(msg_env, elements.as_ptr(), 1))
        });
    }
}

pub(crate) fn register(
    list: &HookList<RollbackSubscriber>,
    pid: LocalPid,
) -> Result<u64, XqliteError> {
    Ok(list.register(RollbackSubscriber::new(pid)))
}

pub(crate) fn unregister(list: &HookList<RollbackSubscriber>, id: u64) {
    let _ = list.unregister(id);
}
