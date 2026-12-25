use super::refused_stack;
use crate::error::XqliteError;
use std::ffi::c_void;
use std::io::Error;
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::thread;

pub(super) struct Stack {
    base: *mut c_void,
    size: usize,
    guard: usize,
}

impl Drop for Stack {
    fn drop(&mut self) {
        let mapping = self.base.wrapping_byte_sub(self.guard);
        // SAFETY: the mapping `map_stack` made; a stack that carries a call is never dropped.
        unsafe { libc::munmap(mapping, self.guard + self.size) };
    }
}

pub(super) fn call_on_stack<R>(
    stack: &mut Stack,
    call: impl FnOnce() -> R,
) -> thread::Result<R> {
    // SAFETY: `map_stack` made whole writable pages of the `size` bytes above `base`, `&mut`
    // keeps every other call off them, and `catch_unwind` ends every panic there.
    unsafe {
        psm::on_stack(stack.base.cast(), stack.size, || {
            catch_unwind(AssertUnwindSafe(call))
        })
    }
}

pub(super) fn map_stack(byte_size: usize) -> Result<Stack, XqliteError> {
    const GUARD_BYTES: usize = 1024 * 1024;
    let refused = || refused_stack(byte_size, Error::last_os_error());
    let flags = libc::MAP_PRIVATE | libc::MAP_ANONYMOUS | libc::MAP_NORESERVE;
    #[cfg(not(target_os = "macos"))]
    let flags = flags | libc::MAP_STACK;
    // SAFETY: sysconf reads no memory, and the system puts the mapping where nothing is.
    let (size, guard, mapping) = unsafe {
        let page = libc::sysconf(libc::_SC_PAGESIZE) as usize;
        let size = byte_size.next_multiple_of(page);
        let guard = GUARD_BYTES.next_multiple_of(page);
        let whole = guard.saturating_add(size);
        let mapping = libc::mmap(std::ptr::null_mut(), whole, libc::PROT_NONE, flags, -1, 0);
        (size, guard, mapping)
    };
    if mapping == libc::MAP_FAILED {
        return Err(refused());
    }
    let stack = Stack {
        base: mapping.wrapping_byte_add(guard),
        size,
        guard,
    };
    // SAFETY: the range lies inside the mapping above, which nothing uses yet.
    unsafe {
        if libc::mprotect(stack.base, size, libc::PROT_READ | libc::PROT_WRITE) != 0 {
            return Err(refused());
        }
        // Without this some kernels back the first touch with a page of 2 MB.
        #[cfg(target_os = "linux")]
        libc::madvise(stack.base, size, libc::MADV_NOHUGEPAGE);
    }
    Ok(stack)
}
