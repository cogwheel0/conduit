//! The sessions marked unread in this window, whose dot shows while they are open too.

use std::collections::HashSet;

/// What was marked here, newest last: the newest mark of a session that Hermes has not
/// answered stands, else the last one it kept.
#[derive(Default)]
pub(super) struct MarksHere {
    unread: HashSet<String>,
    out: Vec<(u64, String, bool)>,
    asked: u64,
}

impl MarksHere {
    pub fn shows(&self, id: &str) -> bool {
        let newest = self.out.iter().rev().find(|(_, of, _)| of == id);
        newest.map_or_else(|| self.unread.contains(id), |(_, _, unread)| *unread)
    }

    /// `id` is so, whatever is asked of Hermes.
    pub fn set(&mut self, id: &str, unread: bool) {
        self.out.retain(|(_, of, _)| of != id);
        if unread {
            self.unread.insert(id.to_string());
        } else {
            self.unread.remove(id);
        }
    }

    /// Hermes is asked to mark `id`: answers with the mark's number, for
    /// [`Self::ended`].
    pub fn ask(&mut self, id: &str, unread: bool) -> u64 {
        self.asked += 1;
        self.out.push((self.asked, id.to_string(), unread));
        self.asked
    }

    /// Hermes `kept` mark `number`, or refused it. One that something newer has settled
    /// changes nothing.
    pub fn ended(&mut self, number: u64, kept: bool) {
        let Some(at) = self.out.iter().position(|(n, _, _)| *n == number) else {
            return;
        };
        let (_, id, unread) = self.out.remove(at);
        if kept {
            self.out.retain(|(n, of, _)| *n > number || *of != id);
            if unread {
                self.unread.insert(id);
            } else {
                self.unread.remove(&id);
            }
        }
    }

    /// Hermes is asked to mark every session read, as [`Self::ask`] does for one:
    /// those marked here, each with its mark's number.
    pub fn ask_all_read(&mut self) -> Vec<(String, u64)> {
        let mut ids = self.unread.clone();
        ids.extend(self.out.iter().map(|(_, id, _)| id.clone()));
        ids.into_iter()
            .map(|id| {
                let number = self.ask(&id, false);
                (id, number)
            })
            .collect()
    }

    /// Nothing is marked here any more; the numbers go on.
    pub fn clear(&mut self) {
        self.unread.clear();
        self.out.clear();
    }
}
