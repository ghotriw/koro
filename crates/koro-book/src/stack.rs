/// Runs `body` with room for a recursion over the deepest document an import allows. The threads of a phone's app can
/// have half a megabyte, which is not enough.
pub(crate) fn with_stack<T>(body: impl FnOnce() -> T) -> T {
    const NEEDED: usize = 8 << 20;
    stacker::maybe_grow(NEEDED, NEEDED + (1 << 20), body)
}
