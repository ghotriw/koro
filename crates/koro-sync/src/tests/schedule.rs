//! `SyncScheduleTests` of koro-swift.

use std::time::{Duration, Instant};

use crate::{End, Event, Schedule};

fn seconds(count: u64) -> Duration {
    Duration::from_secs(count)
}

#[test]
fn changes_go_together_once_they_stop_and_are_not_put_off_for_ever() {
    let (mut schedule, start) = (Schedule::default(), Instant::now());
    assert_eq!(schedule.due(), None);
    schedule.tell(Event::LibraryChanged, start);
    schedule.tell(Event::LibraryChanged, start + seconds(10));
    assert_eq!(schedule.due(), Some(start + seconds(25)));
    // Places are stored all the time while something plays.
    for second in (20..400).step_by(10) {
        schedule.tell(Event::LibraryChanged, start + seconds(second));
    }
    assert_eq!(schedule.due(), Some(start + seconds(300)));
    schedule.tell(Event::Began, start + seconds(390));
    // Not published before the sync has ended.
    assert!(schedule.due().is_none() && schedule.has_unpublished());
    // A change made while the sync runs is not lost with it.
    schedule.tell(Event::LibraryChanged, start + seconds(400));
    schedule.tell(Event::Ended(End::Complete), start + seconds(401));
    assert_eq!(schedule.due(), Some(start + seconds(415)));
}

#[test]
fn a_sync_that_brought_not_everything_is_repeated_less_and_less_often() {
    let (mut schedule, start) = (Schedule::default(), Instant::now());
    for wait in [60, 120, 240, 480, 900, 900] {
        schedule.tell(Event::Began, start);
        schedule.tell(Event::Ended(End::Incomplete), start);
        assert_eq!(schedule.due(), Some(start + seconds(wait)));
    }
    schedule.tell(Event::Began, start);
    schedule.tell(Event::Ended(End::Complete), start);
    assert_eq!(schedule.due(), None);
    schedule.tell(Event::Began, start);
    schedule.tell(Event::Ended(End::Failed), start);
    assert_eq!(schedule.due(), Some(start + seconds(60)));
}

#[test]
fn a_stopped_sync_is_not_repeated_by_itself() {
    let (mut schedule, start) = (Schedule::default(), Instant::now());
    schedule.tell(Event::Began, start);
    schedule.tell(Event::Ended(End::Stopped), start);
    // It can have stored the user's changes with its own.
    assert!(schedule.due().is_none() && schedule.has_unpublished());
    schedule.tell(Event::FolderChanged, start);
    assert_eq!(schedule.due(), Some(start + seconds(5)));
}

#[test]
fn changes_of_a_sync_that_did_not_publish_are_not_forgotten() {
    for (end, due) in [(End::Failed, Some(seconds(60))), (End::Stopped, None)] {
        let (mut schedule, start) = (Schedule::default(), Instant::now());
        schedule.tell(Event::LibraryChanged, start);
        schedule.tell(Event::Began, start);
        schedule.tell(Event::Ended(end), start);
        // For leaving the app. By itself it only waits for its turn.
        assert!(schedule.has_unpublished());
        assert_eq!(schedule.due(), due.map(|due| start + due));
        schedule.tell(Event::Began, start);
        schedule.tell(Event::Ended(End::Incomplete), start);
        assert!(!schedule.has_unpublished());
    }
}

#[test]
fn returning_to_the_app_takes_what_the_last_sync_left_at_once() {
    let (mut schedule, start) = (Schedule::default(), Instant::now());
    schedule.tell(Event::Returned, start);
    assert_eq!(schedule.due(), None);
    for end in [End::Stopped, End::Incomplete, End::Incomplete, End::Failed] {
        schedule.tell(Event::Began, start);
        schedule.tell(Event::Ended(end), start);
    }
    assert_eq!(schedule.due(), Some(start + seconds(240)));
    schedule.tell(Event::Returned, start);
    assert_eq!(schedule.due(), Some(start));
    // And the waits start over.
    schedule.tell(Event::Began, start);
    schedule.tell(Event::Ended(End::Incomplete), start);
    assert_eq!(schedule.due(), Some(start + seconds(60)));
}
