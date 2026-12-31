//! Says that a note's server refused to delete it
//! (`NotesChanged::delete_refused`).

use std::cell::RefCell;
use std::rc::Rc;

use conduit_protocol::{AccountList, Event, NoticeLevel, PrimaryAccount};
use gpui_kit::App;

use crate::l10n::ActiveL10n as _;
use crate::stores::Stores;
use crate::stores::connection::ConnectionEvent;

/// What the notice is about ([`ToastStore::add_line`]).
const ABOUT: &str = "note-delete-refused";

/// Whose refusals the notice holds: the account in charge, as the daemon told
/// of it last (`accounts.changed`) or the list says, whichever came first.
#[derive(Default)]
struct Owner {
    account: Option<Option<String>>,
    /// The list as seen last: the account, and LibreChat's where that is in
    /// charge. What Open WebUI refused as LibreChat took over is told under it.
    listed: Option<(Option<String>, Option<Option<String>>)>,
}

impl Owner {
    /// Whether `account` is another one than before.
    fn told(&mut self, account: Option<String>) -> bool {
        (self.account.replace(account.clone())).is_some_and(|before| before != account)
    }

    /// The same of a list. One that says what the last did may be older than
    /// what the daemon told since.
    fn read(&mut self, list: &AccountList) -> bool {
        let now = (
            list.active_account_id.clone(),
            (list.primary == PrimaryAccount::LibreChat)
                .then(|| list.active_libre_chat_account_id.clone()),
        );
        if self.listed.as_ref() == Some(&now) {
            return false;
        }
        let before = self.listed.replace(now.clone());
        self.told(now.0) || before.is_some_and(|before| before.1 != now.1)
    }
}

/// Runs `clear` once what was said to the account in charge is no longer its
/// to read: another one is in charge, or the data is reset.
pub(crate) fn on_another_owner(stores: &Stores, clear: impl Fn(&mut App) + 'static, cx: &mut App) {
    let owner = Rc::new(RefCell::new(Owner::default()));
    let clear = Rc::new(clear);
    let (gone, whose) = (clear.clone(), owner.clone());
    cx.subscribe(&stores.connection, move |_, event, cx| {
        let another = match event {
            ConnectionEvent::LocalDataReset { .. } => true,
            ConnectionEvent::Daemon(event) => match event.as_ref() {
                Event::AccountsChanged(changed) => {
                    whose.borrow_mut().told(changed.active_account_id.clone())
                }
                _ => false,
            },
            _ => false,
        };
        if another {
            gone(cx);
        }
    })
    .detach();
    cx.observe(&stores.accounts, move |accounts, cx| {
        let another =
            (accounts.read(cx).list.as_ref()).is_some_and(|list| owner.borrow_mut().read(list));
        if another {
            clear(cx);
        }
    })
    .detach();
}

/// Says the phone's sentence, once for each refusal, in one notice that stays
/// until it is dismissed, another account is in charge or the data is reset.
pub fn install(stores: &Stores, cx: &mut App) {
    let toasts = stores.toasts.clone();
    on_another_owner(
        stores,
        move |cx| toasts.update(cx, |t, cx| t.dismiss_about(ABOUT, cx)),
        cx,
    );
    let toasts = stores.toasts.clone();
    cx.subscribe(&stores.connection, move |_, event, cx| {
        let ConnectionEvent::Daemon(event) = event else {
            return;
        };
        let Event::NotesChanged(changed) = event.as_ref() else {
            return;
        };
        let Some(title) = changed.delete_refused.as_deref() else {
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
}

#[cfg(test)]
mod tests {
    use conduit_components::announce::{AnnouncementLog, Priority};
    use conduit_protocol::{AccountsChanged, NotesChanged};
    use gpui_kit::TestAppContext;

    use super::*;
    use crate::stores::accounts::tests::{account, list};
    use crate::stores::rpc::fake::FakeDaemon;
    use crate::stores::toasts::MAX_TOASTS;

    struct Bench {
        stores: Stores,
    }

    impl Bench {
        fn new(cx: &mut TestAppContext) -> Self {
            let scratch = crate::temp_dir_kept_for_test();
            let stores = cx.update(|cx| {
                cx.set_global(crate::l10n::L10n::new("en"));
                AnnouncementLog::install(cx);
                let stores = Stores::for_test(FakeDaemon::new().rpc(), &scratch, cx);
                install(&stores, cx);
                stores
            });
            let bench = Self { stores };
            bench.list("a", cx);
            bench
        }

        /// The account list as read, with `id` in charge.
        fn list(&self, id: &str, cx: &mut TestAppContext) {
            self.stores.accounts.update(cx, |a, cx| {
                a.list = Some(list(vec![account(id, "Avery", true, true)]));
                cx.notify();
            });
            cx.run_until_parked();
        }

        fn emit(&self, event: ConnectionEvent, cx: &mut TestAppContext) {
            self.stores.connection.update(cx, |_, cx| cx.emit(event));
            cx.run_until_parked();
        }

        fn refuse(&self, title: Option<&str>, cx: &mut TestAppContext) {
            let changed = NotesChanged {
                note_id: None,
                delete_refused: title.map(str::to_string),
            };
            let event = Event::NotesChanged(changed);
            self.emit(ConnectionEvent::Daemon(Box::new(event)), cx);
        }

        fn said(&self, cx: &mut TestAppContext) -> Vec<String> {
            self.stores.toasts.read_with(cx, |t, _| {
                t.toasts.iter().map(|t| t.message.clone()).collect()
            })
        }
    }

    fn sentence(title: &str) -> String {
        crate::l10n::L10n::new("en").note_delete_refused(title)
    }

    /// However many there are, with titles alike, and whatever else is said
    /// meanwhile: nobody may be looking. The newest is on top, and VoiceOver
    /// hears each once.
    #[gpui_kit::test]
    fn every_refused_delete_stays_said(cx: &mut TestAppContext) {
        let bench = Bench::new(cx);
        for title in [
            None,
            Some("Tide tables"),
            Some("Tide tables"),
            None,
            Some(""),
            Some("Bread starter"),
        ] {
            bench.refuse(title, cx);
        }
        let untitled = crate::l10n::L10n::new("en").untitled();
        let mut lines = ["Tide tables", "Tide tables", &untitled, "Bread starter"].map(sentence);
        // The first interrupts VoiceOver, the others wait their turn.
        let urgent = cx.update(|cx| {
            let log = cx.global::<AnnouncementLog>();
            log.0
                .iter()
                .map(|a| a.priority == Priority::High)
                .collect::<Vec<_>>()
        });
        assert_eq!(urgent, [true, false, false, false]);
        let heard = cx.update(|cx| AnnouncementLog::texts(cx));
        assert_eq!(
            heard.iter().map(|t| t.to_string()).collect::<Vec<_>>(),
            lines
        );
        bench.stores.toasts.update(cx, |t, cx| {
            for n in 0..MAX_TOASTS {
                t.show(NoticeLevel::Info, format!("Other {n}"), cx);
            }
        });
        cx.executor()
            .advance_clock(std::time::Duration::from_secs(3600));
        bench.list("a", cx);
        lines.reverse();
        assert_eq!(bench.said(cx), [lines.join("\n")]);
    }

    /// The daemon changes the account before the list is read again: what it
    /// refuses then is the new account's, and only that is left.
    #[gpui_kit::test]
    fn a_refusal_is_said_to_its_own_account_only(cx: &mut TestAppContext) {
        let bench = Bench::new(cx);
        bench.refuse(Some("Tide tables"), cx);
        let changed = AccountsChanged {
            active_account_id: Some("b".into()),
            ..Default::default()
        };
        let event = Event::AccountsChanged(changed);
        bench.emit(ConnectionEvent::Daemon(Box::new(event)), cx);
        assert!(bench.said(cx).is_empty());
        bench.refuse(Some("Bread starter"), cx);
        // The list from before, and then the new one.
        bench.list("a", cx);
        bench.list("b", cx);
        assert_eq!(bench.said(cx), [sentence("Bread starter")]);
        bench.list("a", cx);
        assert!(bench.said(cx).is_empty());
    }

    /// One told while LibreChat is in charge goes with the LibreChat account in use,
    /// as one of Open WebUI's goes when LibreChat takes over.
    #[gpui_kit::test]
    fn a_refusal_goes_with_librechats_account_too(cx: &mut TestAppContext) {
        let bench = Bench::new(cx);
        let libre_chat = |id: &str, cx: &mut TestAppContext| {
            bench.stores.accounts.update(cx, |a, cx| {
                let list = a.list.as_mut().expect("read");
                list.primary = PrimaryAccount::LibreChat;
                list.active_libre_chat_account_id = Some(id.into());
                cx.notify();
            });
            cx.run_until_parked();
        };
        bench.refuse(Some("Tide tables"), cx);
        libre_chat("quay", cx);
        assert!(bench.said(cx).is_empty(), "LibreChat took over");
        bench.refuse(Some("Bread starter"), cx);
        libre_chat("quay", cx);
        assert_eq!(bench.said(cx), [sentence("Bread starter")]);
        libre_chat("mill", cx);
        assert!(bench.said(cx).is_empty(), "another LibreChat account");
    }

    #[gpui_kit::test]
    fn a_data_reset_takes_the_titles_away(cx: &mut TestAppContext) {
        let bench = Bench::new(cx);
        bench.refuse(Some("Tide tables"), cx);
        let moved_to = std::path::PathBuf::from("old-data");
        bench.emit(ConnectionEvent::LocalDataReset { moved_to }, cx);
        assert!(bench.said(cx).is_empty());
    }
}
