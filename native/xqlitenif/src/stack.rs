//! SQLite compiles SQL by recursion. The deepest SQL found within an open's limits takes
//! 69 MB of stack, and a dirty I/O thread has 320 KB: each thread keeps a large one for it.

use crate::error::XqliteError;
use std::cell::Cell;
use std::ffi::c_void;
use std::io::Error;
use std::panic::{AssertUnwindSafe, catch_unwind, resume_unwind};

const STACK_BYTES: usize = 256 * 1024 * 1024;

struct Stack {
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

enum Kept {
    Unmapped,
    Free(Stack),
    Carrying,
}

thread_local! {
    static KEPT: Cell<Kept> = const { Cell::new(Kept::Unmapped) };
}

pub(crate) fn on_large_stack<R>(call: impl FnOnce() -> R) -> Result<R, XqliteError> {
    let stack = match KEPT.replace(Kept::Carrying) {
        Kept::Carrying => return Ok(call()),
        Kept::Free(stack) => stack,
        Kept::Unmapped => map_stack(STACK_BYTES).inspect_err(|_| KEPT.set(Kept::Unmapped))?,
    };
    // SAFETY: `map_stack` made whole writable pages of the `size` bytes above `base`, `Carrying`
    // keeps this thread's other calls off them, and `catch_unwind` ends every panic there.
    let outcome = unsafe {
        psm::on_stack(stack.base.cast(), stack.size, || {
            catch_unwind(AssertUnwindSafe(call))
        })
    };
    KEPT.set(Kept::Free(stack));
    Ok(outcome.unwrap_or_else(|panic| resume_unwind(panic)))
}

fn map_stack(byte_size: usize) -> Result<Stack, XqliteError> {
    const GUARD_BYTES: usize = 1024 * 1024;
    let refused = || {
        let error = Error::last_os_error();
        XqliteError::CannotAllocateStack {
            byte_size,
            os_code: error.raw_os_error().unwrap_or_default(),
            message: error.to_string(),
        }
    };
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

#[cfg(test)]
mod tests {
    use super::*;
    use std::hint::black_box;
    use std::panic::catch_unwind;

    const LEVELS_OF_64_MB: u64 = 64 * 1024;

    /// Takes at least 1 KB of stack a level, and answers `levels` if every frame kept its own.
    #[inline(never)]
    fn descend(levels: u64) -> u64 {
        let frame = black_box([levels; 128]);
        match levels {
            0 => 0,
            _ => descend(levels - 1) + 1 + black_box(&frame)[127] - levels,
        }
    }

    fn address() -> usize {
        let here = 0_u8;
        std::ptr::from_ref(black_box(&here)).addr()
    }

    #[test]
    fn a_descent_past_the_threads_own_stack_answers_and_keeps_the_callers_values() {
        let descent = || {
            let [a, b, c, d, e, f] = black_box([1_u64, 2, 3, 4, 5, 6]);
            let [x, y] = black_box([0.1_f64, -2.5]);
            let mut text = String::from("before");
            let answer = on_large_stack(|| {
                text.push_str(" and after");
                (descend(LEVELS_OF_64_MB), a + f, x + y)
            });
            assert!(matches!(answer, Ok((LEVELS_OF_64_MB, 7, sum)) if sum == x + y));
            assert_eq!([a, b, c, d, e, f], [1, 2, 3, 4, 5, 6]);
            assert_eq!([x, y], [0.1, -2.5]);
            assert_eq!(text, "before and after");
        };
        let small = std::thread::Builder::new().stack_size(128 * 1024);
        let thread = small.spawn(descent).expect("a thread");
        assert!(thread.join().is_ok());
    }

    #[test]
    fn a_call_that_panics_unwinds_outside_and_leaves_the_stack_usable() {
        for _ in 0..100 {
            let panicked = catch_unwind(|| on_large_stack(|| panic!("no answer")).is_ok());
            let payload = panicked.expect_err("a panic");
            assert_eq!(payload.downcast_ref::<&str>(), Some(&"no answer"));
            let deep = on_large_stack(|| descend(LEVELS_OF_64_MB));
            assert!(matches!(deep, Ok(LEVELS_OF_64_MB)));
        }
    }

    #[test]
    fn a_call_inside_a_call_stays_on_the_one_kept_stack() {
        let both = on_large_stack(|| (address(), on_large_stack(address)));
        let Ok((outer, Ok(inner))) = both else {
            panic!("a call was refused its stack")
        };
        let Kept::Free(stack) = KEPT.replace(Kept::Unmapped) else {
            panic!("no stack was kept")
        };
        let kept = stack.base.addr()..stack.base.addr() + stack.size;
        assert!(kept.contains(&outer));
        assert!(kept.contains(&inner));
    }

    #[test]
    fn a_refused_mapping_answers_the_systems_code_and_the_next_call_has_its_stack() {
        const NO_SYSTEM_GRANTS: usize = 1 << 60;
        assert!(matches!(
            map_stack(NO_SYSTEM_GRANTS),
            Err(XqliteError::CannotAllocateStack {
                byte_size: NO_SYSTEM_GRANTS,
                os_code: libc::ENOMEM,
                message: _,
            })
        ));
        let deep = on_large_stack(|| descend(LEVELS_OF_64_MB));
        assert!(matches!(deep, Ok(LEVELS_OF_64_MB)));
    }
}
