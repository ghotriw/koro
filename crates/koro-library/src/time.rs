//! Moments, and values that carry the moment they were set.

use std::time::{SystemTime, UNIX_EPOCH};

use rusqlite::types::{Assign, FromSql, FromSqlResult, ToSql, ValueRef};
use serde::{Deserialize, Serialize};

/// Milliseconds since 1970.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash, Default, Serialize, Deserialize)]
pub struct Time(pub i64);

impl Time {
    /// The date of a change made at `now` of something dated `stored`: later than that even when this clock is behind the
    /// one of the device that set it, so that the change is never ignored.
    pub(crate) fn after(now: Self, stored: Option<Self>) -> Self {
        stored.map_or(now, |stored| now.max(Self(stored.0.saturating_add(1))))
    }
}

/// Where a library takes the time from: the system, unless a test sets it. Every change takes it once, so all it dates
/// has one date.
#[derive(Default)]
pub(crate) struct Clock {
    #[cfg(test)]
    pub set: std::sync::Mutex<Option<Time>>,
}

impl Clock {
    pub fn now(&self) -> Time {
        #[cfg(test)]
        if let Some(time) = *self.set.lock().unwrap() {
            return time;
        }
        let since = SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default();
        Time(since.as_millis() as i64)
    }
}

impl ToSql for Time {
    fn to_sql(&self, to: Assign) -> rusqlite::Result<()> {
        self.0.to_sql(to)
    }
}

impl FromSql for Time {
    fn column_result(value: ValueRef<'_>) -> FromSqlResult<Self> {
        i64::column_result(value).map(Self)
    }
}

/// A value with a date of its own: between two devices the later one holds, whatever the versions of their records.
/// Without a date nobody ever set it.
#[derive(Debug, Clone, PartialEq, Default, Serialize, Deserialize)]
pub struct Dated<T> {
    pub value: T,
    pub at: Option<Time>,
}

impl<T> Dated<T> {
    pub fn new(value: T) -> Self {
        Self { value, at: None }
    }

    /// The user's change.
    pub fn set(&mut self, value: T, now: Time) {
        *self = Self { value, at: Some(Time::after(now, self.at)) };
    }
}

impl<T: PartialEq> Dated<T> {
    /// As `set`, but the value it has keeps its date.
    pub fn choose(&mut self, value: T, now: Time) {
        if value != self.value {
            self.set(value, now);
        }
    }
}
