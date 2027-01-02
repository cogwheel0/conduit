//! What WinSparkle's thread waits for before it starts an installer, which closes the app:
//! the saves first, and then, if anything unsaved would go, the person.

use std::sync::mpsc::{Receiver, RecvTimeoutError};
use std::time::Duration;

/// What the app says to "may the installer close it?".
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum MayClose {
    /// The person is asked: the answer takes as long as they do.
    Asks,
    Is(bool),
}

/// Waits for the app's answer: no longer than `wait`, but for the person. No, when the app
/// has gone.
pub fn may_close(said: &Receiver<MayClose>, wait: Duration) -> bool {
    let mut answer = said.recv_timeout(wait);
    while answer == Ok(MayClose::Asks) {
        answer = said.recv().map_err(|_| RecvTimeoutError::Disconnected);
    }
    answer == Ok(MayClose::Is(true))
}

#[cfg(test)]
mod tests {
    use std::sync::mpsc::sync_channel;

    use super::*;
    use MayClose::{Asks, Is};

    /// It waits past its time only while the person is asked, and never for an app that
    /// has gone.
    #[test]
    fn the_installer_waits_for_the_person_alone() {
        for (said, may) in [
            (vec![Is(true)], true),
            (vec![Is(false)], false),
            (vec![Asks, Is(true)], true),
            (vec![Asks, Is(false)], false),
            (vec![Asks], false),
            (vec![], false),
        ] {
            let (answer, answered) = sync_channel(2);
            for what in &said {
                answer.send(*what).expect("room for two");
            }
            drop(answer);
            assert_eq!(may_close(&answered, Duration::ZERO), may, "{said:?}");
        }
        // No word in time.
        let (_answer, answered) = sync_channel::<MayClose>(2);
        assert!(!may_close(&answered, Duration::ZERO));
    }
}
