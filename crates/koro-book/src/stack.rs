use std::ops::ControlFlow;
use std::panic::resume_unwind;
use std::sync::mpsc::channel;
use std::thread;

/// Enough for a recursion over the deepest document an import allows.
const NEEDED: usize = 8 << 20;

/// Runs `body` with room for a recursion over the deepest document an import allows. The threads of a phone's app can
/// have half a megabyte, which is not enough. Around many calls that do the same, it makes one stack for all of them.
///
/// Never call the app from `body`: Android takes a call from another stack than the thread's own for an overflow.
pub fn with_stack<T>(body: impl FnOnce() -> T) -> T {
    stacker::maybe_grow(NEEDED, NEEDED + (1 << 20), body)
}

/// Runs `body` on a thread with room for such a recursion. `progress` is called on the thread of this call, on its own
/// stack: it leads to the app.
pub(crate) fn on_deep_thread<T: Send>(
    body: impl FnOnce(&mut dyn FnMut(f64) -> ControlFlow<()>) -> T + Send,
    progress: &mut dyn FnMut(f64) -> ControlFlow<()>,
) -> std::io::Result<T> {
    let (share, shares) = channel();
    let (answer, answers) = channel();
    // It owns the channels: a panic in `progress` closes them, and the worker ends.
    thread::scope(move |scope| {
        let worker = thread::Builder::new().stack_size(NEEDED + (2 << 20)).spawn_scoped(scope, move || {
            // Without an answer the call has ended in a panic.
            body(&mut |done| share.send(done).ok().and_then(|()| answers.recv().ok()).unwrap_or(ControlFlow::Break(())))
        })?;
        // Until the worker ends, and with it the sender.
        for done in shares {
            let _ = answer.send(progress(done));
        }
        Ok(worker.join().unwrap_or_else(|panic| resume_unwind(panic)))
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn address() -> usize {
        let local = 0u8;
        std::hint::black_box(&raw const local) as usize
    }

    /// Android refuses a call from elsewhere, or not, as the addresses fall.
    #[test]
    fn progress_is_told_on_the_stack_of_the_caller() {
        let work = || {
            let (thread, stack) = (thread::current().id(), address());
            let mut told = vec![];
            let result = on_deep_thread(
                |progress| {
                    assert!(progress(0.25).is_continue());
                    progress(0.5).is_break()
                },
                &mut |share| {
                    assert_eq!(thread::current().id(), thread);
                    assert!(address().abs_diff(stack) < 256 << 10);
                    told.push(share);
                    if share < 0.5 { ControlFlow::Continue(()) } else { ControlFlow::Break(()) }
                },
            );
            assert!(result.unwrap() && told == [0.25, 0.5]);
        };
        thread::Builder::new().stack_size(512 << 10).spawn(work).unwrap().join().unwrap();
    }

    #[test]
    fn a_panic_on_either_side_ends_the_call() {
        let run = |inside: bool| {
            let body = move |progress: &mut dyn FnMut(f64) -> ControlFlow<()>| {
                assert!(!inside);
                let _ = progress(0.0);
            };
            std::panic::catch_unwind(|| on_deep_thread(body, &mut |_| panic!("in the app")))
        };
        assert!(run(true).is_err() && run(false).is_err());
    }
}
