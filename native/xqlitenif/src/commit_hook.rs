//! Multi-subscriber dispatch for SQLite's commit hook.
//!
//! One raw C callback, registered at open, that only watches: it answers 0
//! (never vetoes). Multi-subscriber composition for a policy callback
//! has no clean rule; for
//! commit, observation is the only sensible semantics.

use crate::atoms;
use crate::hook_util::{self, HookList, HookSubscriber};
use rusqlite::{Connection, ffi};
use std::os::raw::{c_int, c_void};

/// # Safety
/// As `update_hook::update_callback`, over the commit `HookList`.
unsafe extern "C" fn commit_callback(user_data: *mut c_void) -> c_int {
    hook_util::guard_ffi_callback("commit_callback", 0, move || {
        // SAFETY: see the doc comment above.
        unsafe {
            let list = &*(user_data as *const HookList<HookSubscriber>);
            list.for_each_snapshot(|entry| {
                hook_util::send_hook_message(&entry.state, atoms::xqlite_commit(), |_env| []);
            });
        }
        0
    })
}

/// # Safety
/// As `update_hook::install_callback`.
pub(crate) unsafe fn install_callback(conn: &Connection, list: &HookList<HookSubscriber>) {
    let user_data = list as *const HookList<HookSubscriber> as *mut c_void;
    // SAFETY: see the doc comment.
    unsafe {
        ffi::sqlite3_commit_hook(conn.handle(), Some(commit_callback), user_data);
    }
}
