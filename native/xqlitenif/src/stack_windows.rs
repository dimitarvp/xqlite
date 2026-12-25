use crate::error::XqliteError;

pub(crate) fn on_large_stack<R>(call: impl FnOnce() -> R) -> Result<R, XqliteError> {
    Ok(call())
}
