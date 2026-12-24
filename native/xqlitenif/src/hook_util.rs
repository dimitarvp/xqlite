//! Shared helpers for SQLite hook modules.
//!
//! Four orthogonal concerns live here:
//!
//! * Term construction for messages sent back to Elixir (`make_atom`,
//!   `make_binary`) and the one function that sends them
//!   (`send_message_to_pid`) — used by every hook that forwards events as
//!   `{:xqlite_*, %{...}}` tuples (`send_hook_message`).
//! * Single-subscriber atomic-slot lifecycle (`install_hook`,
//!   `drop_hook`) — used by `busy_handler` and
//!   `authorizer`, where the callback returns a decision and
//!   multi-subscriber composition is ill-defined.
//! * Multi-subscriber lists (`HookList<T>`) — used by every fan-out
//!   hook (`update`, `wal`, `commit`, `rollback`, `log`, `progress`,
//!   plus the cancel sub-list inside `progress_dispatch`). N
//!   subscribers can register independently; each gets a unique
//!   handle for unregistration; the C callback walks a snapshot
//!   without locks.
//! * Raw-FFI callback unwind guard (`guard_ffi_callback`) — wraps the
//!   body of the eight callbacks we register directly through `ffi::sqlite3_*`
//!   (progress / wal / busy / update / commit / rollback / authorizer / log) in
//!   `catch_unwind`, so a panic can never unwind across `extern "C"`
//!   into SQLite's C stack and crash the BEAM. Those that receive text
//!   read it as bytes (`c_bytes`) and never decode it as UTF-8.
//!
//! Both slot styles share the same release-acquire ordering and the
//! same "caller holds connection Mutex during writes" invariant. The
//! connection Mutex serialises *registration*; the AtomicPtr swap
//! gives the C callback a wait-free read path with no torn views of
//! the underlying state.
//!
//! Sending from a callback: erl_nif documents a NULL `caller_env` for
//! a thread ERTS did not spawn. Every `enif_send(NULL, …)` in this
//! crate runs inside a NIF scheduled `DirtyIo` or on the release thread
//! (`release.rs`), never on a normal scheduler — that is the case to keep
//! avoiding. The six NIFs without that schedule (`create_cancel_token`,
//! `cancel_operation`, `is_cancel_token`, `sqlite_version`,
//! `register_log_hook`, `unregister_log_hook`) drive no SQLite callback,
//! and no resource destructor makes a SQLite call that can send, except a
//! dropped connection's close in its own destructor: when its lock is
//! poisoned, or when no release thread takes the close job.

use crate::atoms;
use crate::error::XqliteError;
use rustler::sys::{
    ErlNifEnv, ErlNifTerm, enif_alloc_env, enif_free_env, enif_make_atom_len,
    enif_make_map_from_arrays, enif_make_new_binary, enif_make_tuple_from_array, enif_send,
};
use rustler::types::{Atom, LocalPid};
use std::ffi::CStr;
use std::io::Write;
use std::mem::DropGuard;
use std::os::raw::{c_char, c_int};
use std::sync::atomic::{AtomicPtr, AtomicU64, Ordering};

/// # Safety
///
/// `env` must be a live environment (a message env the caller owns for the
/// duration of the call); the returned term belongs to it.
#[inline]
pub(crate) unsafe fn make_atom(env: *mut ErlNifEnv, name: &[u8]) -> ErlNifTerm {
    // SAFETY: env is a valid msg_env; name is a valid byte slice.
    unsafe { enif_make_atom_len(env, name.as_ptr().cast(), name.len()) }
}

/// # Safety
///
/// `env` must be a live environment (a message env the caller owns for the
/// duration of the call); the returned term and its buffer belong to it.
#[inline]
pub(crate) unsafe fn make_binary(env: *mut ErlNifEnv, data: &[u8]) -> ErlNifTerm {
    // SAFETY: env is valid; enif_make_new_binary returns a buffer of
    // exactly data.len() bytes owned by msg_env.
    unsafe {
        let mut term = ErlNifTerm::default();
        let buf = enif_make_new_binary(env, data.len(), &mut term);
        std::ptr::copy_nonoverlapping(data.as_ptr(), buf, data.len());
        term
    }
}

/// Sends `pid` the term `build` makes, nothing on `None`.
///
/// # Safety
///
/// `build` answers a term of the environment it is handed, and the caller runs
/// where a NULL `caller_env` is allowed ("Sending from a callback" above).
pub(crate) unsafe fn send_message_to_pid<F>(pid: &LocalPid, build: F)
where
    F: FnOnce(*mut ErlNifEnv) -> Option<ErlNifTerm>,
{
    // SAFETY: enif_send never takes ownership of the environment, so only the guard frees it.
    let msg_env = DropGuard::new(unsafe { enif_alloc_env() }, |env| unsafe {
        enif_free_env(env)
    });
    if let Some(msg) = build(*msg_env) {
        // SAFETY: forwarded from this function's own contract.
        unsafe { enif_send(std::ptr::null_mut(), pid.as_c_arg(), *msg_env, msg) };
    }
}

/// `tag` is the atom the registration gave, `nil` for none. An atom term holds
/// in every environment; made again from its bytes it would be read as Latin-1.
#[derive(Clone)]
pub(crate) struct HookSubscriber {
    pub(crate) pid: LocalPid,
    pub(crate) tag: Atom,
}

impl std::fmt::Debug for HookSubscriber {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("HookSubscriber").finish()
    }
}

/// Sends the subscriber `{kind, map}`: the `facts` and its own `:tag`.
///
/// # Safety
/// As `send_message_to_pid`, with `facts` in the place of `build`.
pub(crate) unsafe fn send_hook_message<const N: usize>(
    subscriber: &HookSubscriber,
    kind: Atom,
    facts: impl FnOnce(*mut ErlNifEnv) -> [(Atom, ErlNifTerm); N],
) {
    // SAFETY: forwarded from this function's own contract.
    unsafe {
        send_message_to_pid(&subscriber.pid, |msg_env| {
            let (keys, values): (Vec<_>, Vec<_>) = facts(msg_env)
                .into_iter()
                .chain([(atoms::tag(), subscriber.tag.as_c_arg())])
                .map(|(key, value)| (key.as_c_arg(), value))
                .unzip();
            let mut map = ErlNifTerm::default();
            // Only duplicate keys make the map fail.
            let made = enif_make_map_from_arrays(
                msg_env,
                keys.as_ptr(),
                values.as_ptr(),
                keys.len(),
                &mut map,
            );

            (made != 0).then(|| {
                let elements = [kind.as_c_arg(), map];
                enif_make_tuple_from_array(msg_env, elements.as_ptr(), 2)
            })
        });
    }
}

/// The bytes of a C string SQLite hands a callback, `None` for NULL. Nothing
/// is decoded: a name SQLite stores need not be UTF-8.
///
/// # Safety
///
/// `ptr` is NULL or a NUL-terminated string that stays valid and unchanged as
/// long as the slice lives, which the caller keeps inside the callback.
#[inline]
pub(crate) unsafe fn c_bytes<'a>(ptr: *const c_char) -> Option<&'a [u8]> {
    if ptr.is_null() {
        None
    } else {
        // SAFETY: not NULL, so a NUL-terminated string valid for `'a` (fn contract).
        Some(unsafe { CStr::from_ptr(ptr) }.to_bytes())
    }
}

/// Run the body of a raw-FFI-registered SQLite C callback under
/// `catch_unwind`, returning `fallback` if it panics.
///
/// xqlite registers these callbacks through `ffi::sqlite3_*`, not rusqlite's safe
/// wrappers. rusqlite guards its OWN
/// callbacks with `catch_unwind` trampolines; a raw registration has no
/// such guard, so a panic escaping the body would unwind across the
/// `extern "C"` boundary into SQLite's C stack — undefined behavior that
/// crashes the BEAM. These callbacks are panic-free by construction
/// today; this guard is future-proofing so a later edit that introduces
/// a panic degrades to a defined return value instead of tearing down
/// the VM.
///
/// `fallback` must be the callback's safe-on-panic return: a value that
/// neither changes normal behavior nor corrupts SQLite state (0 for the
/// hooks and handlers, never read where one returns nothing). The authorizer's is
/// `SQLITE_DENY`: a panic stops the statement rather than let through an
/// action nothing judged.
#[inline]
pub(crate) fn guard_ffi_callback<F>(what: &str, fallback: c_int, body: F) -> c_int
where
    F: FnOnce() -> c_int,
{
    // AssertUnwindSafe is sound here: on a caught panic we never observe
    // the captured state again — we log and hand `fallback` straight back
    // to SQLite, so no possibly-broken invariant is ever witnessed.
    match std::panic::catch_unwind(std::panic::AssertUnwindSafe(body)) {
        Ok(rc) => rc,
        Err(payload) => {
            // writeln!, never eprintln!: eprintln! panics on a broken
            // stderr (EPIPE), and panicking again while already handling a
            // panic at the C boundary is exactly what must not happen.
            let _ = writeln!(
                std::io::stderr(),
                "[xqlite] panic caught in {what} at the SQLite FFI boundary ({}); returning {fallback}",
                panic_message(&*payload)
            );
            fallback
        }
    }
}

/// Best-effort extraction of a panic payload's message, for logging only.
fn panic_message(payload: &(dyn std::any::Any + Send)) -> &str {
    payload
        .downcast_ref::<&'static str>()
        .copied()
        .or_else(|| payload.downcast_ref::<String>().map(String::as_str))
        .unwrap_or("non-string panic payload")
}

/// Install a hook whose state lives in a `Box<T>` tracked by an
/// `AtomicPtr<T>` slot on `XqliteConn`.
///
/// Callers must hold the connection `Mutex` — `register_fn` performs
/// the SQLite FFI registration that mutates connection state.
///
/// Lifecycle: box the new state, run the FFI registration with the raw
/// pointer, on success swap it into the slot and reclaim any
/// predecessor. On failure, reclaim the new box (so there's no leak)
/// and leave the slot alone, as on a panic: in neither case may SQLite hold the pointer.
pub(crate) fn install_hook<T, F>(
    slot: &AtomicPtr<T>,
    state: T,
    register_fn: F,
) -> Result<(), XqliteError>
where
    F: FnOnce(*mut T) -> Result<(), XqliteError>,
{
    let new = DropGuard::new(Box::into_raw(Box::new(state)), |ptr| {
        // SAFETY: `register_fn` has not succeeded, so SQLite holds no copy of `ptr`.
        drop(unsafe { Box::from_raw(ptr) });
    });
    register_fn(*new)?;

    let old_ptr = slot.swap(DropGuard::dismiss(new), Ordering::AcqRel);
    if !old_ptr.is_null() {
        // SAFETY: `register_fn` replaced this pointer in SQLite, so no callback reaches it.
        drop(unsafe { Box::from_raw(old_ptr) });
    }
    Ok(())
}

/// Reclaim any box still held by the slot — used by `CallbackBoxes`'s `Drop`.
///
/// That runs only once the connection has closed (see `CallbackBoxes`), so
/// there's no active FFI side to tear down.
pub(crate) fn drop_hook<T>(slot: &AtomicPtr<T>) {
    let ptr = slot.swap(std::ptr::null_mut(), Ordering::AcqRel);
    if !ptr.is_null() {
        // SAFETY: the Connection has already been dropped, so no
        // SQLite callback can fire. We own the allocation.
        unsafe {
            drop(Box::from_raw(ptr));
        }
    }
}

/// One subscriber inside a `HookList<T>`. The `id` is the opaque handle
/// returned to Elixir on register and accepted on unregister.
#[derive(Debug)]
pub(crate) struct HookEntry<T> {
    pub(crate) id: u64,
    pub(crate) state: T,
}

/// Lock-free copy-on-write list of subscribers.
///
/// Reads (in C callbacks) are wait-free atomic loads of a `Box<Vec<…>>`
/// pointer; iteration walks a stable snapshot. Writes (register /
/// unregister, called under the connection Mutex) clone the current
/// Vec, mutate the clone, and atomic-swap the pointer; the previous
/// Vec is reclaimed.
///
/// Two subscriber sets do not get this treatment. The log hook is
/// process-global (`sqlite3_config`) and fires with no connection Mutex
/// held, so `log_hook.rs` takes `MASTER_LOCK` around every snapshot
/// read. Busy observers are a plain Vec built and swapped under the
/// connection Mutex (`busy_handler.rs`), not a HookList at all.
///
/// Vec is a deliberate proof-of-concept choice. If hook firings show
/// up as a hot-path bottleneck in benchmarks, candidates to evaluate
/// are intrusive linked lists (no per-fire snapshot allocation),
/// `arc-swap` for cleaner semantics, or bounded SPSC ring buffers.
#[derive(Debug)]
pub(crate) struct HookList<T> {
    head: AtomicPtr<Vec<HookEntry<T>>>,
    next_id: AtomicU64,
}

impl<T> HookList<T> {
    pub(crate) const fn new() -> Self {
        Self {
            head: AtomicPtr::new(std::ptr::null_mut()),
            next_id: AtomicU64::new(1),
        }
    }

    /// Register a subscriber. Returns the handle the caller passes to
    /// `unregister` to remove this entry.
    ///
    /// Caller must hold the connection Mutex (writes are serialised).
    pub(crate) fn register(&self, state: T) -> u64
    where
        T: Clone,
    {
        let id = self.next_id.fetch_add(1, Ordering::Relaxed);
        let entry = HookEntry { id, state };

        let old_ptr = self.head.load(Ordering::Acquire);
        let new_vec: Vec<HookEntry<T>> = if old_ptr.is_null() {
            vec![entry]
        } else {
            // SAFETY: caller holds the conn Mutex, so no other writer
            // is mutating the slot. The C callback only reads via
            // atomic load on its own thread.
            let existing = unsafe { &*old_ptr };
            let mut clone: Vec<HookEntry<T>> = existing
                .iter()
                .map(|e| HookEntry {
                    id: e.id,
                    state: e.state.clone(),
                })
                .collect();
            clone.push(entry);
            clone
        };

        let new_ptr = Box::into_raw(Box::new(new_vec));
        let prev = self.head.swap(new_ptr, Ordering::AcqRel);
        if !prev.is_null() {
            // SAFETY: we just replaced the live Vec; no concurrent
            // reader will start a new traversal of `prev` after the
            // swap. Reclaim the old box.
            unsafe {
                drop(Box::from_raw(prev));
            }
        }
        id
    }

    /// Unregister the subscriber with the given handle. Idempotent —
    /// unregistering an unknown / already-removed handle is a no-op
    /// and returns `false`.
    ///
    /// Caller must hold the connection Mutex.
    pub(crate) fn unregister(&self, id: u64) -> bool
    where
        T: Clone,
    {
        let old_ptr = self.head.load(Ordering::Acquire);
        if old_ptr.is_null() {
            return false;
        }
        // SAFETY: see `register`. Caller holds the Mutex.
        let existing = unsafe { &*old_ptr };
        let filtered: Vec<HookEntry<T>> = existing
            .iter()
            .filter(|e| e.id != id)
            .map(|e| HookEntry {
                id: e.id,
                state: e.state.clone(),
            })
            .collect();

        if filtered.len() == existing.len() {
            return false;
        }

        let new_ptr = if filtered.is_empty() {
            std::ptr::null_mut()
        } else {
            Box::into_raw(Box::new(filtered))
        };
        let prev = self.head.swap(new_ptr, Ordering::AcqRel);
        if !prev.is_null() {
            // SAFETY: see `register`.
            unsafe {
                drop(Box::from_raw(prev));
            }
        }
        true
    }

    /// Run `f` against the current snapshot of subscribers. Used by C
    /// callbacks; lock-free.
    ///
    /// # Safety
    ///
    /// The caller must guarantee the `HookList` outlives the borrow
    /// of `&[HookEntry<T>]` passed to `f`. In practice this is
    /// trivially true because the C callback runs while SQLite holds
    /// the connection Mutex (so the conn — and the list — is alive
    /// for the duration of the call).
    pub(crate) unsafe fn for_each_snapshot<F>(&self, mut f: F)
    where
        F: FnMut(&HookEntry<T>),
    {
        let head = self.head.load(Ordering::Acquire);
        if head.is_null() {
            return;
        }
        // SAFETY: callers contract.
        let snapshot = unsafe { &*head };
        for entry in snapshot.iter() {
            f(entry);
        }
    }

    /// True if there are no subscribers. O(1).
    pub(crate) fn is_empty(&self) -> bool {
        self.head.load(Ordering::Acquire).is_null()
    }

    /// Reclaim any list still held by the slot. Used by this type's
    /// `Drop`: a `HookList` field of `XqliteConn` drops after its `conn`
    /// field, or after its destructor removed the callback that reads it, so
    /// no callback can fire and dereference the snapshot.
    pub(crate) fn drop_all(&self) {
        let ptr = self.head.swap(std::ptr::null_mut(), Ordering::AcqRel);
        if !ptr.is_null() {
            // SAFETY: see `drop_hook`. The Connection is gone; the C
            // callback won't fire again. We own the allocation.
            unsafe {
                drop(Box::from_raw(ptr));
            }
        }
    }
}

impl<T> Default for HookList<T> {
    fn default() -> Self {
        Self::new()
    }
}

impl<T> Drop for HookList<T> {
    fn drop(&mut self) {
        self.drop_all();
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::panic::{AssertUnwindSafe, catch_unwind};
    use std::sync::Arc;

    #[test]
    fn a_registration_that_fails_or_panics_drops_the_new_state() {
        let slot = AtomicPtr::new(std::ptr::null_mut());
        let state = Arc::new(());

        let failed = install_hook(&slot, Arc::clone(&state), |_| {
            Err(XqliteError::ConnectionClosed)
        });
        assert!(matches!(failed, Err(XqliteError::ConnectionClosed)));
        assert_eq!(Arc::strong_count(&state), 1);

        let panicked = catch_unwind(AssertUnwindSafe(|| {
            install_hook(&slot, Arc::clone(&state), |_| panic!("no registration"))
        }));
        assert!(panicked.is_err());
        assert_eq!(Arc::strong_count(&state), 1);

        assert!(slot.load(Ordering::Acquire).is_null());
    }
}
