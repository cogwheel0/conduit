//! The app's keys as they go down and up, for the key that holds ([`super`]): told
//! of by the system's events alone, before the windows have them.

/// What the system says of a key.
#[derive(Clone, Copy, Debug)]
pub enum KeyEvent {
    /// A key goes down `at` this time, `with` these modifier keys.
    Down {
        key: u16,
        with: usize,
        at: f64,
        repeat: bool,
    },
    Up {
        key: u16,
    },
    /// The modifier keys that are down now.
    Modifiers(usize),
}

/// What becomes of an event.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Heard {
    /// The windows get it.
    pub goes_on: bool,
    /// The key that holds, or one it was pressed with, is up.
    pub up: Option<u16>,
}

/// The key that an event being handled now is of.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Pressed {
    Down(u16),
    /// It is held down already.
    Repeat(u16),
}

#[derive(Default)]
pub struct Keys {
    /// The key that went down last, with what, and when.
    last: Option<(u16, usize, f64)>,
    /// The key that began a hold, until it is up: what it repeats goes no further,
    /// whatever ended the hold. With the modifier keys it needs, until one is up.
    holds: Option<(u16, usize)>,
}

impl Keys {
    pub fn hear(&mut self, event: KeyEvent) -> Heard {
        let passes = |up| Heard { goes_on: true, up };
        match event {
            KeyEvent::Down {
                key, repeat: true, ..
            } => Heard {
                goes_on: self.holds.is_none_or(|(holds, _)| holds != key),
                up: None,
            },
            KeyEvent::Down { key, with, at, .. } => {
                self.last = Some((key, with, at));
                // Down anew: its letting go went to another app.
                let up = self.holds.take_if(|(holds, _)| *holds == key);
                passes(up.map(|_| key))
            }
            KeyEvent::Up { key } => {
                let up = self.holds.take_if(|(holds, _)| *holds == key);
                passes(up.map(|_| key))
            }
            KeyEvent::Modifiers(with) => match &mut self.holds {
                Some((key, needs)) if with & *needs != *needs => {
                    *needs = 0;
                    passes(Some(*key))
                }
                _ => passes(None),
            },
        }
    }

    /// `key` begins a hold.
    pub fn begins(&mut self, key: u16) {
        let with = self.last.filter(|(last, ..)| *last == key);
        self.holds = Some((key, with.map_or(0, |(_, with, _)| with)));
    }

    /// Which key `event`, the one being handled, is of, if it came by here: one that
    /// a menu took for itself didn't.
    pub fn handled(&self, event: KeyEvent) -> Option<Pressed> {
        match event {
            KeyEvent::Down {
                key, repeat: true, ..
            } => Some(Pressed::Repeat(key)),
            KeyEvent::Down { key, at, .. } => self
                .last
                .is_some_and(|(last, _, when)| last == key && when == at)
                .then_some(Pressed::Down(key)),
            _ => None,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const L: u16 = 37;
    const H: u16 = 4;
    const KEYS: usize = 0b11;

    fn down(key: u16, with: usize, at: f64) -> KeyEvent {
        KeyEvent::Down {
            key,
            with,
            at,
            repeat: false,
        }
    }

    fn repeat(key: u16) -> KeyEvent {
        KeyEvent::Down {
            key,
            with: KEYS,
            at: 9.,
            repeat: true,
        }
    }

    fn goes_on(goes_on: bool, up: Option<u16>) -> Heard {
        Heard { goes_on, up }
    }

    /// Its repeats reach no window until it is up, also once it was let go of by a
    /// modifier key, which is told once.
    #[test]
    fn a_key_that_holds_repeats_to_nobody() {
        let mut keys = Keys::default();
        keys.hear(down(L, KEYS, 1.));
        assert_eq!(
            keys.hear(repeat(L)),
            goes_on(true, None),
            "it holds nothing"
        );
        keys.begins(L);
        assert_eq!(keys.hear(repeat(L)), goes_on(false, None));
        // Another key meanwhile, and its letting go.
        assert_eq!(keys.hear(down(H, KEYS, 2.)), goes_on(true, None));
        assert_eq!(keys.hear(KeyEvent::Up { key: H }), goes_on(true, None));
        assert_eq!(keys.hear(KeyEvent::Modifiers(KEYS)), goes_on(true, None));
        assert_eq!(keys.hear(KeyEvent::Modifiers(1)), goes_on(true, Some(L)));
        assert_eq!(keys.hear(KeyEvent::Modifiers(0)), goes_on(true, None));
        assert_eq!(keys.hear(repeat(L)), goes_on(false, None));
        assert_eq!(keys.hear(KeyEvent::Up { key: L }), goes_on(true, Some(L)));
        assert_eq!(keys.hear(repeat(L)), goes_on(true, None));
    }

    /// Keys that hold nothing repeat as ever, a modifier key let go before them or not.
    #[test]
    fn another_key_repeats_as_ever() {
        let mut keys = Keys::default();
        keys.hear(down(H, KEYS, 1.));
        assert_eq!(keys.hear(KeyEvent::Modifiers(0)), goes_on(true, None));
        assert_eq!(keys.hear(repeat(H)), goes_on(true, None));
    }

    /// Only a key whose own event is handled now: not one whose letting go went to
    /// another app, nor one that a menu took.
    #[test]
    fn a_key_is_pressed_only_while_its_event_is_handled() {
        let mut keys = Keys::default();
        keys.hear(down(H, 1, 1.));
        let clicked = KeyEvent::Modifiers(0);
        assert_eq!(keys.handled(clicked), None);
        assert_eq!(keys.handled(down(36, 0, 2.)), None, "Return in a menu");
        keys.hear(down(L, KEYS, 3.));
        assert_eq!(keys.handled(down(L, KEYS, 3.)), Some(Pressed::Down(L)));
        assert_eq!(keys.handled(repeat(L)), Some(Pressed::Repeat(L)));
        // Down anew with its letting go lost: that is told.
        keys.begins(L);
        assert_eq!(keys.hear(down(L, KEYS, 5.)), goes_on(true, Some(L)));
    }
}
