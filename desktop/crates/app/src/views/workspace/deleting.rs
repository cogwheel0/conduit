//! Deleting an item of a list.

use super::*;

impl WorkspacePane {
    /// Deletes `id`: gone at once, with the page it is open on, and back in its place
    /// where that is refused.
    pub(super) fn delete(&mut self, section: WorkspaceSection, id: String, cx: &mut Context<Self>) {
        let list = self.list(section);
        let row = list.items.iter().find(|i| i.id == id);
        let name = row.map_or_else(|| id.clone(), display_name);
        if !list.leaving.leave(&id) {
            return;
        }
        let from = list.asked();
        list.hide_leaving();
        if self
            .editors
            .get(&section)
            .is_some_and(|e| e.item_id(cx).as_deref() == Some(id.as_str()))
        {
            self.editors.remove(&section);
        }
        if self.selected.get(&section) == Some(&id) {
            self.selected.remove(&section);
        }
        cx.notify();
        let call = self.rpc.call::<methods::WorkspaceDelete>(&WorkspaceRef {
            kind: kind_of(section),
            id: id.clone(),
        });
        let account = active_account(&self.stores, cx);
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            let result = call.await;
            let _ = this.update(cx, |s, cx| match result {
                // Another account's lists now: nothing of this one's.
                _ if active_account(&s.stores, cx) != account => {}
                Ok(_) => {
                    s.list(section).leaving.gone(&id);
                    s.load(section, false, cx);
                }
                Err(e) => {
                    log::warn!("workspace.delete: {e}");
                    let list = s.list(section);
                    if list.asked() == from {
                        let back = list.leaving.back(&id, &mut list.items, |i| &i.id);
                        list.total += back as i64;
                    } else {
                        // Another search or filter by now, which may not have it.
                        list.leaving.gone(&id);
                        s.load(section, false, cx);
                    }
                    let text = cx.l10n().delete_refused(&name);
                    s.toast(NoticeLevel::Error, text, cx);
                    cx.notify();
                }
            });
        })
        .detach();
    }
}
