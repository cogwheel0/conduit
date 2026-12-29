//! The folders that new chats can go in.

use super::ChatListStore;

impl ChatListStore {
    /// The folders new chats can go in, by id, each under the names of those
    /// above it.
    pub fn folders_for_new_chats(&self) -> Vec<(String, String)> {
        let folders = self.list.as_ref().map_or(&[][..], |l| &l.folders[..]);
        let mut found: Vec<_> = folders
            .iter()
            .filter(|folder| folder.can_write)
            .map(|folder| {
                let mut path = folder.name.clone();
                let mut above = folder.parent_id.as_deref();
                // No deeper than there are folders: two may name each other.
                for _ in folders {
                    let Some(parent) = above.and_then(|id| self.folder(id)) else {
                        break;
                    };
                    path = format!("{} / {path}", parent.name);
                    above = parent.parent_id.as_deref();
                }
                (folder.id.clone(), path)
            })
            .collect();
        found.sort_by_key(|(_, path)| path.to_lowercase());
        found
    }

    /// Whether the account has folders: it can make them, or sees some.
    pub fn has_folders(&self) -> bool {
        self.folders_enabled() || self.list.as_ref().is_some_and(|l| !l.folders.is_empty())
    }
}
