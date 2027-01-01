//! When the next sync that nobody asked for is due. Only times: what happens is told to it, and it starts nothing.

use std::time::{Duration, Instant};

/// After the last change here, so that a series of them goes as one.
const QUIET: Duration = Duration::from_secs(15);
/// After the first change that is not published, when they do not stop: a place is stored all the time while something plays.
const LONGEST: Duration = Duration::from_secs(5 * 60);
/// After another device published: its files arrive one by one.
const SETTLING: Duration = Duration::from_secs(5);
/// After a sync that did not bring everything. Doubled each time, up to `LONGEST_RETRY`.
const RETRY: Duration = Duration::from_secs(60);
const LONGEST_RETRY: Duration = Duration::from_secs(15 * 60);

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum End {
    Complete,
    /// Files are still on their way.
    Incomplete,
    Failed,
    /// The user stopped it, or the system took the time away.
    Stopped,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Event {
    /// The user changed something here, or what they asked for did.
    LibraryChanged,
    /// Another device published.
    FolderChanged,
    /// The app began, or a folder or another setting was chosen.
    Wanted,
    /// The user is back: what the last sync left is taken now, not when its turn comes.
    Returned,
    Began,
    Ended(End),
}

#[derive(Debug, Default)]
pub struct Schedule {
    first_change: Option<Instant>,
    last_change: Option<Instant>,
    requested: Option<Instant>,
    retry_at: Option<Instant>,
    retries: u32,
    /// The last sync was stopped, and what it left waits for the next reason.
    is_unfinished: bool,
    /// The sync that runs began with changes here, or the last one did not publish: it can have stored changes of the user together
    /// with its own.
    may_have_unpublished: bool,
}

impl Schedule {
    pub fn tell(&mut self, event: Event, now: Instant) {
        match event {
            Event::LibraryChanged => {
                self.first_change.get_or_insert(now);
                self.last_change = Some(now);
            }
            Event::FolderChanged => self.request(now + SETTLING),
            Event::Wanted => self.request(now),
            Event::Returned => {
                if self.is_unfinished || self.retry_at.is_some() {
                    self.retries = 0;
                    self.request(now);
                }
            }
            // It takes everything there is now.
            Event::Began => {
                let (may_have_unpublished, retries) = (self.has_unpublished(), self.retries);
                *self = Self { may_have_unpublished, retries, ..Self::default() };
            }
            Event::Ended(End::Complete) => (self.may_have_unpublished, self.retries) = (false, 0),
            Event::Ended(End::Stopped) => (self.may_have_unpublished, self.is_unfinished) = (true, true),
            Event::Ended(end) => {
                self.may_have_unpublished = end == End::Failed;
                self.retry_at = Some(now + LONGEST_RETRY.min(RETRY * (1 << self.retries.min(10))));
                self.retries += 1;
            }
        }
    }

    fn request(&mut self, time: Instant) {
        self.requested = Some(self.requested.map_or(time, |earlier| earlier.min(time)));
    }

    /// Whether something here may not be published.
    pub fn has_unpublished(&self) -> bool {
        self.first_change.is_some() || self.may_have_unpublished
    }

    /// None as long as there is no reason for a sync.
    pub fn due(&self) -> Option<Instant> {
        let changed = self.first_change.zip(self.last_change).map(|(first, last)| (last + QUIET).min(first + LONGEST));
        [self.requested, self.retry_at, changed].into_iter().flatten().min()
    }
}
