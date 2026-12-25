use super::refused_stack;
use crate::error::XqliteError;
pub(super) use corosensei::stack::DefaultStack as Stack;
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::thread;

pub(super) fn call_on_stack<R>(
    stack: &mut Stack,
    call: impl FnOnce() -> R,
) -> thread::Result<R> {
    corosensei::on_stack(stack, || catch_unwind(AssertUnwindSafe(call)))
}

pub(super) fn map_stack(byte_size: usize) -> Result<Stack, XqliteError> {
    Stack::new(byte_size).map_err(|error| refused_stack(byte_size, error))
}
