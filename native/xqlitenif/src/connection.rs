use crate::atoms;
use crate::authorizer::{ActionKind, AuthorizerState};
use crate::blob;
use crate::busy_handler::{self, BusySlotFlags, BusySlotState};
use crate::cancel::XqliteCancelToken;
use crate::commit_hook;
use crate::error::{Retry, XqliteError};
use crate::explain_analyze::collect_scan_statistics;
use crate::hook_util::{self, HookList, HookSubscriber};
use crate::progress_dispatch::{self, ProgressDispatch};
use crate::release;
use crate::rollback_hook;
use crate::session::OrphanSession;
use crate::stack::on_large_stack;
use crate::statement;
use crate::transaction;
use crate::update_hook;
use crate::util::encode_text;
use crate::wal_hook::{self, WalDispatch};
use rusqlite::ffi;
use rusqlite::{Connection, Error as RusqliteError, OpenFlags};
use rustler::{Encoder, Env, Resource, ResourceArc, Term, resource_impl, types::map::map_new};
use std::collections::{HashMap, HashSet};
use std::mem::ManuallyDrop;
use std::ops::{Deref, DerefMut};
use std::sync::Arc;
use std::sync::atomic::AtomicBool;
use std::sync::atomic::AtomicPtr;
use std::sync::atomic::Ordering;
use std::sync::{Mutex, MutexGuard, PoisonError, TryLockError};

/// One raw handle xqlite opened on a connection: a prepared statement (a
/// stream owns one of those too) or an incremental blob. The cell is shared
/// with the resource that owns the handle, so whoever reaches it first —
/// the owner's finalize, the release its `Drop` queued, or the connection's
/// own close — swaps it to null and hands the handle back to SQLite exactly once.
#[derive(Debug)]
pub(crate) enum ChildHandle {
    Stmt(Arc<AtomicPtr<ffi::sqlite3_stmt>>),
    Blob(Arc<AtomicPtr<ffi::sqlite3_blob>>),
}

impl ChildHandle {
    fn key(&self) -> usize {
        match self {
            ChildHandle::Stmt(cell) => Arc::as_ptr(cell) as usize,
            ChildHandle::Blob(cell) => Arc::as_ptr(cell) as usize,
        }
    }

    /// Takes the raw handle out of the cell and gives it back to SQLite.
    ///
    /// # Safety
    ///
    /// The caller holds the owning connection's `Mutex` for the whole call —
    /// or holds it poisoned, which keeps every other thread out of SQLite on
    /// that connection, or owns its `Connection` as a dropped connection's
    /// close job does — and the cell holds null or a handle SQLite created
    /// on `db`.
    pub(crate) unsafe fn release(&self, db: *mut ffi::sqlite3) -> Result<(), XqliteError> {
        // SAFETY: the swap gives the handle to this call alone, and no other thread
        // is in SQLite (fn contract); SQLite frees the handle whatever it answers.
        unsafe {
            match self {
                ChildHandle::Stmt(cell) => {
                    let ptr = cell.swap(std::ptr::null_mut(), Ordering::AcqRel);
                    match ptr.is_null() {
                        true => Ok(()),
                        false => statement::end_run(db, ptr, ffi::sqlite3_finalize),
                    }
                }
                ChildHandle::Blob(cell) => {
                    let ptr = cell.swap(std::ptr::null_mut(), Ordering::AcqRel);
                    let rc = match ptr.is_null() {
                        true => ffi::SQLITE_OK,
                        false => ffi::sqlite3_blob_close(ptr),
                    };
                    // SQLite ended an aborted handle before, and every call since answered that.
                    match rc == ffi::SQLITE_OK || rc & 0xFF == ffi::SQLITE_ABORT {
                        true => Ok(()),
                        false => Err(blob::blob_error(db, rc)),
                    }
                }
            }
        }
    }
}

/// A handle whose resource was collected, queued on its connection for release.
#[derive(Debug)]
pub(crate) enum Orphan {
    Child(ChildHandle),
    Session(OrphanSession),
}

#[derive(Debug)]
pub(crate) struct XqliteConn {
    conn: Mutex<Option<Connection>>,

    // Every statement, stream and blob xqlite opened on this connection and
    // has not released yet, keyed by its cell's address. `close_connection`
    // drains it before dropping the `Connection`, so `sqlite3_close` finds
    // no Vdbe of ours and frees the handle instead of answering SQLITE_BUSY.
    // Statements a virtual-table module owns are not in here: SQLite
    // disconnects those itself during close. Lock order is always the
    // connection Mutex first, this one second.
    pub(crate) children: Mutex<HashMap<usize, ChildHandle>>,

    /// What destructors queued (`release::orphan`). Its lock is taken alone,
    /// to push, to take the whole list, or to look whether it is empty.
    pub(crate) orphans: Mutex<Vec<Orphan>>,

    pub(crate) extensions_enabled: AtomicBool,

    pub(crate) read_only: bool,

    pub(crate) callback_boxes: CallbackBoxes,

    // What the busy slot holds, readable without touching its box. The
    // authorizer's state owns a clone.
    pub(crate) busy_flags: Arc<BusySlotFlags>,

    // The action kinds `set_authorizer` denies, `None` when the caller
    // asked for none. One authorizer callback serves these and the busy slot.
    pub(crate) denied_actions: Mutex<Option<HashSet<ActionKind>>>,

    // `wal_hook` carries the subscriber list plus the emulated
    // autocheckpoint threshold (the wal_hook C slot and SQLite's
    // built-in autocheckpoint are mutually exclusive — see WalDispatch).
    // The master callback is re-installed by the `set_pragma` NIF when
    // the `wal_autocheckpoint` PRAGMA steals the slot.
    pub(crate) wal_hook: WalDispatch,
    pub(crate) update_hook: HookList<HookSubscriber>,
    pub(crate) commit_hook: HookList<HookSubscriber>,
    pub(crate) rollback_hook: Arc<HookList<HookSubscriber>>,

    /// Multi-subscriber dispatch on SQLite's single
    /// `sqlite3_progress_handler` slot. Owned directly (no box
    /// indirection); its address is stable for the lifetime of the
    /// resource and is what we register with SQLite at open time.
    /// Holds two `HookList`s — `cancels` (cancellable-query lifetime)
    /// and `subscribers` (per-conn, registered via `register_progress_hook`).
    pub(crate) progress_dispatch: ProgressDispatch,
}

#[resource_impl]
impl Resource for XqliteConn {}

impl XqliteConn {
    /// Records a child handle. The caller holds the connection Mutex, which
    /// is also what close takes, so no close can slip between opening the
    /// handle and registering it.
    pub(crate) fn register_child(&self, child: ChildHandle) -> Result<(), XqliteError> {
        let mut children = self
            .children
            .lock()
            .map_err(|e| XqliteError::LockError(e.to_string()))?;
        children.insert(child.key(), child);
        Ok(())
    }

    /// Releases one child handle and forgets it. The end call's code is answered
    /// only when `answer_end` holds: a statement whose last step answered no row
    /// has no write to commit, so that code repeats what a step answered.
    ///
    /// # Safety
    ///
    /// As `ChildHandle::release`: the caller holds this connection's Mutex
    /// for the whole call, or holds it poisoned.
    pub(crate) unsafe fn release_child(
        &self,
        child: &ChildHandle,
        db: *mut ffi::sqlite3,
        answer_end: bool,
    ) -> Result<(), XqliteError> {
        // SAFETY: forwarded from this function's own contract.
        let released = unsafe { child.release(db) };
        let forgotten = self.children.lock().map(|mut children| {
            children.remove(&child.key());
        });
        let ended = match answer_end {
            true => released,
            false => Ok(()),
        };
        ended.and(forgotten.map_err(|e| XqliteError::LockError(e.to_string())))
    }

    /// Releases every child handle still registered on this connection.
    ///
    /// # Safety
    ///
    /// As `ChildHandle::release`: the caller holds this connection's Mutex
    /// for the whole call.
    unsafe fn release_children(&self, db: *mut ffi::sqlite3) -> Result<(), XqliteError> {
        let mut children = self
            .children
            .lock()
            .map_err(|e| XqliteError::LockError(e.to_string()))?;
        for (_key, child) in children.drain() {
            // SAFETY: forwarded from this function's own contract.
            let _ = unsafe { child.release(db) };
        }
        Ok(())
    }

    /// The queue, its lock recovered when poisoned: a push or a take is never half done.
    pub(crate) fn queue(&self) -> MutexGuard<'_, Vec<Orphan>> {
        self.orphans.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// Calls `call` with the connection Mutex held (see `ConnGuard`), or, the Mutex held
    /// too, with the error of a poisoned one.
    fn lock_conn<R>(
        &self,
        call: impl FnOnce(Result<&mut Option<Connection>, XqliteError>) -> R,
    ) -> R {
        match self.conn.lock() {
            Ok(guard) => call(Ok(&mut *ConnGuard::new(self, guard))),
            Err(poisoned) => call(Err(XqliteError::LockError(poisoned.to_string()))),
        }
    }

    /// Releases the handles queued on this connection; a session is deleted only
    /// while the slot holds the `Connection`, and leaked once it does not.
    ///
    /// # Safety
    ///
    /// The caller holds this connection's Mutex, and `conn` is what the slot holds.
    unsafe fn release_orphans(&self, conn: Option<&Connection>) {
        let orphans = std::mem::take(&mut *self.queue());
        if let Some(conn) = conn {
            for orphan in orphans {
                match orphan {
                    Orphan::Child(child) => {
                        // SAFETY: forwarded from this function's own contract.
                        _ = unsafe { self.release_child(&child, conn.handle(), true) }
                    }
                    Orphan::Session(session) => drop(ManuallyDrop::into_inner(session.0)),
                }
            }
        }
    }

    /// Releases the queued handles while any are queued and the Mutex is free:
    /// the release thread's drain, and the look a holder takes after its unlock.
    pub(crate) fn release_queued(&self) {
        while !self.queue().is_empty() {
            match self.conn.try_lock() {
                // SAFETY: `guard` holds the connection Mutex.
                Ok(guard) => unsafe { self.release_orphans(guard.as_ref()) },
                Err(TryLockError::WouldBlock | TryLockError::Poisoned(_)) => break,
            }
        }
    }
}

/// A NIF call's hold of the connection Mutex. It releases the queued handles when
/// the hold starts and when it ends (not while a panic unwinds: that hold poisons
/// the lock), and looks again after the unlock: a destructor queues, then wakes
/// the release thread, whose `try_lock` fails while the hold lasts.
struct ConnGuard<'a> {
    conn: &'a XqliteConn,
    guard: ManuallyDrop<MutexGuard<'a, Option<Connection>>>,
}

impl<'a> ConnGuard<'a> {
    fn new(conn: &'a XqliteConn, guard: MutexGuard<'a, Option<Connection>>) -> Self {
        // SAFETY: `guard` holds the connection Mutex.
        unsafe { conn.release_orphans(guard.as_ref()) };
        let guard = ManuallyDrop::new(guard);
        ConnGuard { conn, guard }
    }
}

impl Deref for ConnGuard<'_> {
    type Target = Option<Connection>;

    fn deref(&self) -> &Option<Connection> {
        &self.guard
    }
}

impl DerefMut for ConnGuard<'_> {
    fn deref_mut(&mut self) -> &mut Option<Connection> {
        &mut self.guard
    }
}

impl Drop for ConnGuard<'_> {
    fn drop(&mut self) {
        // SAFETY: the field is taken here, once, and never read again.
        let guard = unsafe { ManuallyDrop::take(&mut self.guard) };
        if !std::thread::panicking() {
            // SAFETY: `guard` still holds the connection Mutex.
            unsafe { self.conn.release_orphans(guard.as_ref()) };
        }
        drop(guard);
        self.conn.release_queued();
    }
}

impl Drop for XqliteConn {
    /// Hands the connection to the release thread once the WAL hook, the progress
    /// handler and the update and commit hooks into this struct are off. A close that runs
    /// in here instead, a poisoned slot's by the field's own drop, must not send (`hook_util`).
    fn drop(&mut self) {
        if let Ok(slot) = self.conn.get_mut()
            && let Some(conn) = slot.take()
        {
            // SAFETY: `&mut self` is the only reference, and each call only
            // clears one of the connection's callback slots.
            unsafe {
                ffi::sqlite3_wal_hook(conn.handle(), None, std::ptr::null_mut());
                ffi::sqlite3_progress_handler(conn.handle(), 0, None, std::ptr::null_mut());
                ffi::sqlite3_update_hook(conn.handle(), None, std::ptr::null_mut());
                ffi::sqlite3_commit_hook(conn.handle(), None, std::ptr::null_mut());
            }
            let orphans = std::mem::take(&mut *self.queue());
            let mut boxes = std::mem::take(&mut self.callback_boxes);
            boxes.rollback_hook = Some(Arc::clone(&self.rollback_hook));
            let close = release::Job::Close(Box::new((conn, boxes, orphans)));
            if let Err(release::Job::Close(close)) = release::send(close) {
                rollback_hook::remove_callback(&close.0);
                release::Job::Close(close).run();
            }
        } else if let Err(poisoned) = self.conn.get_mut()
            && let Some(conn) = poisoned.into_inner()
        {
            rollback_hook::remove_callback(conn);
        }
    }
}

/// The boxes two raw callbacks read through the pointer SQLite hands back, freed
/// only once the connection has closed, which leaves both callbacks installed:
/// `XqliteConn` declares this field after `conn`, and a dropped connection's close
/// job frees it after the close.
#[derive(Debug, Default)]
pub(crate) struct CallbackBoxes {
    pub(crate) busy: AtomicPtr<BusySlotState>,
    pub(crate) authorizer: AtomicPtr<AuthorizerState>,
    pub(crate) rollback_hook: Option<Arc<HookList<HookSubscriber>>>,
}

impl Drop for CallbackBoxes {
    fn drop(&mut self) {
        hook_util::drop_hook(&self.busy);
        hook_util::drop_hook(&self.authorizer);
    }
}

#[derive(Debug)]
pub(crate) struct XqliteQueryResult<'a> {
    pub(crate) columns: Vec<String>,
    pub(crate) rows: Vec<Vec<Term<'a>>>,
    pub(crate) num_rows: usize,
}

/// Encodes the column names as a list of binaries via the graceful
/// `encode_text` (fallible `allocate_binary`) rather than rustler's `str` encoder,
/// so an allocation failure surfaces as a structured error instead of aborting
/// — consistent with the row-value TEXT path.
fn encode_column_names<'a>(env: Env<'a>, columns: &[String]) -> Result<Term<'a>, XqliteError> {
    let terms = columns
        .iter()
        .map(|name| encode_text(env, name.as_bytes()))
        .collect::<Result<Vec<Term<'a>>, XqliteError>>()?;
    Ok(terms.encode(env))
}

impl Encoder for XqliteQueryResult<'_> {
    fn encode<'b>(&self, env: Env<'b>) -> Term<'b> {
        let map_value_result: Result<Term, String> = encode_column_names(env, &self.columns)
            .map_err(|e| format!("{e:?}"))
            .and_then(|columns| {
                map_new(env)
                    .map_put(atoms::columns(), columns)
                    .map_err(|_| "Failed to insert :columns key".to_string())
            })
            .and_then(|map| {
                map.map_put(atoms::rows(), &self.rows)
                    .map_err(|_| "Failed to insert :rows key".to_string())
            })
            .and_then(|map| {
                map.map_put(atoms::num_rows(), self.num_rows)
                    .map_err(|_| "Failed to insert :num_rows key".to_string())
            });

        match map_value_result {
            Ok(final_map) => final_map,
            Err(context) => {
                let err = XqliteError::InternalEncodingError { context };
                err.encode(env)
            }
        }
    }
}

pub(crate) fn open_connection(
    path: String,
    flags: OpenFlags,
) -> Result<ResourceArc<XqliteConn>, XqliteError> {
    on_large_stack(|| {
        let read_only = flags.contains(OpenFlags::SQLITE_OPEN_READ_ONLY);
        let opened = open(&path, flags).and_then(|conn| match read_only {
            true => crate::nif::keep_read_only(conn),
            false => Ok(conn),
        });
        handle_open_result(opened, path, read_only)
    })
    .flatten()
}

/// Opens a second connection for a call that already runs on the large stack: only such a
/// call has a connection to give as `_held`.
pub(crate) fn open_second_connection(
    _held: &Connection,
    path: &str,
    flags: OpenFlags,
) -> rusqlite::Result<Connection> {
    open(path, flags)
}

#[expect(clippy::disallowed_methods)]
fn open(path: &str, flags: OpenFlags) -> rusqlite::Result<Connection> {
    let conn = Connection::open_with_flags(path, flags)?;
    collect_scan_statistics(&conn, false)?;
    crate::limits::set_opening(&conn, None);
    Ok(conn)
}

fn handle_open_result(
    open_result: Result<Connection, RusqliteError>,
    path: String,
    read_only: bool,
) -> Result<ResourceArc<XqliteConn>, XqliteError> {
    match open_result {
        Ok(conn) => {
            release::KEEP_LOADED.get_or_init(|| ResourceArc::new(XqliteCancelToken::new()));

            let handle = ResourceArc::new(XqliteConn {
                conn: Mutex::new(Some(conn)),
                children: Mutex::new(HashMap::new()),
                orphans: Mutex::new(Vec::new()),
                extensions_enabled: AtomicBool::new(false),
                read_only,
                callback_boxes: CallbackBoxes::default(),
                busy_flags: Arc::new(BusySlotFlags::default()),
                denied_actions: Mutex::new(None),
                wal_hook: WalDispatch::new(),
                update_hook: HookList::new(),
                commit_hook: HookList::new(),
                rollback_hook: Arc::new(HookList::new()),
                progress_dispatch: ProgressDispatch::new(),
            });

            // Install master callbacks for every multi-subscriber hook.
            // Each is registered exactly once for the connection's
            // lifetime; subscriber-level register/unregister never
            // touches SQLite again.
            {
                let conn_guard = handle
                    .conn
                    .lock()
                    .map_err(|e| XqliteError::LockError(e.to_string()))?;
                if let Some(conn_ref) = conn_guard.as_ref() {
                    // SAFETY: the conn Mutex is held, and each reference is a field beside it.
                    unsafe {
                        progress_dispatch::install_callback(
                            conn_ref,
                            &handle.progress_dispatch,
                        );
                        wal_hook::install_callback(conn_ref, &handle.wal_hook);
                        update_hook::install_callback(conn_ref, &handle.update_hook);
                        commit_hook::install_callback(conn_ref, &handle.commit_hook);
                        rollback_hook::install_callback(conn_ref, &handle.rollback_hook);
                    }
                    busy_handler::install(conn_ref, &handle)?;
                }
            }
            Ok(handle)
        }
        Err(e) => Err(match e {
            RusqliteError::SqliteFailure(ffi_err, msg_opt) => {
                XqliteError::CannotOpenDatabase {
                    path,
                    code: ffi_err.extended_code.get(),
                    message: msg_opt.unwrap_or_else(|| ffi_err.to_string()),
                }
            }
            other_err => XqliteError::CannotOpenDatabase {
                path,
                code: -1,
                message: other_err.to_string(),
            },
        }),
    }
}

pub(crate) fn close_connection(handle: &ResourceArc<XqliteConn>) -> Result<(), XqliteError> {
    on_any_stack(|| handle.lock_conn(|slot| drain_and_close_connection(handle, slot?)))
}

fn drain_and_close_connection(
    handle: &XqliteConn,
    slot: &mut Option<Connection>,
) -> Result<(), XqliteError> {
    match slot.as_ref() {
        // Second close is a no-op: the first one emptied the registry.
        None => Ok(()),
        Some(conn) => {
            // SAFETY: the connection Mutex is held for the whole drain, so no
            // other thread is inside a `sqlite3_*` call on this handle, and
            // every registered cell holds null or a handle opened on it.
            unsafe { handle.release_children(conn.handle())? };
            free_handle(slot)
        }
    }
}

/// Runs a call that compiles no SQL, on the thread's own stack when the system refuses it a
/// large one: refused, it would leave its caller half way through a release, a run or a write.
fn on_any_stack<R>(call: impl Fn() -> R) -> R {
    on_large_stack(&call).unwrap_or_else(|_refused| call())
}

/// Hands `call`, which only releases, the raw handle with the connection Mutex held; it is
/// null once the connection is closed.
pub(crate) fn release_handle_under_lock<R>(
    handle: &XqliteConn,
    call: impl Fn(Result<*mut ffi::sqlite3, XqliteError>) -> R,
) -> R {
    // SAFETY: the pointer is only read here, and the Mutex stays held for `call`.
    let db = |conn: &Connection| unsafe { conn.handle() };
    let db = |slot: &mut Option<Connection>| slot.as_ref().map_or(std::ptr::null_mut(), db);
    on_any_stack(|| handle.lock_conn(|slot| call(slot.map(db))))
}

/// Hands `call`, which compiles no SQL, the open connection's raw handle, its Mutex held.
pub(crate) fn with_handle_on_any_stack<R>(
    handle: &XqliteConn,
    call: impl Fn(*mut ffi::sqlite3) -> Result<R, XqliteError>,
) -> Result<R, XqliteError> {
    on_any_stack(|| {
        handle.lock_conn(|slot| {
            let conn = slot?.as_ref().ok_or(XqliteError::ConnectionClosed)?;
            // SAFETY: the pointer is only read here, and the Mutex stays held for `call`.
            call(unsafe { conn.handle() })
        })
    })
}

/// Runs `sqlite3_close` and answers its result: dropping the `Connection`
/// would discard it inside rusqlite's `Drop`. A refused close hands the
/// connection back, so it goes into the slot again and can be closed later;
/// its children are gone either way, the drain having run first.
fn free_handle(slot: &mut Option<Connection>) -> Result<(), XqliteError> {
    match slot.take() {
        None => Ok(()),
        Some(conn) => conn.close().map_err(|(conn, err)| {
            *slot = Some(conn);
            XqliteError::from(err)
        }),
    }
}

/// Re-arms around `func`, then judges; every path preparing SQL passes here, under the Mutex.
#[inline]
pub(crate) fn rearm_and_judge<F, R>(
    conn: &Connection,
    handle: &XqliteConn,
    func: F,
) -> Result<R, XqliteError>
where
    F: FnOnce() -> Result<R, XqliteError>,
{
    busy_handler::rearm(conn, handle)?;
    let result = func();
    judge(conn, handle, result)
}

fn judge<R>(
    conn: &Connection,
    handle: &XqliteConn,
    result: Result<R, XqliteError>,
) -> Result<R, XqliteError> {
    let asked = handle.busy_flags.asked();
    // Only an allocation failure in the PRAGMA read, or a misuse SQLite cannot answer on a
    // live connection, fails here; the flags stay set and the next call's re-arm tries again.
    _ = busy_handler::rearm(conn, handle);

    result.map_err(|error| match error {
        // SQLite's "statements in progress" to a COMMIT or RELEASE beside this connection's
        // own running write, given without asking (sqlite3.c:102160-102169, :102036-102043).
        XqliteError::DatabaseBusy { .. } if !asked && transaction::write_mid_run(conn) => {
            XqliteError::StatementMidRun
        }
        // `classify_sqlite_error`'s SQLITE_BUSY, not yet decided.
        XqliteError::DatabaseBusy {
            code,
            message,
            retry: Retry::Unjudged,
            sql,
        } => {
            let retry = match conn.is_autocommit() || asked {
                true => Retry::Call,
                false => Retry::Transaction,
            };
            let sql = sql.filter(|_| retry == Retry::Call);
            XqliteError::DatabaseBusy {
                code,
                message,
                retry,
                sql,
            }
        }
        // Another answer SQLite gave after asking: `schemaIsValid` skips its check on a busy
        // read lock, and the cached schema answered (sqlite3.c:152141-152146). A batch's is
        // made in `query.rs:core_execute_batch`, with the text still to run.
        answered if asked && crate::error::is_sqlite_answer(&answered) => {
            XqliteError::DatabaseBusy {
                code: ffi::SQLITE_BUSY,
                message: "database is locked".to_owned(),
                retry: Retry::Call,
                sql: None,
            }
        }
        judged => judged,
    })
}

#[inline]
pub(crate) fn with_conn<F, R>(
    handle: &ResourceArc<XqliteConn>,
    func: F,
) -> Result<R, XqliteError>
where
    F: FnOnce(&Connection) -> Result<R, XqliteError>,
{
    with_conn_or_error(handle, |conn| {
        let conn = conn?;
        rearm_and_judge(conn, handle, || func(conn))
    })
}

/// Calls `call` on the large stack, the connection Mutex held, with the open connection or
/// with why there is none: it is closed, or its Mutex is poisoned.
#[inline]
pub(crate) fn with_conn_or_error<R>(
    handle: &XqliteConn,
    call: impl FnOnce(Result<&Connection, XqliteError>) -> Result<R, XqliteError>,
) -> Result<R, XqliteError> {
    on_large_stack(|| {
        handle.lock_conn(|slot| {
            call(slot.and_then(|slot| slot.as_ref().ok_or(XqliteError::ConnectionClosed)))
        })
    })
    .flatten()
}

#[inline]
pub(crate) fn with_conn_mut<F, R>(
    handle: &ResourceArc<XqliteConn>,
    func: F,
) -> Result<R, XqliteError>
where
    F: FnOnce(&mut Connection) -> Result<R, XqliteError>,
{
    on_large_stack(|| {
        handle.lock_conn(|slot| {
            let conn = slot?.as_mut().ok_or(XqliteError::ConnectionClosed)?;
            busy_handler::rearm(conn, handle)?;
            let result = func(conn);
            judge(conn, handle, result)
        })
    })
    .flatten()
}

#[cfg(test)]
mod tests {
    use super::*;
    use rusqlite::session::Session;
    use std::ffi::CString;
    use std::panic::{AssertUnwindSafe, catch_unwind};
    use std::sync::atomic::AtomicUsize;

    // A statement rusqlite does not own is the one way a test can make
    // `sqlite3_close` refuse: the connection comes back with the error, which
    // this crate classifies rather than discards.
    #[test]
    fn a_refused_close_answers_the_classified_error_and_keeps_the_rollback_hook() {
        let handle = open_handle();
        let mut slot = handle.conn.lock().expect("an unpoisoned lock");
        let conn = slot.as_ref().expect("an open connection");
        let sql = CString::new("SELECT 1").expect("SQL without a NUL byte");
        let mut stmt: *mut ffi::sqlite3_stmt = std::ptr::null_mut();

        // SAFETY: the connection outlives the calls, `sql` is a valid
        // NUL-terminated string, `stmt` is valid for writing, and the
        // statement left behind is finalized below.
        let rc = unsafe {
            rollback_hook::install_callback(conn, &handle.rollback_hook);
            ffi::sqlite3_prepare_v2(
                conn.handle(),
                sql.as_ptr(),
                -1,
                &mut stmt,
                std::ptr::null_mut(),
            )
        };
        assert_eq!(rc, ffi::SQLITE_OK);

        let refused = free_handle(&mut slot);
        assert!(matches!(refused, Err(XqliteError::DatabaseBusy { .. })));

        let conn = slot.as_ref().expect("the connection SQLite kept open");
        // SAFETY: `stmt` is the statement prepared above on `conn`, which is
        // still open because the close was refused, and nothing else holds it.
        let (rc, hook_argument) = unsafe {
            let rc = ffi::sqlite3_finalize(stmt);
            (
                rc,
                ffi::sqlite3_rollback_hook(conn.handle(), None, std::ptr::null_mut()),
            )
        };
        assert_eq!(rc, ffi::SQLITE_OK);
        assert!(std::ptr::eq(hook_argument.cast(), &*handle.rollback_hook));
        assert!(free_handle(&mut slot).is_ok() && slot.is_none());
    }

    #[test]
    fn a_declined_close_job_takes_the_rollback_hook_off() {
        let conn = Connection::open_in_memory().expect("a connection");
        std::mem::forget(conn.prepare("SELECT 1").expect("a statement"));
        // SAFETY: SQLite declines to close `db` while the forgotten statement lives.
        unsafe {
            let (db, list) = (conn.handle(), HookList::new());
            rollback_hook::install_callback(&conn, &list);
            release::Job::Close(Box::new((conn, CallbackBoxes::default(), vec![]))).run();
            assert!(ffi::sqlite3_rollback_hook(db, None, std::ptr::null_mut()).is_null());
        }
    }

    struct CountOnDrop(Arc<BusySlotFlags>, Arc<AtomicUsize>);

    impl Drop for CountOnDrop {
        fn drop(&mut self) {
            self.1.store(Arc::strong_count(&self.0), Ordering::SeqCst);
        }
    }

    // Deleting a session drops its table filter, and what the filter owns, in the release.
    fn queue_panicking_release(handle: &XqliteConn, conn: &Connection) {
        struct PanicOnDrop;
        impl Drop for PanicOnDrop {
            fn drop(&mut self) {
                panic!("a release that panics");
            }
        }
        let (planted, mut session) = (PanicOnDrop, Session::new(conn).expect("a session"));
        session.table_filter(Some(move |_table: &str| size_of_val(&planted) == 0));
        // SAFETY: the queue gives the session up only while the connection is open.
        let session = unsafe { std::mem::transmute::<Session<'_>, Session<'static>>(session) };
        let orphan = OrphanSession(ManuallyDrop::new(session));
        handle.queue().push(Orphan::Session(orphan));
    }

    fn open_handle() -> XqliteConn {
        XqliteConn {
            conn: Mutex::new(Some(Connection::open_in_memory().expect("a connection"))),
            children: Mutex::new(HashMap::new()),
            orphans: Mutex::new(Vec::new()),
            extensions_enabled: AtomicBool::new(false),
            read_only: false,
            callback_boxes: CallbackBoxes::default(),
            busy_flags: Arc::new(BusySlotFlags::default()),
            denied_actions: Mutex::new(None),
            wal_hook: WalDispatch::new(),
            update_hook: HookList::new(),
            commit_hook: HookList::new(),
            rollback_hook: Arc::new(HookList::new()),
            progress_dispatch: ProgressDispatch::new(),
        }
    }

    // rusqlite keeps a commit hook's closure as client data, which SQLite's close frees,
    // so the witness in it counts the busy flags' owners while the connection closes.
    fn close_with_a_witness(release_panics: bool) {
        let handle = open_handle();
        let recorded = Arc::new(AtomicUsize::new(0));
        let owners = {
            let mut guard = handle.conn.lock().expect("an unpoisoned lock");
            let conn = guard.as_mut().expect("an open connection");
            crate::authorizer::set(conn, &handle, HashSet::new()).expect("an authorizer");
            let witness = CountOnDrop(Arc::clone(&handle.busy_flags), Arc::clone(&recorded));
            let hook = move || witness.0.asked();
            conn.commit_hook(Some(hook)).expect("a commit hook");
            if release_panics {
                queue_panicking_release(&handle, conn);
            }
            Arc::strong_count(&handle.busy_flags)
        };

        let dropped = catch_unwind(AssertUnwindSafe(|| drop(handle)));
        assert_eq!(dropped.is_err(), release_panics);
        assert_eq!(recorded.load(Ordering::SeqCst), owners);
    }

    #[test]
    fn the_authorizer_state_outlives_the_connection_close() {
        close_with_a_witness(false);
        close_with_a_witness(true);
    }

    #[test]
    fn a_panic_as_a_hold_ends_releases_the_lock() {
        let handle = open_handle();
        let mut queued = false;
        let hold = || {
            handle.lock_conn(|slot| {
                let slot = slot.expect("an unpoisoned lock");
                queue_panicking_release(&handle, slot.as_ref().expect("an open connection"));
                queued = true;
            })
        };
        assert!(catch_unwind(AssertUnwindSafe(hold)).is_err() && queued);
        let next = handle.conn.try_lock();
        assert!(matches!(next, Err(TryLockError::Poisoned(_))));
    }

    fn drop_inside_a_transaction(panics: bool) {
        static CALLS: AtomicUsize = AtomicUsize::new(0);
        extern "C" fn count_call(_: *mut std::ffi::c_void) {
            CALLS.fetch_add(1, Ordering::SeqCst);
        }
        let handle = open_handle();
        let poisoned = catch_unwind(AssertUnwindSafe(|| {
            let hold = handle.conn.lock().expect("an unpoisoned lock");
            let conn = hold.as_ref().expect("an open connection");
            conn.execute_batch("BEGIN").expect("an open transaction");
            let null = std::ptr::null_mut();
            // SAFETY: the lock is held, and the hook reads no argument.
            unsafe { ffi::sqlite3_rollback_hook(conn.handle(), Some(count_call), null) };
            assert!(!panics, "a call that panics");
        }));
        assert!(poisoned.is_err() == panics && handle.conn.is_poisoned() == panics);
        drop(handle);
        assert_eq!(CALLS.load(Ordering::SeqCst), 0);
    }

    #[test]
    fn a_close_in_the_destructor_has_the_rollback_hook_off() {
        _ = [true, false].map(drop_inside_a_transaction);
    }

    #[test]
    fn a_failed_install_keeps_the_stored_deny_list() {
        let handle = open_handle();
        let denied = Some(HashSet::from([ActionKind::Insert]));
        *handle.denied_actions.lock().expect("a lock") = denied.clone();
        // SAFETY: SQLite answers SQLITE_MISUSE for a null handle and reads nothing through it.
        let conn = unsafe { Connection::from_handle(std::ptr::null_mut()) }.expect("no error");
        assert!(crate::authorizer::set(&conn, &handle, HashSet::new()).is_err());
        assert!(crate::authorizer::remove(&conn, &handle).is_err());
        assert_eq!(*handle.denied_actions.lock().expect("a lock"), denied);
    }
}
