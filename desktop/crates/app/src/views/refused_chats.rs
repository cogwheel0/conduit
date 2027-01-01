//! Says what a server refused of chats (`chats.changeRefused`).

use std::cell::{Cell, RefCell};
use std::rc::Rc;
use std::time::Duration;

use conduit_protocol::{ChatChangeRefused, ChatRefusalKind, Event, NoticeLevel, events};
use gpui_kit::{App, Task};
use unicode_segmentation::UnicodeSegmentation as _;

use crate::l10n::{ActiveL10n as _, L10n};
use crate::stores::Stores;
use crate::stores::connection::ConnectionEvent;
use crate::views::notes::refused_delete::on_another_owner;

/// What the notice is about (`ToastStore::add_line`).
const ABOUT: &str = "chat-change-refused";

/// The first sync after an outage can bring many: those this close together
/// are said as one, as on the phone.
const TOGETHER: Duration = Duration::from_secs(2);

const TITLE_LENGTH: usize = 40;

/// What the "Saved" of a chat's settings is about: it is told before the server has
/// them, and goes when the server refuses them.
pub fn about_saved(chat_id: &str) -> String {
    format!("{SAVED}{chat_id}")
}

const SAVED: &str = "chat-saved:";

#[derive(Default)]
struct Waiting {
    refused: Vec<ChatChangeRefused>,
    say: Option<Task<()>>,
}

/// Says them in one notice that stays until it is dismissed, another account
/// is in charge or the data is reset.
pub fn install(stores: &Stores, cx: &mut App) {
    let waiting = Rc::new(RefCell::new(Waiting::default()));
    let (toasts, dropped) = (stores.toasts.clone(), waiting.clone());
    on_another_owner(
        stores,
        move |cx| {
            dropped.take();
            toasts.update(cx, |t, cx| t.dismiss_about(ABOUT, cx));
        },
        cx,
    );
    let (toasts, all) = (stores.toasts.clone(), stores.clone());
    cx.subscribe(&stores.connection, move |_, event, cx| {
        let ConnectionEvent::Daemon(event) = event else {
            return;
        };
        let Event::ChatsChangeRefused(refused) = event.as_ref() else {
            return;
        };
        take_saved_away(&all, refused, cx);
        let (toasts, together) = (toasts.clone(), waiting.clone());
        let say = cx.spawn(async move |cx| {
            cx.background_executor().timer(TOGETHER).await;
            cx.update(|cx| {
                let refused = std::mem::take(&mut together.borrow_mut().refused);
                let Some(said) = words(&refused, cx.l10n()) else {
                    return;
                };
                toasts.update(cx, |t, cx| {
                    t.add_line(NoticeLevel::Warning, ABOUT, &said, cx)
                });
            });
        });
        let mut waiting = waiting.borrow_mut();
        waiting.refused.push(refused.clone());
        waiting.say = Some(say);
    })
    .detach();
    // After the listener, as the daemon sends what waited when this arrives; and
    // only once it is known who is in charge: said before, it couldn't be taken
    // back from another account.
    let (connection, asked) = (stores.connection.clone(), Cell::new(false));
    cx.observe(&stores.accounts, move |accounts, cx| {
        if accounts.read(cx).list.is_some() && !asked.replace(true) {
            connection.update(cx, |c, _| {
                c.subscribe("refused-chats", &[events::CHATS_CHANGE_REFUSED], vec![])
            });
        }
    })
    .detach();
}

fn take_saved_away(stores: &Stores, refused: &ChatChangeRefused, cx: &mut App) {
    let Some(id) = refused.settings_of.as_deref() else {
        return;
    };
    // Saved under the id the chat had then, it may have another by now.
    let router = stores.router.read(cx);
    let now = router.resolve(id);
    let abouts = (stores.toasts.read(cx).toasts.iter()).filter_map(|t| t.about.clone());
    let gone: Vec<String> = abouts
        .filter(|a| (a.strip_prefix(SAVED)).is_some_and(|id| router.resolve(id) == now))
        .collect();
    stores.toasts.update(cx, |t, cx| {
        gone.iter().for_each(|about| t.dismiss_about(about, cx))
    });
}

/// Names the chat when it is only one. Two of the same title count as one:
/// the sentence is true of both.
fn words(refused: &[ChatChangeRefused], l10n: &L10n) -> Option<String> {
    let first = refused.first()?;
    if refused.iter().any(|r| r.title != first.title) {
        return Some(l10n.chat_changes_refused());
    }
    let title = short(&first.title, l10n);
    let all = |kind| refused.iter().all(|r| r.refusal == kind);
    Some(
        if refused.iter().any(|r| r.refusal == ChatRefusalKind::Gone) {
            l10n.chat_gone_from_server(&title)
        } else if all(ChatRefusalKind::Moved) {
            l10n.chat_move_refused(&title)
        } else if all(ChatRefusalKind::Deleted) {
            l10n.chat_delete_refused(&title)
        } else {
            l10n.chat_change_refused(&title)
        },
    )
}

fn short(title: &str, l10n: &L10n) -> String {
    let whole = title.trim();
    if whole.is_empty() {
        return l10n.new_chat();
    }
    if whole.graphemes(true).count() <= TITLE_LENGTH {
        return whole.to_string();
    }
    let cut: String = whole.graphemes(true).take(TITLE_LENGTH - 1).collect();
    format!("{}…", cut.trim_end())
}

#[cfg(test)]
mod tests {
    use conduit_protocol::AccountsChanged;
    use gpui_kit::TestAppContext;

    use super::*;
    use crate::shared_cases::{cases, same, str_at, verdict};
    use crate::stores::accounts::tests::{account, list};
    use crate::stores::rpc::fake::FakeDaemon;

    #[test]
    fn the_core_shared_refused_chat_cases() {
        const FILE: &str = "refused_chat_notices.json";
        let l10n = L10n::new("en");
        let results = cases(FILE)
            .iter()
            .map(|case| {
                let f = case.take(&["refused", "says", "title"]);
                let refused: Vec<ChatChangeRefused> =
                    serde_json::from_value(f["refused"].clone()).unwrap();
                let title = str_at(f, "title").map_or_else(|| l10n.new_chat(), str::to_string);
                let expected = match str_at(f, "says").unwrap() {
                    "chatChangeRefused" => l10n.chat_change_refused(&title),
                    "chatMoveRefused" => l10n.chat_move_refused(&title),
                    "chatDeleteRefused" => l10n.chat_delete_refused(&title),
                    "chatGoneFromServer" => l10n.chat_gone_from_server(&title),
                    _ => l10n.chat_changes_refused(),
                };
                (
                    case.name.clone(),
                    same(words(&refused, &l10n).unwrap(), expected),
                )
            })
            .collect();
        verdict(FILE, results, &[]);
    }

    struct Bench {
        stores: Stores,
    }

    impl Bench {
        fn new(cx: &mut TestAppContext) -> Self {
            let scratch = crate::temp_dir_kept_for_test();
            let stores = cx.update(|cx| {
                cx.set_global(L10n::new("en"));
                let stores = Stores::for_test(FakeDaemon::new().rpc(), &scratch, cx);
                install(&stores, cx);
                stores
            });
            Self { stores }
        }

        /// One that has read its accounts: `a` is in charge.
        fn listed(cx: &mut TestAppContext) -> Self {
            let bench = Self::new(cx);
            bench.stores.accounts.update(cx, |a, cx| {
                a.list = Some(list(vec![account("a", "Avery", true, true)]));
                cx.notify();
            });
            cx.run_until_parked();
            bench
        }

        fn asks(&self, cx: &mut TestAppContext) -> bool {
            let connection = &self.stores.connection;
            connection.read_with(cx, |c, _| c.follows(events::CHATS_CHANGE_REFUSED))
        }

        fn emit(&self, event: Event, cx: &mut TestAppContext) {
            let event = ConnectionEvent::Daemon(Box::new(event));
            self.stores.connection.update(cx, |_, cx| cx.emit(event));
            cx.run_until_parked();
        }

        /// As the daemon does: only to a window that subscribed to it.
        fn refuse(&self, refusal: ChatRefusalKind, title: &str, cx: &mut TestAppContext) {
            if !self.asks(cx) {
                return;
            }
            let settings_of = (refusal == ChatRefusalKind::Changed).then(|| "c1".into());
            let refused = ChatChangeRefused {
                refusal,
                title: title.to_string(),
                settings_of,
            };
            self.emit(Event::ChatsChangeRefused(refused), cx);
        }

        fn in_charge(&self, id: &str, cx: &mut TestAppContext) {
            let changed = AccountsChanged {
                active_account_id: Some(id.into()),
                ..Default::default()
            };
            self.emit(Event::AccountsChanged(changed), cx);
        }

        fn wait(&self, time: Duration, cx: &mut TestAppContext) {
            cx.executor().advance_clock(time);
            cx.run_until_parked();
        }

        fn said(&self, cx: &mut TestAppContext) -> Vec<String> {
            self.stores.toasts.read_with(cx, |t, _| {
                t.toasts.iter().map(|t| t.message.clone()).collect()
            })
        }
    }

    /// What waits at the daemon is asked for once the window knows who is in
    /// charge: from then on a change of account takes it away.
    #[gpui_kit::test]
    fn nothing_is_asked_for_before_the_accounts_are_read(cx: &mut TestAppContext) {
        assert!(!Bench::new(cx).asks(cx));
        let bench = Bench::listed(cx);
        assert!(bench.asks(cx));
        bench.refuse(ChatRefusalKind::Gone, "Herons", cx);
        bench.wait(TOGETHER, cx);
        assert_eq!(bench.said(cx).len(), 1);
        bench.in_charge("b", cx);
        assert!(bench.said(cx).is_empty());
    }

    #[gpui_kit::test]
    fn many_at_once_are_said_as_one_that_stays(cx: &mut TestAppContext) {
        let l10n = L10n::new("en");
        let bench = Bench::listed(cx);
        for n in 0..5 {
            bench.refuse(ChatRefusalKind::Moved, &format!("Chat {n}"), cx);
            bench.wait(TOGETHER / 2, cx);
        }
        assert!(bench.said(cx).is_empty());
        bench.wait(TOGETHER, cx);
        assert_eq!(bench.said(cx), [l10n.chat_changes_refused()]);
        bench.wait(Duration::from_secs(3600), cx);
        assert_eq!(bench.said(cx), [l10n.chat_changes_refused()]);
    }

    #[gpui_kit::test]
    fn a_refusal_is_said_to_its_own_account_only(cx: &mut TestAppContext) {
        let l10n = L10n::new("en");
        let bench = Bench::listed(cx);
        bench.refuse(ChatRefusalKind::Gone, "Herons", cx);
        bench.wait(TOGETHER, cx);
        assert_eq!(bench.said(cx), [l10n.chat_gone_from_server("Herons")]);
        bench.refuse(ChatRefusalKind::Moved, "Egrets", cx);
        bench.in_charge("b", cx);
        assert!(bench.said(cx).is_empty());
        bench.wait(TOGETHER, cx);
        assert!(bench.said(cx).is_empty());
    }

    /// The "Saved" of a chat's settings goes as the server refuses them, under whatever
    /// id they were saved. A change refused of anything else leaves it, and so does
    /// another chat's refusal.
    #[gpui_kit::test]
    fn a_refused_change_takes_the_saved_of_its_chat_away(cx: &mut TestAppContext) {
        let bench = Bench::listed(cx);
        bench
            .stores
            .router
            .update(cx, |r, cx| r.on_remap("local:1".into(), "c1".into(), cx));
        bench.stores.toasts.update(cx, |t, cx| {
            for id in ["local:1", "c2"] {
                t.show_about(NoticeLevel::Info, about_saved(id), id, cx);
            }
        });
        // A pin, say, where the server took the settings.
        let pin = ChatChangeRefused {
            refusal: ChatRefusalKind::Changed,
            title: "Herons".into(),
            settings_of: None,
        };
        bench.emit(Event::ChatsChangeRefused(pin), cx);
        assert_eq!(bench.said(cx), ["local:1", "c2"]);
        bench.refuse(ChatRefusalKind::Changed, "Herons", cx);
        assert_eq!(bench.said(cx), ["c2"]);
    }
}
