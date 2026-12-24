//! Says that a note's server refused to delete it
//! (`NotesChanged::delete_refused`).

use conduit_protocol::{Event, NoticeLevel};
use gpui_kit::App;

use crate::l10n::ActiveL10n as _;
use crate::stores::Stores;
use crate::stores::connection::ConnectionEvent;

/// What the notice is about ([`ToastStore::add_line`]).
const ABOUT: &str = "note-delete-refused";

/// Says the phone's sentence, once for each refusal, in one notice that stays
/// until it is dismissed or another account is in charge.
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
        toasts.update(cx, |t, cx| {
            t.add_line(NoticeLevel::Warning, ABOUT, &said, cx)
        });
    })
    .detach();
    let toasts = stores.toasts.clone();
    let mut scope = None;
    cx.observe(&stores.accounts, move |accounts, cx| {
        let Some(now) = accounts.read(cx).known_scope() else {
            return;
        };
        if scope
            .replace(now.clone())
            .is_some_and(|before| before != now)
        {
            toasts.update(cx, |t, cx| t.dismiss_about(ABOUT, cx));
        }
    })
    .detach();
}

#[cfg(test)]
mod tests {
    use conduit_protocol::NotesChanged;
    use gpui_kit::TestAppContext;

    use super::*;
    use crate::stores::accounts::tests::{account, list};
    use crate::stores::rpc::fake::FakeDaemon;
    use crate::stores::toasts::MAX_TOASTS;

    /// However many there are, with titles alike, and whatever else is said
    /// meanwhile: nobody may be looking. Another account does not see them.
    #[gpui_kit::test]
    fn every_refused_delete_stays_said_until_the_account_changes(cx: &mut TestAppContext) {
        let scratch = crate::temp_dir_kept_for_test();
        let stores = cx.update(|cx| {
            cx.set_global(crate::l10n::L10n::new("en"));
            let stores = Stores::for_test(FakeDaemon::new().rpc(), &scratch, cx);
            install(&stores, cx);
            stores
        });
        let in_charge = |id: &str, cx: &mut TestAppContext| {
            stores.accounts.update(cx, |a, cx| {
                a.list = Some(list(vec![account(id, "Avery", true, true)]));
                cx.notify();
            });
            cx.run_until_parked();
        };
        in_charge("a", cx);
        let refused = [
            None,
            Some("Tide tables"),
            Some("Tide tables"),
            None,
            Some(""),
            Some("Bread starter"),
        ];
        for title in refused {
            stores.connection.update(cx, |_, cx| {
                cx.emit(ConnectionEvent::Daemon(Box::new(Event::NotesChanged(
                    NotesChanged {
                        note_id: None,
                        delete_refused: title.map(str::to_string),
                    },
                ))));
            });
        }
        cx.run_until_parked();
        stores.toasts.update(cx, |t, cx| {
            for n in 0..MAX_TOASTS {
                t.show(NoticeLevel::Info, format!("Other {n}"), cx);
            }
        });
        cx.executor()
            .advance_clock(std::time::Duration::from_secs(3600));
        in_charge("a", cx);
        let said = |cx: &mut TestAppContext| {
            stores.toasts.read_with(cx, |t, _| {
                (t.toasts.iter().map(|t| t.message.clone())).collect::<Vec<_>>()
            })
        };
        let l10n = crate::l10n::L10n::new("en");
        let untitled = l10n.untitled();
        let lines = ["Tide tables", "Tide tables", &untitled, "Bread starter"]
            .map(|title| l10n.note_delete_refused(title));
        assert_eq!(said(cx), [lines.join("\n")]);
        in_charge("b", cx);
        assert!(said(cx).is_empty());
    }
}
