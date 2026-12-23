//! Says that a note's server refused to delete it
//! (`NotesChanged::delete_refused`).

use conduit_protocol::{Event, NoticeLevel};
use gpui_kit::App;

use crate::l10n::ActiveL10n as _;
use crate::stores::Stores;
use crate::stores::connection::ConnectionEvent;

/// Shows the phone's sentence as a toast, once for each refusal.
pub fn install(stores: &Stores, cx: &mut App) {
    let toasts = stores.toasts.clone();
    cx.subscribe(&stores.connection, move |_, event, cx| {
        let ConnectionEvent::Daemon(event) = event else {
            return;
        };
        let Event::NotesChanged(changed) = event.as_ref() else {
            return;
        };
        let Some(title) = &changed.delete_refused else {
            return;
        };
        let l10n = cx.l10n();
        let said = if title.is_empty() {
            l10n.note_delete_refused(&l10n.untitled())
        } else {
            l10n.note_delete_refused(title)
        };
        toasts.update(cx, |t, cx| t.show(NoticeLevel::Warning, said, cx));
    })
    .detach();
}

#[cfg(test)]
mod tests {
    use crate::stores::rpc::fake::FakeDaemon;
    use conduit_protocol::NotesChanged;
    use gpui_kit::TestAppContext;

    use super::*;

    #[gpui_kit::test]
    fn a_refused_delete_is_said_once_and_other_changes_are_not(cx: &mut TestAppContext) {
        let scratch = crate::temp_dir_kept_for_test();
        let stores = cx.update(|cx| {
            cx.set_global(crate::l10n::L10n::new("en"));
            let stores = Stores::for_test(FakeDaemon::new().rpc(), &scratch, cx);
            install(&stores, cx);
            stores
        });
        for refused in [None, Some("Tide tables"), None, Some("")] {
            stores.connection.update(cx, |_, cx| {
                cx.emit(ConnectionEvent::Daemon(Box::new(Event::NotesChanged(
                    NotesChanged {
                        note_id: None,
                        delete_refused: refused.map(str::to_string),
                    },
                ))));
            });
        }
        cx.run_until_parked();
        let said = stores.toasts.read_with(cx, |t, _| {
            t.toasts
                .iter()
                .map(|t| (t.level, t.message.clone()))
                .collect::<Vec<_>>()
        });
        let refused = |title: &str| {
            let said = format!(
                "Conduit couldn't delete \u{201c}{title}\u{201d}. Only people who can edit the note can delete it."
            );
            (NoticeLevel::Warning, said)
        };
        assert_eq!(said, [refused("Tide tables"), refused("Untitled")]);
    }
}
