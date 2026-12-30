//! Toasts: `notify.show` from the daemon, and the window's own short
//! notices (an account switched, a sign-out handed over). Newest last; each
//! leaves after its time, errors stay longer, and the user can dismiss one.
//!
//! VoiceOver hears each one as it is shown ([`announce`]: errors and
//! warnings at once, the rest in turn), even when it repeats the toast on
//! screen, which shows once: a second Copy is heard as a second "Copied".
//! A toast's `Role::Alert`/`Status` node alone would be silent (GPUI marks
//! no node live), so nothing else announces what a toast says.

use std::rc::Rc;
use std::time::Duration;

use conduit_components::announce::{Priority, announce};
use conduit_protocol::NoticeLevel;
use gpui_kit::{App, AsyncApp, Context, WeakEntity};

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
        self.dismiss_each_about(|other| other == about, cx);
    }

    /// [`Self::dismiss_about`], for all that `gone` says.
    pub fn dismiss_each_about(&mut self, gone: impl Fn(&str) -> bool, cx: &mut Context<Self>) {
        let before = self.toasts.len();
        self.toasts
            .retain(|t| !t.about.as_deref().is_some_and(&gone));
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
        // The same notice twice in a row is one, unless it carries an action
        // (Open, Try Again): each one's action stays reachable. A notice
        // about something is the same only as one about the same thing:
        // each keeps its own, to leave with it.
        if retry.is_none()
            && self
                .toasts
                .last()
                .is_some_and(|t| t.message == message && t.level == level && t.about == about)
        {
            return;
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
        let before = self.toasts.len();
        self.toasts.retain(|t| t.id != id);
        if self.toasts.len() != before {
            cx.notify();
        }
    }
}

#[cfg(test)]
mod tests {
    use gpui_kit::{AppContext as _, TestAppContext};

    use super::*;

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
        assert_eq!(store.read_with(cx, |s, _| s.pushed_out.clone()), [1]);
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
