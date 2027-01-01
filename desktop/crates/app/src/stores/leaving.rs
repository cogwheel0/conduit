//! Rows deleted here that the daemon has not answered for yet: left out of every list
//! that comes meanwhile, and back in their place where that is refused.

use std::collections::HashMap;

#[derive(Clone, Debug)]
pub struct Leaving<T> {
    out: HashMap<String, Option<(usize, T)>>,
}

impl<T> Default for Leaving<T> {
    fn default() -> Self {
        Self {
            out: HashMap::new(),
        }
    }
}

impl<T> Leaving<T> {
    /// Row `id` is on its way, for [`Self::hide`]. False where it was already.
    pub fn leave(&mut self, id: &str) -> bool {
        let first = !self.out.contains_key(id);
        self.out.entry(id.to_string()).or_default();
        first
    }

    /// Takes what is on its way out of `rows`. How many that were.
    pub fn hide(&mut self, rows: &mut Vec<T>, id_of: impl Fn(&T) -> &str) -> usize {
        let before = rows.len();
        for (id, row) in &mut self.out {
            if let Some(at) = rows.iter().position(|r| id_of(r) == id) {
                *row = Some((at, rows.remove(at)));
            }
        }
        before - rows.len()
    }

    /// `id` is deleted.
    pub fn gone(&mut self, id: &str) {
        self.out.remove(id);
    }

    /// `id` is not deleted after all: back in `rows`. Whether it is there again.
    pub fn back(&mut self, id: &str, rows: &mut Vec<T>) -> bool {
        let Some(Some((at, row))) = self.out.remove(id) else {
            return false;
        };
        rows.insert(at.min(rows.len()), row);
        true
    }

    pub fn clear(&mut self) {
        self.out.clear();
    }
}
