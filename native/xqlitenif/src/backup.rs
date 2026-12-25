use crate::atoms;
use crate::busy_handler::BusySlotFlags;
use crate::cancel::cancel_if_signalled;
use crate::error::XqliteError;
use rusqlite::backup::{Backup, StepResult};
use rusqlite::{Connection, OpenFlags, ffi};
use rustler::Atom;
use std::ffi::{CString, c_int};
use std::ptr::null_mut;
use std::sync::Arc;
use std::sync::atomic::AtomicBool;
use std::time::Duration;

/// SQLite's step count for every remaining page in one step.
pub(crate) const ALL_PAGES: c_int = -1;

/// Copies `db_name` of `conn` over the main database of the file at
/// `dest_path`, `pages` pages a step. The tokens are read before the file is
/// opened, so a signalled one creates no file, and between steps.
pub(crate) fn backup_to(
    conn: &Connection,
    busy_flags: &BusySlotFlags,
    db_name: &str,
    dest_path: &str,
    pages: c_int,
    tokens: &[Arc<AtomicBool>],
    on_step: impl FnMut(Option<(c_int, c_int)>, Atom),
) -> Result<(), XqliteError> {
    cancel_if_signalled(tokens)?;
    let mut dst = open_file(conn, dest_path, OpenFlags::default())?;
    let steps = |backup: &Backup<'_, '_>| run(backup, pages, tokens, on_step);
    copy_database((conn, db_name), (&mut dst, "main"), busy_flags, steps)
}

/// Copies the main database of the file at `src_path` over `db_name`. The file
/// is opened read-only and never created. A source with no pages is rejected
/// before anything is copied, and so is a copy while any statement, stream or
/// blob of the connection is mid-run, since the copy's end drops every cached
/// schema. The copy brings the source's header along, so a WAL source goes
/// through `rollback_copy` where the connection could not open the result.
pub(crate) fn restore_from(
    conn: &mut Connection,
    busy_flags: &BusySlotFlags,
    db_name: &str,
    src_path: &str,
    read_only: bool,
) -> Result<(), XqliteError> {
    // The backup API writes past `query_only`, which is all that keeps a
    // read-only connection on a shared cache opened read-write from writing.
    if read_only {
        return Err(XqliteError::CannotRestoreReadOnly);
    }
    let flags = OpenFlags::SQLITE_OPEN_READ_ONLY
        | OpenFlags::SQLITE_OPEN_NO_MUTEX
        | OpenFlags::SQLITE_OPEN_URI;
    let src = open_file(conn, src_path, flags)?;
    crate::limits::set_opening(&src, Some(conn));
    // One read transaction, so no other connection changes the journal mode before the copy.
    src.execute_batch("BEGIN")?;
    let pages: i64 = src.query_row("PRAGMA page_count", [], |row| row.get(0))?;
    if pages == 0 {
        return Err(XqliteError::NoPages);
    }
    let journal: String = src.query_row("PRAGMA journal_mode", [], |row| row.get(0))?;
    crate::progress_dispatch::require_idle(conn)?;
    let src = match journal == "wal" && rejects_wal_header(conn, db_name)? {
        true => rollback_copy(src, pages)?,
        false => src,
    };
    let steps = |backup: &Backup<'_, '_>| run(backup, ALL_PAGES, &[], |_, _| ());
    copy_database((&src, "main"), (conn, db_name), busy_flags, steps)
}

fn copy_database(
    (src, src_name): (&Connection, &str),
    (dst, dst_name): (&mut Connection, &str),
    flags: &BusySlotFlags,
    run_steps: impl FnOnce(&Backup<'_, '_>) -> Result<(), XqliteError>,
) -> Result<(), XqliteError> {
    // SAFETY: the caller holds `dst`'s Mutex or opened it for this copy, so its handle is live.
    let dst_handle = unsafe { dst.handle() };
    let backup = Backup::new_with_names(src, src_name, dst, dst_name)?;
    let copied = run_steps(&backup);
    // SAFETY: as above: `backup` still borrows `dst`, and no other call runs on it.
    let dst_state = unsafe { crate::schema::txn_state_of(dst_handle, dst_name) }?;
    drop(backup);
    let page_size = |conn: &Connection, name: &str| {
        flags.own_read(|| conn.pragma_query_value(Some(name), "page_size", |row| row.get(0)))
    };
    match copied {
        // SQLite judges the page sizes once it holds the write lock, which no read-only `dst` gives.
        Err(XqliteError::ReadOnlyDatabase { extended_code, .. })
            if extended_code == ffi::SQLITE_READONLY && dst_state == ffi::SQLITE_TXN_WRITE =>
        {
            match (page_size(src, src_name)?, page_size(dst, dst_name)?) {
                (source, dest) if source == dest => copied,
                (source, dest) => Err(XqliteError::PageSizeMismatch { source, dest }),
            }
        }
        copied => copied,
    }
}

/// Whether SQLite would answer `SQLITE_CANTOPEN` for `db_name` once its header
/// says WAL, as `sqlite3PagerWalSupported` decides it: the file has no shared
/// memory, as a loaded image has none, or was opened with `nolock=1`. A
/// `:memory:` database has no file methods, and SQLite ignores its header there.
fn rejects_wal_header(conn: &Connection, db_name: &str) -> Result<bool, XqliteError> {
    let name = CString::new(db_name).map_err(|_| XqliteError::NulErrorInString)?;
    let mut file: *mut ffi::sqlite3_file = null_mut();
    // SAFETY: the caller holds the connection Mutex, so `handle()` is the live `sqlite3*`.
    // SQLite sets `file` to the database's open file or leaves it NULL; the file, its methods
    // and its name live until the database is closed.
    unsafe {
        let pointer = (&raw mut file).cast();
        let handle = conn.handle();
        ffi::sqlite3_file_control(
            handle,
            name.as_ptr(),
            ffi::SQLITE_FCNTL_FILE_POINTER,
            pointer,
        );
        let path = ffi::sqlite3_db_filename(handle, name.as_ptr());
        let no_lock = ffi::sqlite3_uri_boolean(path, c"nolock".as_ptr(), 0) != 0;
        let methods = file.as_ref().and_then(|file| file.pMethods.as_ref());
        Ok(methods.is_some_and(|methods| {
            no_lock || methods.iVersion < 2 || methods.xShmMap.is_none()
        }))
    }
}

/// `src` in memory with a rollback-journal header, as `deserialize` loads an image.
fn rollback_copy(mut src: Connection, pages: i64) -> Result<Connection, XqliteError> {
    let image = src
        .serialize("main")
        .and_then(|image| crate::nif::rollback_image(&image))
        .map_err(|_| crate::nif::serialize_failure(&src, pages))?;
    let mut copy =
        crate::connection::open_second_connection(&src, ":memory:", OpenFlags::default())?;
    copy.deserialize("main", image, true)?;
    Ok(copy)
}

/// Opens the file at `path` with no busy wait, so a lock another connection
/// holds on it answers at once rather than after rusqlite's 5000 ms, and
/// rejects a name SQLite gives no file for — `""`, `:memory:` or another
/// in-memory name, which it opens as a new empty database — with
/// `SQLITE_CANTOPEN`.
fn open_file(
    held: &Connection,
    path: &str,
    flags: OpenFlags,
) -> Result<Connection, XqliteError> {
    let conn = crate::connection::open_second_connection(held, path, flags).map_err(
        |err| match err {
            rusqlite::Error::SqliteFailure(ffi_err, message) => {
                XqliteError::CannotOpenDatabase {
                    path: path.to_string(),
                    code: ffi_err.extended_code.get(),
                    message: message.unwrap_or_else(|| ffi_err.to_string()),
                }
            }
            other => XqliteError::from(other),
        },
    )?;
    conn.busy_timeout(Duration::ZERO)?;
    if conn.path().is_none_or(str::is_empty) {
        return Err(XqliteError::CannotOpenDatabase {
            path: path.to_string(),
            code: ffi::SQLITE_CANTOPEN,
            message: format!("no database file at {path:?}"),
        });
    }
    Ok(conn)
}

fn run(
    backup: &Backup<'_, '_>,
    pages: c_int,
    tokens: &[Arc<AtomicBool>],
    mut on_step: impl FnMut(Option<(c_int, c_int)>, Atom),
) -> Result<(), XqliteError> {
    let mut counts = None;
    let code = loop {
        let step = match backup.step(pages) {
            Err(rusqlite::Error::SqliteFailure(error, _))
                if matches!(
                    error.extended_code.get() & 0xFF,
                    ffi::SQLITE_BUSY | ffi::SQLITE_LOCKED
                ) =>
            {
                break error.extended_code.get();
            }
            step => step?,
        };
        if matches!(step, StepResult::Done | StepResult::More) {
            let progress = backup.progress();
            counts = Some((progress.remaining, progress.pagecount));
            on_step(counts, atoms::copied());
        }
        match step {
            StepResult::Done => return Ok(()),
            StepResult::More => cancel_if_signalled(tokens)?,
            StepResult::Busy => break ffi::SQLITE_BUSY,
            _locked => break ffi::SQLITE_LOCKED,
        }
    };
    on_step(counts, atoms::busy());
    Err(rejected_step(code))
}

/// The error for a step SQLite rejected with `code`, carrying SQLite's text
/// for the code.
fn rejected_step(code: c_int) -> XqliteError {
    // SAFETY: sqlite3_errstr reads no connection; it answers a pointer to a
    // static string, "unknown error" for a code SQLite has no text for.
    let text = unsafe { ffi::sqlite3_errstr(code) };
    let message = (!text.is_null()).then(|| {
        // SAFETY: a non-NULL answer points to a static NUL-terminated string.
        unsafe { std::ffi::CStr::from_ptr(text) }
            .to_string_lossy()
            .into_owned()
    });
    XqliteError::from(rusqlite::Error::SqliteFailure(
        ffi::Error::new(code),
        message,
    ))
}

#[cfg(test)]
mod tests {
    use rusqlite::config::DbConfig::SQLITE_DBCONFIG_STMT_SCANSTATUS;

    #[test]
    fn a_file_opened_for_a_copy_collects_no_statistics() {
        let name = format!("xqlite_copy_statistics_{}.db", std::process::id());
        let path = std::env::temp_dir().join(name);
        let path = path.to_str().expect("a UTF-8 path");
        let held = super::Connection::open_in_memory().expect("an open connection");
        let conn = super::open_file(&held, path, super::OpenFlags::default());
        let conn = conn.expect("an open file");
        let collecting = conn.db_config(SQLITE_DBCONFIG_STMT_SCANSTATUS);
        drop(conn);
        std::fs::remove_file(path).expect("a removed file");
        assert_eq!(collecting, Ok(false));
    }
}
