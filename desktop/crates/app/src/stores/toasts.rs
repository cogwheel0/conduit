//! Toasts: `notify.show` from the daemon, and the window's own short
//! notices (an account switched, a sign-out handed over). Newest last; each
//! leaves after its time, errors stay longer, and the user can dismiss one.
//!
//! VoiceOver hears each one as it is shown ([`announce`]: errors and
//! warnings at once, the rest in turn), even when it repeats the toast on
//! screen, which shows once: a second Copy is heard as a second "Copied".
//! A toast's `Role::Alert`/`Status` node alone would be silent (GPUI marks
//! no node live), so nothing else announces what a toast says.
//!
//! A toast is for the account in charge as it is shown, and goes as another one
//! takes charge ([`wire`]): it may name the last one's files or say its server's
//! words, and its button would act for the next one.

use std::collections::HashMap;
use std::rc::Rc;
use std::time::{Duration, Instant};

use conduit_components::announce::{Priority, announce};
use conduit_protocol::NoticeLevel;
use gpui_kit::{App, AsyncApp, Context, WeakEntity};

use crate::l10n::ActiveL10n as _;
use crate::shell::notify;
use crate::stores::navigation::{AreaItem, OpenRequested, Selection, hermes_session_of};

#[derive(Clone, Debug, PartialEq)]
pub struct Toast {
    pub id: u64,
    pub level: NoticeLevel,
    pub message: String,
    /// What "Try Again" does, on an error whose change can be sent again.
    pub retry: Option<Retry>,
    /// The action button's label in place of "Try Again" (a notification
    /// banner's Open).
    pub action_label: Option<String>,
    /// What it is about ([`ToastStore::show_about`]): a newer notice about
    /// the same thing replaces it.
    pub about: Option<String>,
    /// It is there until the user dismisses it: for news that comes while no
    /// window may show it, and is told once.
    pub stays: bool,
    /// It doesn't go with its account ([`ToastStore::outlasting`]).
    pub outlasts: bool,
}

/// Sends a failed change again (the toast's "Try Again").
#[derive(Clone)]
pub struct Retry(pub Rc<dyn Fn(&mut App)>);

impl Retry {
    pub fn new(run: impl Fn(&mut App) + 'static) -> Self {
        Self(Rc::new(run))
    }
}

impl std::fmt::Debug for Retry {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("Retry")
    }
}

/// Two retries are the same when they are the same closure.
impl PartialEq for Retry {
    fn eq(&self, other: &Self) -> bool {
        Rc::ptr_eq(&self.0, &other.0)
    }
}

/// How long a toast with an action stays at the least, so the action can
/// be reached (a notification banner's Open, Try Again).
pub const ACTION_LIFETIME: Duration = Duration::from_secs(10);

/// How long a toast of `level` stays.
pub fn lifetime(level: NoticeLevel) -> Duration {
    match level {
        NoticeLevel::Error => Duration::from_secs(10),
        NoticeLevel::Warning => Duration::from_secs(7),
        _ => Duration::from_secs(5),
    }
}

/// How urgently VoiceOver speaks a toast of `level`.
pub fn priority(level: NoticeLevel) -> Priority {
    match level {
        NoticeLevel::Error | NoticeLevel::Warning => Priority::High,
        _ => Priority::Medium,
    }
}

/// What [`ToastStore::start`] began, for [`ToastStore::done`].
pub struct Started {
    about: String,
    number: u64,
}

/// Whose something under way is. Gone with them, nothing of it is left.
#[derive(Clone, Copy, PartialEq)]
pub enum Whose {
    Account,
    HermesConnection,
}

/// At most this many show; the oldest goes first, one that stays last.
pub const MAX_TOASTS: usize = 3;

#[derive(Default)]
pub struct ToastStore {
    pub toasts: Vec<Toast>,
    next: u64,
    /// The ids of the toasts that made room for a later one
    /// ([`MAX_TOASTS`]), not of those that were replaced; each until its
    /// own time is up, long after it has faded out.
    pub pushed_out: Vec<u64>,
    outlasting: bool,
    /// What [`Self::start`] was told of, until [`Self::done`].
    under_way: HashMap<String, UnderWay>,
    started: u64,
}

/// Something under way, as its notice stands.
struct UnderWay {
    number: u64,
    whose: Whose,
    /// The notice's id, and when it came. None before.
    shown: Option<(u64, Instant)>,
}

/// What is done by then is done without a word.
const QUIET: Duration = Duration::from_millis(400);

/// What a toast takes to come in and to go out (`motion::specs::TOAST_*`).
const IN_AND_OUT: Duration = Duration::from_millis(350);

/// Takes the last account's toasts away once another one is in charge, or none.
/// While that isn't known, as a daemon starts again, they stay. The banner about a
/// chat or channel goes as that is opened.
pub fn wire(stores: &super::Stores, cx: &mut App) {
    let toasts = stores.toasts.clone();
    let mut last = None;
    cx.observe(&stores.accounts, move |accounts, cx| {
        let Some(now) = accounts.read(cx).known_scope() else {
            return;
        };
        if last.replace(now.clone()).is_some_and(|last| last != now) {
            toasts.update(cx, |t, cx| t.leave_account(cx));
        }
    })
    .detach();
    let toasts = stores.toasts.clone();
    let mut last = stores.hermes_admin.read(cx).opened();
    cx.observe(&stores.hermes_admin, move |admin, cx| {
        let admin = admin.read(cx);
        if admin.connections.is_none() {
            return;
        }
        let left = admin.is_another(&last);
        last = admin.opened();
        if left {
            toasts.update(cx, |t, cx| t.leave(Whose::HermesConnection, cx));
        }
    })
    .detach();
    let s = stores.clone();
    let mut last = None;
    cx.observe(&stores.navigation, move |navigation, cx| {
        let now = navigation.read(cx).selection().clone();
        if last.as_ref() != Some(&now) {
            opened(&s, &now, cx);
            last = Some(now);
        }
    })
    .detach();
    // What shows already, opened again: its banner came while another window was in
    // front.
    let s = stores.clone();
    cx.subscribe(&stores.navigation, move |_, e: &OpenRequested, cx| {
        if e.already_open {
            opened(&s, &e.selection, cx);
        }
    })
    .detach();
}

/// Takes away the banner about the chat or channel `selection` shows.
fn opened(stores: &super::Stores, selection: &Selection, cx: &mut App) {
    let now = match selection {
        Selection::Area(AreaItem::Channel(id)) => notify::channel_identifier(id),
        _ => match selection.chat_id() {
            Some(id) => notify::identifier(&id),
            None => return,
        },
    };
    // Told under the id the chat had then, it may have another by now.
    let router = stores.router.read(cx);
    let of_today = |about: &str| match notify::chat_for(about) {
        Some(id) if about == notify::identifier(&id) => notify::identifier(&router.resolve(&id)),
        _ => about.to_string(),
    };
    let abouts = (stores.toasts.read(cx).toasts.iter()).filter_map(|t| t.about.clone());
    let seen: Vec<String> = abouts.filter(|a| of_today(a) == now).collect();
    (stores.toasts).update(cx, |t, cx| {
        seen.iter().for_each(|about| t.dismiss_about(about, cx))
    });
}

impl ToastStore {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn show(&mut self, level: NoticeLevel, message: impl Into<String>, cx: &mut Context<Self>) {
        self.show_with_retry(level, message, None, cx);
    }

    /// [`Self::show`], with "Try Again" when `retry` is given (pressing it
    /// dismisses the toast and runs it).
    pub fn show_with_retry(
        &mut self,
        level: NoticeLevel,
        message: impl Into<String>,
        retry: Option<Retry>,
        cx: &mut Context<Self>,
    ) {
        let action = retry.map(|run| (run, None));
        self.push(level, message.into(), action, None, cx);
    }

    /// A notice about `about` (one file, say): it replaces an earlier one
    /// about the same, so one cause shows one notice, the newest.
    pub fn show_about(
        &mut self,
        level: NoticeLevel,
        about: impl Into<String>,
        message: impl Into<String>,
        cx: &mut Context<Self>,
    ) {
        let about = about.into();
        self.toasts
            .retain(|t| t.about.as_deref() != Some(about.as_str()));
        self.push(level, message.into(), None, Some(about), cx);
    }

    /// What was said about `about` no longer holds (its file left): its
    /// notice goes.
    pub fn dismiss_about(&mut self, about: &str, cx: &mut Context<Self>) {
        self.keep(|t| t.about.as_deref() != Some(about), cx);
    }

    /// What `show` shows stays as another account takes charge: what the switch
    /// itself has to say.
    pub fn outlasting(&mut self, show: impl FnOnce(&mut Self)) {
        self.outlasting = true;
        show(self);
        self.outlasting = false;
    }

    /// One that stays until it is dismissed is left to whoever shows it: it can
    /// be the next account's already, told before the window hears of the switch.
    pub(super) fn leave_account(&mut self, cx: &mut Context<Self>) {
        self.leave(Whose::Account, cx);
        self.keep(|t| t.outlasts || t.stays, cx);
    }

    /// What is under way of `whose` is no one's here any more: the next one can have
    /// one of the same id.
    fn leave(&mut self, whose: Whose, cx: &mut Context<Self>) {
        let mut shown = vec![];
        self.under_way.retain(|_, under_way| {
            let stays = under_way.whose != whose;
            if !stays {
                shown.extend(under_way.shown.map(|(id, _)| id));
            }
            stays
        });
        self.keep(|t| !shown.contains(&t.id), cx);
    }

    /// Says `message` where `about` is under way for longer than [`QUIET`], until
    /// [`Self::done`]. None where it is already: a second press does nothing.
    pub fn start(
        &mut self,
        about: &str,
        whose: Whose,
        message: String,
        cx: &mut Context<Self>,
    ) -> Option<Started> {
        if self.under_way.contains_key(about) {
            return None;
        }
        self.started += 1;
        let number = self.started;
        let about = about.to_string();
        let under_way = UnderWay {
            number,
            whose,
            shown: None,
        };
        self.under_way.insert(about.clone(), under_way);
        let started = Started {
            about: about.clone(),
            number,
        };
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            cx.background_executor().timer(QUIET).await;
            let _ = this.update(cx, |s, cx| {
                let still =
                    |s: &Self| (s.under_way.get(&about)).is_some_and(|u| u.number == number);
                if !still(s) {
                    return;
                }
                announce(message.clone(), priority(NoticeLevel::Info), cx);
                let now = cx.background_executor().now();
                s.put(
                    NoticeLevel::Info,
                    message,
                    None,
                    Some(about.clone()),
                    true,
                    cx,
                );
                let id = s.next;
                if let Some(under_way) = s.under_way.get_mut(&about) {
                    under_way.shown = Some((id, now));
                }
            });
        })
        .detach();
        Some(started)
    }

    pub fn done(&mut self, started: Started, cx: &mut Context<Self>) {
        let Started { about, number } = started;
        // Another's by now, begun since.
        if (self.under_way.get(&about)).is_none_or(|u| u.number != number) {
            return;
        }
        let Some((id, since)) = self.under_way.remove(&about).and_then(|u| u.shown) else {
            return;
        };
        let executor = cx.background_executor().clone();
        let left = IN_AND_OUT.saturating_sub(executor.now().saturating_duration_since(since));
        if left.is_zero() {
            return self.dismiss(id, cx);
        }
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            executor.timer(left).await;
            let _ = this.update(cx, |s, cx| s.dismiss(id, cx));
        })
        .detach();
    }

    /// [`Self::start`] for a copy of chat `chat_id` that its server makes. A Hermes
    /// session goes by its chat's id, whatever part of it is copied.
    pub fn start_copy(&mut self, chat_id: &str, cx: &mut Context<Self>) -> Option<Started> {
        let whose = match hermes_session_of(chat_id) {
            Some(_) => Whose::HermesConnection,
            None => Whose::Account,
        };
        let text = cx.l10n().chat_copying();
        self.start(&format!("copy:{chat_id}"), whose, text, cx)
    }

    fn keep(&mut self, kept: impl Fn(&Toast) -> bool, cx: &mut Context<Self>) {
        let before = self.toasts.len();
        self.toasts.retain(kept);
        if self.toasts.len() != before {
            cx.notify();
        }
    }

    /// A toast whose button says `label` and runs `run` (pressing it
    /// dismisses the toast first): an in-app notification banner, about the
    /// notification `about` ([`Self::dismiss_about`] takes it back).
    pub fn show_with_action(
        &mut self,
        level: NoticeLevel,
        message: impl Into<String>,
        label: impl Into<String>,
        run: Retry,
        about: impl Into<String>,
        cx: &mut Context<Self>,
    ) {
        self.push(
            level,
            message.into(),
            Some((run, Some(label.into()))),
            Some(about.into()),
            cx,
        );
    }

    /// Adds `line` on top of the one notice about `about`, which stays until
    /// it is dismissed ([`Toast::stays`]). VoiceOver hears the line alone,
    /// and each after the first in its turn. The notice keeps its id.
    pub fn add_line(
        &mut self,
        level: NoticeLevel,
        about: &str,
        line: &str,
        cx: &mut Context<Self>,
    ) {
        let held = (self.toasts.iter_mut()).find(|t| t.about.as_deref() == Some(about));
        if let Some(toast) = held {
            toast.message = format!("{line}\n{}", toast.message);
            announce(line.to_string(), Priority::Medium, cx);
            cx.notify();
            return;
        }
        announce(line.to_string(), priority(level), cx);
        self.put(level, line.into(), None, Some(about.into()), true, cx);
    }

    /// Shows a notice for its time, and says it.
    fn push(
        &mut self,
        level: NoticeLevel,
        message: String,
        action: Option<(Retry, Option<String>)>,
        about: Option<String>,
        cx: &mut Context<Self>,
    ) {
        if message.trim().is_empty() {
            return;
        }
        announce(message.clone(), priority(level), cx);
        self.put(level, message, action, about, false, cx);
    }

    /// `action`: what the notice's button does, and its label if that is not
    /// "Try Again".
    fn put(
        &mut self,
        level: NoticeLevel,
        message: String,
        action: Option<(Retry, Option<String>)>,
        about: Option<String>,
        stays: bool,
        cx: &mut Context<Self>,
    ) {
        let (retry, action_label) = action.map_or((None, None), |(run, label)| (Some(run), label));
        // The same notice twice in a row is one, unless either carries an action
        // (Open, Try Again): each one's action stays reachable. A notice
        // about something is the same only as one about the same thing:
        // each keeps its own, to leave with it. The newer one has its whole time.
        let same = |t: &Toast| {
            t.retry.is_none() && t.message == message && t.level == level && t.about == about
        };
        if retry.is_none() && self.toasts.last().is_some_and(same) {
            self.toasts.pop();
        }
        let has_action = retry.is_some();
        self.next += 1;
        let id = self.next;
        self.toasts.push(Toast {
            id,
            level,
            message,
            retry,
            action_label,
            about,
            stays,
            outlasts: self.outlasting,
        });
        while self.toasts.len() > MAX_TOASTS {
            let oldest = self.toasts.iter().position(|t| !t.stays).unwrap_or(0);
            self.pushed_out.push(self.toasts.remove(oldest).id);
        }
        cx.notify();
        if stays {
            return;
        }
        let after = if has_action {
            lifetime(level).max(ACTION_LIFETIME)
        } else {
            lifetime(level)
        };
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            cx.background_executor().timer(after).await;
            let _ = this.update(cx, |s, cx| {
                s.pushed_out.retain(|out| *out != id);
                s.dismiss(id, cx)
            });
        })
        .detach();
    }

    pub fn dismiss(&mut self, id: u64, cx: &mut Context<Self>) {
        self.keep(|t| t.id != id, cx);
    }
}

#[cfg(test)]
mod tests {
    use gpui_kit::{AppContext as _, TestAppContext};

    use super::*;
    use crate::stores::Stores;
    use crate::stores::accounts::tests::{account, list};
    use crate::stores::rpc::fake::FakeDaemon;

    /// Whatever was said to one account goes as the next takes charge, buttons
    /// too, but not what the switch says, nor what stays until it is dismissed.
    #[gpui_kit::test]
    fn notices_go_with_their_account(cx: &mut TestAppContext) {
        let scratch = crate::temp_dir_for_test();
        let stores = cx.update(|cx| Stores::for_test(FakeDaemon::new().rpc(), scratch.path(), cx));
        let uses = |active: &str, cx: &mut TestAppContext| {
            let both = ["a", "b"].map(|id| account(id, id, id == active, true));
            (stores.accounts).update(cx, |a, cx| a.adopt(list(both.to_vec()), cx));
            cx.run_until_parked();
        };
        let shown = |cx: &mut TestAppContext| -> Vec<String> {
            let toasts = stores.toasts.read_with(cx, |t, _| t.toasts.clone());
            toasts.into_iter().map(|t| t.message).collect()
        };
        uses("a", cx);
        let show = |cx: &mut TestAppContext| {
            stores.toasts.update(cx, |t, cx| {
                t.toasts.clear();
                t.add_line(NoticeLevel::Warning, "refused", "Stays", cx);
                t.outlasting(|t| t.show(NoticeLevel::Success, "Switched", cx));
                let again = Some(Retry::new(|_| {}));
                t.show_with_retry(NoticeLevel::Error, "Kelp wasn't renamed", again, cx);
            })
        };
        show(cx);
        // The same account, also as a new daemon tells who is in charge.
        uses("a", cx);
        stores.accounts.update(cx, |a, cx| a.reset(cx));
        cx.run_until_parked();
        uses("a", cx);
        assert_eq!(shown(cx), ["Stays", "Switched", "Kelp wasn't renamed"]);
        uses("b", cx);
        assert_eq!(shown(cx), ["Stays", "Switched"]);
        show(cx);
        stores
            .accounts
            .update(cx, |a, cx| a.adopt(list(vec![]), cx));
        cx.run_until_parked();
        assert_eq!(shown(cx), ["Stays", "Switched"], "none in charge");
    }

    /// A chat's or channel's banner goes as that is opened, also under the id the
    /// chat has got since, and no other notice with it.
    #[gpui_kit::test]
    fn a_banner_goes_once_its_chat_or_channel_is_opened(cx: &mut TestAppContext) {
        let scratch = crate::temp_dir_for_test();
        let stores = cx.update(|cx| Stores::for_test(FakeDaemon::new().rpc(), scratch.path(), cx));
        let about = |cx: &mut TestAppContext| -> Vec<String> {
            cx.run_until_parked();
            let toasts = stores.toasts.read_with(cx, |t, _| t.toasts.clone());
            toasts.into_iter().filter_map(|t| t.about).collect()
        };
        let banners = |all: [&str; 3], cx: &mut TestAppContext| {
            stores.toasts.update(cx, |t, cx| {
                t.toasts.clear();
                for about in all {
                    let open = Retry::new(|_| {});
                    t.show_with_action(NoticeLevel::Info, "New", "Open", open, about, cx);
                }
            })
        };
        let open = |item: AreaItem, cx: &mut TestAppContext| {
            (stores.navigation).update(cx, |n, cx| n.open_item(item, cx))
        };
        let open_chat = |id: &str, cx: &mut TestAppContext| {
            stores.navigation.update(cx, |n, cx| n.open(id, cx))
        };
        banners(["chat:c1", "channel:c1", "waiting:c1"], cx);
        open(AreaItem::AllNotes, cx);
        assert_eq!(about(cx), ["chat:c1", "channel:c1", "waiting:c1"]);
        open_chat("c1", cx);
        assert_eq!(about(cx), ["channel:c1", "waiting:c1"]);
        open(AreaItem::Channel("c1".into()), cx);
        assert_eq!(about(cx), ["waiting:c1"]);

        banners(["chat:local:c2", "chat:c1", "file:c2"], cx);
        cx.update(|cx| stores.on_route_remap("local:c2".into(), "c2".into(), cx));
        open_chat("c2", cx);
        assert_eq!(about(cx), ["chat:c1", "file:c2"]);

        // One that came while it shows stays until it is opened again.
        banners(["chat:c2", "channel:c1", "chat:c1"], cx);
        assert_eq!(about(cx), ["chat:c2", "channel:c1", "chat:c1"]);
        open_chat("c2", cx);
        assert_eq!(about(cx), ["channel:c1", "chat:c1"]);
    }

    /// What an account's server is asked is no one's here once another account is in
    /// charge: nothing is said of it, before or after it was, and the next one can ask
    /// the same of its own. The answer to the first ends nothing of that.
    #[gpui_kit::test]
    fn a_copy_is_its_accounts(cx: &mut TestAppContext) {
        let (_daemon, stores, vcx) = crate::views::sheet::bench::bench(cx);
        let store = stores.toasts.clone();
        let start = |id: &str, vcx: &mut gpui_kit::VisualTestContext| {
            store.update(vcx, |s, cx| s.start_copy(id, cx))
        };
        let said = |ms: u64, vcx: &mut gpui_kit::VisualTestContext| {
            vcx.executor().advance_clock(Duration::from_millis(ms));
            vcx.run_until_parked();
            store.read_with(vcx, |s, _| s.toasts.len())
        };
        let hermes = start("local:hermes_c1", vcx).expect("another's");
        assert_eq!(said(2000, vcx), 1);
        let early = start("c1", vcx).expect("the first");
        assert!(start("c1", vcx).is_none(), "a second press");
        assert_eq!(said(200, vcx), 1);
        crate::views::sheet::bench::switch_account(&stores, vcx);
        assert_eq!(said(2000, vcx), 1, "the session's is its connection's");

        let next = start("c1", vcx).expect("the next account's");
        store.update(vcx, |s, cx| s.done(early, cx));
        assert!(start("c1", vcx).is_none(), "ended by the last one's answer");
        assert_eq!(said(2000, vcx), 2);
        store.update(vcx, |s, cx| {
            s.done(next, cx);
            s.done(hermes, cx);
        });
        assert_eq!(said(0, vcx), 0);
        assert!(start("c1", vcx).is_some());
    }

    /// One notice per file: the newest about it replaces the last, and a
    /// notice about another file stays.
    #[gpui_kit::test]
    fn a_notice_about_a_file_replaces_the_last_one_about_it(cx: &mut TestAppContext) {
        let store = cx.new(|_| ToastStore::new());
        store.update(cx, |s, cx| {
            s.show_about(NoticeLevel::Warning, "file:notes.txt", "first", cx);
            s.show_about(NoticeLevel::Warning, "file:seeds.zip", "other", cx);
            s.show_about(NoticeLevel::Warning, "file:notes.txt", "newest", cx);
        });
        let messages = store.read_with(cx, |s, _| {
            s.toasts
                .iter()
                .map(|t| t.message.clone())
                .collect::<Vec<_>>()
        });
        assert_eq!(messages, ["other", "newest"]);
    }

    /// Review (4875553449): a notice about one thing is not swallowed as a
    /// repeat of the same words about another, and goes when what it is
    /// about goes.
    #[gpui_kit::test]
    fn the_same_words_about_two_things_are_two_notices(cx: &mut TestAppContext) {
        let store = cx.new(|_| ToastStore::new());
        let messages = |cx: &mut TestAppContext| {
            store.read_with(cx, |s, _| {
                s.toasts
                    .iter()
                    .map(|t| (t.about.clone().unwrap_or_default(), t.message.clone()))
                    .collect::<Vec<_>>()
            })
        };
        store.update(cx, |s, cx| {
            s.show_about(NoticeLevel::Warning, "a", "too large", cx);
            s.show_about(NoticeLevel::Warning, "b", "unsupported", cx);
            s.show_about(NoticeLevel::Warning, "b", "too large", cx);
        });
        assert_eq!(
            messages(cx),
            [
                ("a".to_string(), "too large".to_string()),
                ("b".to_string(), "too large".to_string())
            ]
        );
        store.update(cx, |s, cx| s.dismiss_about("a", cx));
        assert_eq!(messages(cx), [("b".to_string(), "too large".to_string())]);
    }

    #[gpui_kit::test]
    fn toasts_expire_and_cap(cx: &mut TestAppContext) {
        let store = cx.new(|_| ToastStore::new());
        store.update(cx, |s, cx| {
            s.show(NoticeLevel::Info, "one", cx);
            s.show(NoticeLevel::Info, "one", cx);
            s.show(NoticeLevel::Error, "two", cx);
            s.show(NoticeLevel::Success, "three", cx);
            s.show(NoticeLevel::Warning, "four", cx);
            s.show(NoticeLevel::Info, "  ", cx);
        });
        let messages = store.read_with(cx, |s, _| {
            s.toasts
                .iter()
                .map(|t| t.message.clone())
                .collect::<Vec<_>>()
        });
        assert_eq!(messages, ["two", "three", "four"]);
        assert_eq!(store.read_with(cx, |s, _| s.pushed_out.clone()), [2]);
        cx.executor().advance_clock(Duration::from_secs(8));
        cx.run_until_parked();
        let left = store.read_with(cx, |s, _| {
            s.toasts
                .iter()
                .map(|t| t.message.clone())
                .collect::<Vec<_>>()
        });
        assert_eq!(left, ["two"], "errors stay longest");
        assert!(store.read_with(cx, |s, _| s.pushed_out.is_empty()));
        cx.executor().advance_clock(Duration::from_secs(3));
        cx.run_until_parked();
        assert!(store.read_with(cx, |s, _| s.toasts.is_empty()));
    }

    /// The same notice again, while the first is up: one, for the whole time from
    /// then on.
    #[gpui_kit::test]
    fn a_notice_that_comes_again_has_its_whole_time(cx: &mut TestAppContext) {
        let store = cx.new(|_| ToastStore::new());
        let left = |after: u64, cx: &mut TestAppContext| {
            cx.executor().advance_clock(Duration::from_secs(after));
            cx.run_until_parked();
            store.read_with(cx, |s, _| s.toasts.len())
        };
        store.update(cx, |s, cx| s.show(NoticeLevel::Error, "Not saved", cx));
        assert_eq!(left(7, cx), 1);
        store.update(cx, |s, cx| s.show(NoticeLevel::Error, "Not saved", cx));
        assert_eq!(left(8, cx), 1, "it went with the first one's time");
        assert_eq!(left(3, cx), 0);
        // One with a button is not replaced by one without.
        store.update(cx, |s, cx| {
            let again = Some(Retry::new(|_| {}));
            s.show_with_retry(NoticeLevel::Error, "Not saved", again, cx);
            s.show(NoticeLevel::Error, "Not saved", cx);
        });
        let buttons = store.read_with(cx, |s, _| {
            let toasts = s.toasts.iter();
            toasts.map(|t| t.retry.is_some()).collect::<Vec<_>>()
        });
        assert_eq!(buttons, [true, false]);
    }

    /// A notice with an action stays long enough to use it; one without
    /// keeps its level's time.
    #[gpui_kit::test]
    fn a_notice_with_an_action_stays_ten_seconds(cx: &mut TestAppContext) {
        let store = cx.new(|_| ToastStore::new());
        store.update(cx, |s, cx| {
            s.show(NoticeLevel::Info, "plain", cx);
            s.show_with_action(
                NoticeLevel::Info,
                "offer",
                "Act",
                Retry::new(|_| {}),
                "chat:c1",
                cx,
            );
        });
        let left = |cx: &mut TestAppContext| {
            store.read_with(cx, |s, _| {
                s.toasts
                    .iter()
                    .map(|t| t.message.clone())
                    .collect::<Vec<_>>()
            })
        };
        cx.executor().advance_clock(Duration::from_secs(6));
        cx.run_until_parked();
        assert_eq!(left(cx), ["offer"]);
        cx.executor().advance_clock(Duration::from_secs(3));
        cx.run_until_parked();
        assert_eq!(left(cx), ["offer"], "gone before ten seconds");
        cx.executor().advance_clock(Duration::from_secs(1));
        cx.run_until_parked();
        assert!(left(cx).is_empty());
    }

    /// Two notices alike, each with an action (two banners for two
    /// notifications): both actions stay reachable, the older one's too, and
    /// each banner goes with its own notification.
    #[gpui_kit::test]
    fn repeated_notices_with_actions_keep_every_action(cx: &mut TestAppContext) {
        let store = cx.new(|_| ToastStore::new());
        let ran = Rc::new(std::cell::RefCell::new(Vec::new()));
        let offer = |n: u8| {
            let ran = ran.clone();
            Retry::new(move |_| ran.borrow_mut().push(n))
        };
        store.update(cx, |s, cx| {
            s.show(NoticeLevel::Info, "New message", cx);
            s.show_with_action(
                NoticeLevel::Info,
                "New message",
                "Open",
                offer(1),
                "chat:c1",
                cx,
            );
            s.show_with_action(
                NoticeLevel::Info,
                "New message",
                "Open",
                offer(2),
                "waiting:c2",
                cx,
            );
        });
        let actions: Vec<Retry> = store.read_with(cx, |s, _| {
            s.toasts.iter().filter_map(|t| t.retry.clone()).collect()
        });
        cx.update(|cx| actions.iter().for_each(|a| (a.0)(cx)));
        assert_eq!(*ran.borrow(), [1, 2]);
        store.update(cx, |s, cx| s.dismiss_about("waiting:c2", cx));
        let about: Vec<Option<String>> = store.read_with(cx, |s, _| {
            s.toasts.iter().map(|t| t.about.clone()).collect()
        });
        assert_eq!(about, [None, Some("chat:c1".to_string())]);
    }

    #[gpui_kit::test]
    fn each_toast_is_announced_even_when_it_shows_once(cx: &mut TestAppContext) {
        use conduit_components::announce::{Announcement, AnnouncementLog};
        cx.update(AnnouncementLog::install);
        let store = cx.new(|_| ToastStore::new());
        store.update(cx, |s, cx| {
            s.show(NoticeLevel::Info, "Copied", cx);
            s.show(NoticeLevel::Info, "Copied", cx);
            s.show(NoticeLevel::Error, "Couldn't rename the chat.", cx);
            s.show(NoticeLevel::Info, " ", cx);
        });
        assert_eq!(store.read_with(cx, |s, _| s.toasts.len()), 2);
        let log = cx.update(|cx| cx.global::<AnnouncementLog>().0.clone());
        assert_eq!(
            log,
            [
                Announcement {
                    text: "Copied".into(),
                    priority: Priority::Medium
                },
                Announcement {
                    text: "Copied".into(),
                    priority: Priority::Medium
                },
                Announcement {
                    text: "Couldn't rename the chat.".into(),
                    priority: Priority::High
                },
            ]
        );
    }

    #[gpui_kit::test]
    fn a_retryable_error_keeps_what_try_again_does(cx: &mut TestAppContext) {
        let store = cx.new(|_| ToastStore::new());
        let tries = Rc::new(std::cell::Cell::new(0));
        let retry = {
            let tries = tries.clone();
            Retry::new(move |_| tries.set(tries.get() + 1))
        };
        store.update(cx, |s, cx| {
            s.show_with_retry(NoticeLevel::Error, "failed", Some(retry.clone()), cx);
            s.show(NoticeLevel::Info, "plain", cx);
        });
        let kept = store.read_with(cx, |s, _| {
            s.toasts.iter().map(|t| t.retry.clone()).collect::<Vec<_>>()
        });
        assert_eq!(kept, [Some(retry), None]);
        let run = kept[0].clone().unwrap();
        cx.update(|cx| (run.0)(cx));
        assert_eq!(tries.get(), 1);
    }
}
