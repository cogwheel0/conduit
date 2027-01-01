//! Switches whose press the daemon has not answered yet: each shows the side pressed last,
//! over every list that comes meanwhile. The daemon has the order of the presses, and the
//! last one's answer is the one that counts.

use std::collections::HashMap;

struct Press {
    number: u64,
    on: bool,
    /// The daemon's last word on it: of a list, or of a press before.
    said: bool,
}

#[derive(Default)]
pub struct Pressed {
    last: u64,
    out: HashMap<String, Press>,
    /// The newest press of each that was confirmed.
    confirmed: HashMap<String, u64>,
}

impl Pressed {
    /// `id`, which the list has on `said`, is turned to `on`. The number is for
    /// [`Self::answered`].
    pub fn press(&mut self, id: &str, on: bool, said: bool) -> u64 {
        self.last += 1;
        let said = self.out.get(id).map_or(said, |press| press.said);
        let number = self.last;
        self.out.insert(id.into(), Press { number, on, said });
        number
    }

    /// The side to show for `id`, which a list has on `said`.
    pub fn shown(&mut self, id: &str, said: bool) -> bool {
        self.out.get_mut(id).map_or(said, |press| {
            press.said = said;
            press.on
        })
    }

    /// The daemon answered press `number` of `id` with `said`. Refused after that, it is
    /// there, unless a newer press was confirmed before: this answer is only late.
    pub fn confirmed(&mut self, id: &str, number: u64, said: bool) {
        let newest = self.confirmed.entry(id.into()).or_default();
        if number < *newest {
            return;
        }
        *newest = number;
        if let Some(press) = self.out.get_mut(id) {
            press.said = said;
        }
    }

    /// The side pressed last for `id`, while that is not answered.
    pub fn pressed(&self, id: &str) -> Option<bool> {
        self.out.get(id).map(|press| press.on)
    }

    /// Press `number` of `id` was answered: the daemon's last word before that, or nothing
    /// where it was pressed once more since.
    pub fn answered(&mut self, id: &str, number: u64) -> Option<bool> {
        if self.out.get(id)?.number != number {
            return None;
        }
        self.out.remove(id).map(|press| press.said)
    }

    /// Nothing is asked any more. A number given before stays an old one.
    pub fn clear(&mut self) {
        self.out.clear();
    }
}
