//! The app's keys as they go down and up, for the key that holds ([`super`]): told
//! of by the system's events alone, before the windows have them.
//!
//! What is heard of a hold is told a moment later, as the event's own action may come
//! first and begin the next one. So it names its hold, by the hold's number.

use std::cell::RefCell;

const ESCAPE: u16 = 53;
pub const SPACE: u16 = 49;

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

/// What is heard of the hold with this number.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Said {
    /// Its key, or one it was pressed with, is up.
    Up(u64),
    /// Esc throws it away.
    Escape(u64),
    /// The Mac goes to sleep.
    Sleep(u64),
}

/// What becomes of an event.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Heard {
    /// The windows get it.
    pub goes_on: bool,
    pub says: Option<Said>,
}

/// The key that an event being handled now is of.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Pressed {
    Down(u16),
    /// It is held down already.
    Repeat(u16),
}

/// The key that began a hold.
struct Holds {
    key: u16,
    /// The modifier keys it needs, until one is up.
    needs: usize,
    number: u64,
}

#[derive(Default)]
pub struct Keys {
    /// The key that went down last, with what, and when.
    last: Option<(u16, usize, f64)>,
    /// Until it is up: what it repeats goes no further, whatever ended the hold.
    holds: Option<Holds>,
    /// The hold under way, by a key or a button.
    held: Option<u64>,
    /// Esc threw a hold away and is down still: what it repeats isn't for the windows.
    escaped: bool,
}

impl Keys {
    pub fn hear(&mut self, event: KeyEvent) -> Heard {
        let passes = |says| Heard {
            goes_on: true,
            says,
        };
        match event {
            KeyEvent::Down {
                key: ESCAPE,
                repeat,
                ..
            } => {
                self.escaped = self.held.is_some() || (self.escaped && repeat);
                Heard {
                    goes_on: !self.escaped,
                    says: self.held.map(Said::Escape),
                }
            }
            KeyEvent::Down {
                key, repeat: true, ..
            } => Heard {
                goes_on: self.holds.as_ref().is_none_or(|h| h.key != key),
                says: None,
            },
            KeyEvent::Down { key, with, at, .. } => {
                self.last = Some((key, with, at));
                // Down anew: its letting go went to another app.
                passes(self.is_up(key))
            }
            KeyEvent::Up { key } => {
                self.escaped &= key != ESCAPE;
                passes(self.is_up(key))
            }
            KeyEvent::Modifiers(with) => match &mut self.holds {
                Some(h) if with & h.needs != h.needs => {
                    h.needs = 0;
                    passes(Some(Said::Up(h.number)))
                }
                _ => passes(None),
            },
        }
    }

    fn is_up(&mut self, key: u16) -> Option<Said> {
        let held = self.holds.take_if(|h| h.key == key);
        held.map(|h| Said::Up(h.number))
    }

    /// Hold `number` begins, by `key` or by a button.
    pub fn begins(&mut self, key: Option<u16>, number: u64) {
        self.held = Some(number);
        if let Some(key) = key {
            let with = self.last.filter(|(last, ..)| *last == key);
            self.holds = Some(Holds {
                key,
                needs: with.map_or(0, |(_, with, _)| with),
                number,
            });
        }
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

thread_local! {
    static KEYS: RefCell<Keys> = RefCell::default();
}

/// Notes an event on its way to the app.
pub fn hear(event: KeyEvent) -> Heard {
    KEYS.with(|k| k.borrow_mut().hear(event))
}

/// See [`Keys::begins`].
pub fn begins(key: Option<u16>, number: u64) {
    KEYS.with(|k| k.borrow_mut().begins(key, number));
}

/// See [`Keys::handled`].
pub fn handled(event: KeyEvent) -> Option<Pressed> {
    KEYS.with(|k| k.borrow().handled(event))
}

/// The hold under way is over.
pub fn is_over() {
    KEYS.with(|k| k.borrow_mut().held = None);
}

/// The Mac goes to sleep: what that says of the hold under way.
pub fn sleeps() -> Option<Said> {
    KEYS.with(|k| k.borrow().held.map(Said::Sleep))
}

#[cfg(test)]
pub(super) fn reset() {
    KEYS.take();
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

    fn goes_on(goes_on: bool, up: Option<u64>) -> Heard {
        let says = up.map(Said::Up);
        Heard { goes_on, says }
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
        keys.begins(Some(L), 1);
        assert_eq!(keys.hear(repeat(L)), goes_on(false, None));
        // Another key meanwhile, and its letting go.
        assert_eq!(keys.hear(down(H, KEYS, 2.)), goes_on(true, None));
        assert_eq!(keys.hear(KeyEvent::Up { key: H }), goes_on(true, None));
        assert_eq!(keys.hear(KeyEvent::Modifiers(KEYS)), goes_on(true, None));
        assert_eq!(keys.hear(KeyEvent::Modifiers(1)), goes_on(true, Some(1)));
        assert_eq!(keys.hear(KeyEvent::Modifiers(0)), goes_on(true, None));
        assert_eq!(keys.hear(repeat(L)), goes_on(false, None));
        assert_eq!(keys.hear(KeyEvent::Up { key: L }), goes_on(true, Some(1)));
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
        keys.begins(Some(L), 1);
        assert_eq!(keys.hear(down(L, KEYS, 5.)), goes_on(true, Some(1)));
    }
    /// Esc that threw a hold away repeats to nobody until it is up or down anew, and
    /// without a hold it is the windows'.
    #[test]
    fn escape_ends_a_hold_and_nothing_else() {
        let escaped = Heard {
            goes_on: false,
            says: Some(Said::Escape(2)),
        };
        for up in [true, false] {
            let mut keys = Keys::default();
            assert_eq!(keys.hear(down(ESCAPE, 0, 1.)), goes_on(true, None));
            assert_eq!(keys.hear(repeat(ESCAPE)), goes_on(true, None));
            keys.begins(None, 2);
            assert_eq!(keys.hear(down(ESCAPE, 0, 2.)), escaped);
            keys.held = None;
            assert_eq!(keys.hear(repeat(ESCAPE)), goes_on(false, None));
            assert_eq!(keys.hear(repeat(ESCAPE)), goes_on(false, None));
            if up {
                let up = KeyEvent::Up { key: ESCAPE };
                assert_eq!(keys.hear(up), goes_on(true, None));
            } else {
                assert_eq!(keys.hear(down(ESCAPE, 0, 3.)), goes_on(true, None));
            }
            assert_eq!(keys.hear(repeat(ESCAPE)), goes_on(true, None));
        }
    }
}
