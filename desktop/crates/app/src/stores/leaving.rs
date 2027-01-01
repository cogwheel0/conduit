//! Rows deleted here that the daemon has not answered for yet: left out of every list
//! that comes meanwhile, and back in their place where that is refused.

use std::collections::HashMap;

#[derive(Clone, Debug)]
pub struct Leaving<T> {
    out: HashMap<String, Option<T>>,
    /// How the rows stood, those on their way among them.
    order: Vec<String>,
}

impl<T> Default for Leaving<T> {
    fn default() -> Self {
        Self {
            out: HashMap::new(),
            order: vec![],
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
        if self.out.is_empty() {
            return 0;
        }
        let mut ids: Vec<String> = rows.iter().map(|r| id_of(r).to_string()).collect();
        for id in &self.order {
            if self.out.contains_key(id) && !ids.contains(id) {
                ids.insert(self.place(id, &ids), id.clone());
            }
        }
        self.order = ids;
        let before = rows.len();
        for row in std::mem::take(rows) {
            match self.out.get_mut(id_of(&row)) {
                Some(saved) => *saved = Some(row),
                None => rows.push(row),
            }
        }
        before - rows.len()
    }

    /// Where `id` belongs among `ids`: right after the nearest row before it that they
    /// have, else before the nearest after it.
    fn place(&self, id: &str, ids: &[String]) -> usize {
        let at = self.order.iter().position(|i| i == id);
        let (before, after) = self.order.split_at(at.unwrap_or(self.order.len()));
        let there = |id: &String| ids.iter().position(|i| i == id);
        (before.iter().rev().find_map(there).map(|at| at + 1))
            .or_else(|| after.iter().find_map(there))
            .unwrap_or(ids.len())
    }

    /// Row `id` as it comes back, while it is on its way: for what is known of it since.
    pub fn saved(&mut self, id: &str) -> Option<&mut T> {
        self.out.get_mut(id)?.as_mut()
    }

    /// `id` is deleted. Whether it was on its way.
    pub fn gone(&mut self, id: &str) -> bool {
        self.out.remove(id).is_some()
    }

    /// `id` is not deleted after all: back in `rows`. Whether it is there again.
    pub fn back(&mut self, id: &str, rows: &mut Vec<T>, id_of: impl Fn(&T) -> &str) -> bool {
        let Some(Some(row)) = self.out.remove(id) else {
            return false;
        };
        let ids: Vec<String> = rows.iter().map(|r| id_of(r).to_string()).collect();
        rows.insert(self.place(id, &ids), row);
        true
    }

    pub fn clear(&mut self) {
        self.out.clear();
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Rows deleted one after the other and refused stand as they did, in whichever order
    /// the refusals come, also after a read with another row on top.
    #[test]
    fn rows_refused_stand_as_they_did() {
        for (refused, read, after) in [
            (["a", "b"], None, "a b c"),
            (["b", "a"], None, "a b c"),
            (["a", "b"], Some("n a b c"), "n a b c"),
            (["b", "a"], Some("n a b"), "n a b"),
        ] {
            let rows = |ids: &str| ids.split(' ').map(String::from).collect::<Vec<_>>();
            let mut leaving = Leaving::default();
            let mut shown = rows("a b c");
            for row in ["a", "b"] {
                assert!(leaving.leave(row));
                leaving.hide(&mut shown, String::as_str);
            }
            assert_eq!(shown, ["c"]);
            if let Some(read) = read {
                shown = rows(read);
                leaving.hide(&mut shown, String::as_str);
            }
            for row in refused {
                assert!(leaving.back(row, &mut shown, String::as_str));
            }
            assert_eq!(shown.join(" "), after, "{refused:?} {read:?}");
        }
    }
}
