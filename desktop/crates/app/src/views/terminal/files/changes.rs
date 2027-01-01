//! Rename, Delete and New Folder: shown in the folder at once, over every list that
//! comes meanwhile, and as they were where the terminal refuses.

use super::*;

/// A change the terminal has not answered yet: the entry at `from` goes, `to` comes.
pub(super) struct Change {
    id: u64,
    folder: String,
    from: Option<String>,
    to: Option<TerminalEntry>,
    /// The name it gives is not free after all: what was to go from there stayed.
    off: bool,
}

impl Change {
    fn apply(&self, entries: &mut Vec<TerminalEntry>) {
        let before = entries.len();
        entries.retain(|e| Some(&e.path) != self.from.as_ref());
        let Some(to) = &self.to else { return };
        let gone = self.from.is_some() && entries.len() == before;
        if gone || entries.iter().any(|e| e.path == to.path) {
            return;
        }
        // The daemon's order: folders first, then by name.
        let key = |e: &TerminalEntry| (!e.directory, e.name.to_lowercase());
        let at = entries.partition_point(|e| key(e) <= key(to));
        entries.insert(at, to.clone());
    }
}

impl FilesView {
    /// Shows `listed` with the changes on their way.
    pub(super) fn show_listed(&mut self) {
        self.entries = self.listed.clone();
        for change in self.changes.iter().filter(|c| c.folder == self.path) {
            change.apply(&mut self.entries);
        }
    }

    /// Another terminal is shown, or none: what the last one was asked for is none of
    /// its files, and nothing waits for it.
    pub(super) fn forget_changes(&mut self) {
        self.changes.clear();
        self.last_change = None;
    }

    /// Whether the entry at `path` is only on its way: it can't be opened or changed.
    pub(super) fn is_coming(&self, path: &str) -> bool {
        let to = |c: &Change| c.to.as_ref().is_some_and(|to| to.path == path);
        self.changes.iter().any(to)
    }

    /// The change that `op` makes here; none where the name it gives is taken, which
    /// is the terminal's to refuse.
    fn change_of(&self, op: TerminalFileOp, path: &str, to: Option<&str>) -> Option<Change> {
        let entry = |path: &str| {
            let mut entries = self.entries.iter();
            entries.find(|e| e.path.trim_end_matches('/') == path)
        };
        let named = |path: &str| last_of(path).to_string();
        let (from, to) = match op {
            TerminalFileOp::Delete => (Some(entry(path)?), None),
            TerminalFileOp::Mkdir => {
                let folder = TerminalEntry {
                    name: named(path),
                    path: as_dir(path),
                    directory: true,
                    size: None,
                    modified_at_ms: None,
                };
                (None, Some(folder))
            }
            TerminalFileOp::Move => {
                let (from, to) = (entry(path)?, to?);
                let mut renamed = from.clone();
                renamed.name = named(to);
                renamed.path = match from.directory {
                    true => as_dir(to),
                    false => to.to_string(),
                };
                (Some(from), Some(renamed))
            }
            TerminalFileOp::Unknown => return None,
        };
        if (to.as_ref()).is_some_and(|to| entry(to.path.trim_end_matches('/')).is_some()) {
            return None;
        }
        Some(Change {
            id: self.changed,
            folder: self.path.clone(),
            from: from.map(|e| e.path.clone()),
            to,
            off: false,
        })
    }

    pub(super) fn file_action(
        &mut self,
        op: TerminalFileOp,
        path: String,
        destination: Option<String>,
        failed: String,
        cx: &mut Context<Self>,
    ) {
        let Some(handle) = self.handle.clone() else {
            return;
        };
        self.changed += 1;
        let id = self.changed;
        let change = self.change_of(op, &path, destination.as_deref());
        self.changes.extend(change);
        self.show_listed();
        let rpc = self.stores.connection.read(cx).rpc();
        let began = InSession::now(&self.stores.accounts, cx);
        // One after the other: a name may be free only once the last one is done.
        let (done, turn) = futures::channel::oneshot::channel::<()>();
        let before = self.last_change.replace(turn);
        cx.notify();
        self._tasks.push(cx.spawn(async move |this, cx| {
            if let Some(before) = before {
                let _ = before.await;
            }
            let goes = this.update(cx, |f, cx| {
                let on = began.lasts(cx) && !f.changes.iter().any(|c| c.id == id && c.off);
                (f.handle.as_ref() == Some(&handle)).then_some(on)
            });
            let result = match goes {
                // Another terminal is shown: this one wasn't asked, and nothing failed.
                Ok(None) => {
                    let _ = done.send(());
                    return;
                }
                Ok(Some(true)) => {
                    let action = TerminalFileAction {
                        handle,
                        op,
                        path,
                        destination,
                    };
                    let call = rpc.call::<methods::TerminalFileAction>(&action);
                    call.await.map(|_| ()).map_err(Some)
                }
                _ => Err(None),
            };
            this.update(cx, |f, cx| {
                f.change_ended(id, result.is_ok());
                let failed = result.err().and_then(|e| {
                    if let Some(e) = &e {
                        log::warn!("terminal.fileAction: {}", e.code);
                    }
                    let over = e.is_some_and(|e| over(&began, &e, cx));
                    (!over && began.lasts(cx)).then_some(failed)
                });
                f.read_after(&began, failed, cx);
            })
            .ok();
            let _ = done.send(());
        }));
    }

    /// Change `id` was `made`, or not: what is shown is that of the last list.
    fn change_ended(&mut self, id: u64, made: bool) {
        let Some(at) = self.changes.iter().position(|c| c.id == id) else {
            return;
        };
        let change = self.changes.remove(at);
        if made {
            if change.folder == self.path {
                change.apply(&mut self.listed);
                self.emptied = self.listed.is_empty();
            }
        } else {
            for later in &mut self.changes {
                let to = later.to.as_ref().map(|to| to.path.trim_end_matches('/'));
                later.off |=
                    to.is_some() && to == change.from.as_deref().map(|p| p.trim_end_matches('/'));
            }
            let new = change.to.map(|to| to.path);
            if new.is_some() && self.selected == new {
                self.selected = change.from;
            }
        }
        self.show_listed();
    }
}
