//! Multi-subscriber dispatch for SQLite's commit hook.
//!
//! One raw C callback, registered at open, that only watches: it answers 0
//! (never vetoes). Multi-subscriber composition for a policy callback
//! has no clean rule (see `project_busy_handler_observer_split`); for
//! commit, observation is the only sensible semantics.

use crate::error::XqliteError;
use crate::hook_util::{self, HookList};
use rusqlite::{Connection, ffi};
use rustler::sys::enif_make_tuple_from_array;
use rustler::types::LocalPid;
use std::os::raw::{c_int, c_void};

#[derive(Clone)]
pub(crate) struct CommitSubscriber {
    pub(crate) pid: LocalPid,
}

impl std::fmt::Debug for CommitSubscriber {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("CommitSubscriber").finish()
    }
}

impl CommitSubscriber {
    pub(crate) fn new(pid: LocalPid) -> Self {
        Self { pid }
    }
}

/// # Safety
/// As `update_hook::update_callback`, over the commit `HookList`.
unsafe extern "C" fn commit_callback(user_data: *mut c_void) -> c_int {
    hook_util::guard_ffi_callback("commit_callback", 0, move || {
        // SAFETY: see the doc comment above.
        unsafe {
            let list = &*(user_data as *const HookList<CommitSubscriber>);
            list.for_each_snapshot(|entry| {
                send_commit_to_pid(&entry.state.pid);
            });
        }
        0
    })
}

/// # Safety
/// As `update_hook::install_callback`.
pub(crate) unsafe fn install_callback(conn: &Connection, list: &HookList<CommitSubscriber>) {
    let user_data = list as *const HookList<CommitSubscriber> as *mut c_void;
    // SAFETY: see the doc comment.
    unsafe {
        ffi::sqlite3_commit_hook(conn.handle(), Some(commit_callback), user_data);
    }
}

/// # Safety
///
/// Sends with a NULL `caller_env`, which `hook_util`'s module doc covers.
unsafe fn send_commit_to_pid(pid: &LocalPid) {
    // SAFETY: every enif_* call operates on a freshly allocated msg_env and no
    // references are retained across the send.
    unsafe {
        hook_util::send_message_to_pid(pid, |msg_env| {
            let tag = hook_util::make_atom(msg_env, b"xqlite_commit");
            let elements = [tag];
            Some(enif_make_tuple_from_array(msg_env, elements.as_ptr(), 1))
        });
    }
}

pub(crate) fn register(
    list: &HookList<CommitSubscriber>,
    pid: LocalPid,
) -> Result<u64, XqliteError> {
    Ok(list.register(CommitSubscriber::new(pid)))
}

pub(crate) fn unregister(list: &HookList<CommitSubscriber>, id: u64) {
    let _ = list.unregister(id);
}
