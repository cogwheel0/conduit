//! Which folders are open is kept for the account (`folders.setExpanded`), for the next
//! start and its other devices, once somebody presses one. One opened on the way to a
//! chat is this window's alone.

use std::collections::HashMap;

use super::*;

/// The folders whose last press is on its way: what was sent, and what they are now.
pub(super) type KeptFolders = HashMap<String, (bool, bool)>;

impl ChatListStore {
    /// Whether a folder of the account beside `parent` is already called
    /// `name` (in any case, as Open WebUI compares), other than `except`.
    pub fn folder_name_taken(
        &self,
        name: &str,
        parent: Option<&str>,
        except: Option<&str>,
    ) -> bool {
        let lower = name.to_lowercase();
        self.list.iter().flat_map(|l| l.folders.iter()).any(|f| {
            Some(f.id.as_str()) != except
                && !f.shared
                && f.parent_id.as_deref() == parent
                && f.name.to_lowercase() == lower
        })
    }

    /// Folder `id` was opened or closed by hand. One call for each folder at a time: of
    /// the presses meanwhile, the last one is sent after it.
    pub(super) fn keep_folder(&mut self, id: &str, open: bool, cx: &mut Context<Self>) {
        if let Some((_, now)) = self.kept_folders.get_mut(id) {
            *now = open;
            return;
        }
        self.kept_folders.insert(id.into(), (open, open));
        let call = self
            .rpc
            .call::<methods::FoldersSetExpanded>(&SetFolderExpanded {
                id: id.into(),
                expanded: open,
            });
        let (id, account) = (id.to_string(), self.account);
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            // Only a view: a refusal is said to nobody, and the folder stays as it was
            // pressed. The daemon has every window read its list again (`chats.changed`).
            if let Err(error) = call.await {
                log::debug!("folders.setExpanded: {error}");
            }
            let _ = this.update(cx, |s, cx| {
                if s.account != account {
                    return;
                }
                if let Some((sent, now)) = s.kept_folders.remove(&id)
                    && sent != now
                {
                    s.keep_folder(&id, now, cx);
                }
            });
        })
        .detach();
    }
}
