//! Answer and channel notifications: what the window knows about one, and
//! what it says.
//!
//! On `turn.finished` (unscoped, so it arrives for chats that are not open)
//! and `channels.posted`, the app tells the core what only it knows (whether
//! the app is in front, and whether the chat or channel is on screen in a
//! window that has the user's attention: the main window is key and shows
//! it, or the Quick Ask window is key and shows the chat), and the core
//! decides (`notifications.route`): an in-app banner, a system notification,
//! silence, or nothing. Failed turns notify too, with an error title.
//!
//! A notification carries the chat's title and a short neutral line, never
//! the answer: notifications show on the lock screen and on shared screens.
//!
//! A chat waiting for the user's approval or answer (`ui.request`) alerts
//! the same way once it has waited [`WAITING_GRACE`], and its notification
//! goes when the question settles (`ui.settled`): [`Waiting`].

use std::collections::{HashMap, HashSet};
use std::time::Duration;

use conduit_protocol::{
    NotificationRouteParams, NotificationSettingsDto, NotifyKind, UiRequest, UiRequestKind,
    WaitingNotice,
};

use super::deep_link::valid_id;

/// Which notification a finished turn gets.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum NotificationKind {
    /// The answer is ready.
    Ready,
    /// The turn failed.
    Failed,
}

/// What the user can see right now.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct OnScreen {
    /// The app is in front (active).
    pub app_active: bool,
    /// The main window is the key window (visible, focused, app active).
    pub main_key: bool,
    /// The stored chat the main window shows.
    pub main_chat: Option<String>,
    /// The Quick Ask window is the key window.
    pub quick_ask_key: bool,
    /// The chat the Quick Ask window shows.
    pub quick_ask_chat: Option<String>,
    /// The channel the main window shows.
    pub main_channel: Option<String>,
}

impl OnScreen {
    /// Whether `chat_id` is in front of the user.
    pub fn shows(&self, chat_id: &str) -> bool {
        (self.main_key && self.main_chat.as_deref() == Some(chat_id))
            || (self.quick_ask_key && self.quick_ask_chat.as_deref() == Some(chat_id))
    }

    /// Whether `channel_id` is in front of the user.
    pub fn shows_channel(&self, channel_id: &str) -> bool {
        self.main_key && self.main_channel.as_deref() == Some(channel_id)
    }
}

/// How a turn ended, as `turn.finished` says.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Outcome {
    /// With an answer (a stopped one counts).
    Answered,
    /// It failed.
    Failed,
    /// Its request waits in the outbox (sent while offline), or the server
    /// holds its question until another reply ends: no answer yet, and
    /// none failed.
    Queued,
}

impl Outcome {
    /// From `turn.finished`'s `ok` and `queued`.
    pub fn of(ok: bool, queued: bool) -> Self {
        if queued {
            Self::Queued
        } else if ok {
            Self::Answered
        } else {
            Self::Failed
        }
    }
}

/// Which notification a `turn.finished` would get. A queued answer gets
/// none: nothing is ready until it goes out, and its own turn ends then.
/// Whether it goes out, and how, is the core's decision.
pub fn kind_for(outcome: Outcome) -> Option<NotificationKind> {
    match outcome {
        Outcome::Answered => Some(NotificationKind::Ready),
        Outcome::Failed => Some(NotificationKind::Failed),
        Outcome::Queued => None,
    }
}

/// The longest title a notification carries.
pub const MAX_TITLE: usize = 120;

/// A notification, ready for the system.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Notification {
    /// The request identifier: one per chat, so a newer notification for
    /// the same chat replaces the older one.
    pub id: String,
    pub title: String,
    pub body: String,
    /// A system notification makes the system's sound.
    pub sound: bool,
}

/// The words a notification uses (localized by the caller).
pub struct Words<'a> {
    /// A chat without a title yet ("New conversation").
    pub untitled: &'a str,
    /// The neutral line under a ready answer ("Answer ready").
    pub ready: &'a str,
    /// The title of a failed turn ("The answer didn't finish").
    pub failed: &'a str,
}

/// The notification for `chat_id`, titled `chat_title`. Only the title and
/// a fixed line: no message content.
pub fn notification(
    kind: NotificationKind,
    chat_id: &str,
    chat_title: Option<&str>,
    words: &Words<'_>,
) -> Notification {
    let title = chat_title
        .map(str::trim)
        .filter(|t| !t.is_empty())
        .unwrap_or(words.untitled);
    let title = truncate(title, MAX_TITLE);
    let (title, body) = match kind {
        NotificationKind::Ready => (title, words.ready.to_string()),
        NotificationKind::Failed => (words.failed.to_string(), title),
    };
    Notification {
        id: identifier(chat_id),
        title,
        body,
        sound: false,
    }
}

fn truncate(s: &str, max: usize) -> String {
    if s.chars().count() <= max {
        return s.to_string();
    }
    let mut out: String = s.chars().take(max - 1).collect();
    out.push('\u{2026}');
    out
}

// ── Channel messages ─────────────────────────────────────────────────────

/// The words a channel notification uses (localized by the caller).
pub struct ChannelWords<'a> {
    /// "{author} in {channel}", for `author` and `channel`.
    pub title_in: &'a dyn Fn(&str, &str) -> String,
    /// "New message".
    pub message: &'a str,
    /// "Mentioned you".
    pub mention: &'a str,
    /// Someone the server did not name.
    pub unknown: &'a str,
}

/// A channel message's notification: who posted where, and whether it
/// mentions the user, never the message. One per channel: a newer one
/// replaces it.
pub fn channel_notification(
    channel_id: &str,
    author: &str,
    channel_title: &str,
    mention: bool,
    words: &ChannelWords<'_>,
) -> Notification {
    let author = Some(author.trim())
        .filter(|a| !a.is_empty())
        .unwrap_or(words.unknown);
    let channel = channel_title.trim();
    // A direct message is named by who wrote it.
    let title = if channel.is_empty() {
        author.to_string()
    } else {
        (words.title_in)(author, channel)
    };
    Notification {
        id: channel_identifier(channel_id),
        title: truncate(&title, MAX_TITLE),
        body: if mention {
            words.mention
        } else {
            words.message
        }
        .to_string(),
        sound: false,
    }
}

const CHANNEL_PREFIX: &str = "channel:";

/// The request identifier for a channel's notification.
pub fn channel_identifier(channel_id: &str) -> String {
    format!("{CHANNEL_PREFIX}{channel_id}")
}

/// The channel a clicked notification opens.
pub fn channel_for(identifier: &str) -> Option<String> {
    identifier
        .strip_prefix(CHANNEL_PREFIX)
        .filter(|id| valid_id(id))
        .map(str::to_string)
}

const PREFIX: &str = "chat:";

/// The request identifier for a chat's notification.
pub fn identifier(chat_id: &str) -> String {
    format!("{PREFIX}{chat_id}")
}

/// The chat a clicked notification opens, an answer's or a waiting
/// prompt's; `None` for identifiers this app did not write (they are as
/// untrusted as a link).
pub fn chat_for(identifier: &str) -> Option<String> {
    identifier
        .strip_prefix(PREFIX)
        .or_else(|| identifier.strip_prefix(WAITING_PREFIX))
        .filter(|id| valid_id(id))
        .map(str::to_string)
}

// ── Waiting prompts ──────────────────────────────────────────────────────

/// Copies the core's `kWaitingAlertGrace` (`notification_policy.dart`).
pub const WAITING_GRACE: Duration = Duration::from_secs(10);

const WAITING_PREFIX: &str = "waiting:";

/// The request identifier for a chat's waiting notification: its own, so
/// an answer's notification for the chat neither replaces it nor goes with
/// it.
pub fn waiting_identifier(chat_id: &str) -> String {
    format!("{WAITING_PREFIX}{chat_id}")
}

/// The chat `request` waits on the user in, when it alerts: an approval or
/// a question a run stops for (a LibreChat pause's cards too), as the phone
/// alerts for, named with its chat (`detail.chatId`). A plain confirmation,
/// an MCP App's own question and a model switch don't, nor does a question
/// that names no chat.
pub fn waiting_chat(request: &UiRequest) -> Option<String> {
    match request.kind {
        UiRequestKind::ToolApproval
        | UiRequestKind::InputPrompt
        | UiRequestKind::McpApproval
        | UiRequestKind::HermesDecision
        | UiRequestKind::HermesClarify
        | UiRequestKind::HermesSudo
        | UiRequestKind::HermesSecret
        | UiRequestKind::LibreChatToolCall
        | UiRequestKind::LibreChatQuestion => {}
        _ => return None,
    }
    request
        .detail
        .get("chatId")
        .and_then(serde_json::Value::as_str)
        .filter(|id| valid_id(id))
        .map(str::to_string)
}

/// The words a waiting notification uses (localized by the caller).
pub struct WaitingWords<'a> {
    /// A chat without a title yet ("New conversation").
    pub untitled: &'a str,
    /// The line under it ("Waiting for your answer").
    pub waiting: &'a str,
}

/// The notification for a question waiting in `chat_id`, titled
/// `chat_title`: the chat and a fixed line, never what is asked.
pub fn waiting_notification(
    chat_id: &str,
    chat_title: Option<&str>,
    words: &WaitingWords<'_>,
) -> Notification {
    let title = chat_title
        .map(str::trim)
        .filter(|t| !t.is_empty())
        .unwrap_or(words.untitled);
    Notification {
        id: waiting_identifier(chat_id),
        title: truncate(title, MAX_TITLE),
        body: words.waiting.to_string(),
        sound: false,
    }
}

/// What the core is asked about a waiting chat's alert
/// (`notifications.route`): whether the app is in front, and whether the
/// chat is on screen, which holds the alert back.
pub fn waiting_route(chat_id: &str, on_screen: &OnScreen) -> NotificationRouteParams {
    NotificationRouteParams {
        kind: NotifyKind::Waiting,
        foreground: on_screen.app_active,
        viewing: on_screen.shows(chat_id),
        alert: true,
        mention: false,
        direct: false,
    }
}

/// The questions waiting on the user, from `ui.request` to `ui.settled`.
/// Each alerts once, [`WAITING_GRACE`] after it was asked, if still open; a
/// chat's alert stands for the questions it was shown for, and goes when
/// the last of them settles.
#[derive(Default)]
pub struct Waiting {
    /// Open questions that alert, by request: their chat.
    open: HashMap<String, String>,
    /// Open questions whose grace ran out, while the core is asked about
    /// their alert.
    routing: HashSet<String>,
    /// The open questions each chat's alert was shown for, by chat.
    shown: HashMap<String, HashSet<String>>,
    /// Open questions told by `notifications.waiting` (an Open WebUI chat's),
    /// not asked as a `ui.request`.
    told: HashSet<String>,
    /// The questions that came due while the other way's question for their
    /// chat was routed, by that route: its answer is theirs too.
    joined: HashMap<String, Vec<String>>,
    /// Told questions the daemon has not put again since the last
    /// [`Waiting::recheck`], and which check that is.
    unconfirmed: HashSet<String>,
    check: u64,
    /// Which daemon session the questions are of ([`Waiting::reset`]): a
    /// grace that started in an earlier one raises nothing.
    generation: u64,
}

impl Waiting {
    /// `request` was asked: its chat, to alert in after the grace, when it
    /// alerts and was not asked already.
    pub fn opened(&mut self, request: &UiRequest) -> Option<String> {
        let chat = waiting_chat(request)?;
        self.open_in(&request.request_id, chat)
    }

    /// `notice` told an Open WebUI chat began waiting: its chat, to alert in
    /// after the grace as for a question, when it was not told already. Its
    /// key stands for the question from now on.
    pub fn told(&mut self, notice: &WaitingNotice) -> Option<String> {
        if !notice.open || !valid_id(&notice.chat_id) {
            return None;
        }
        self.unconfirmed.remove(&notice.key);
        let chat = self.open_in(&notice.key, notice.chat_id.clone())?;
        self.told.insert(notice.key.clone());
        Some(chat)
    }

    fn open_in(&mut self, request_id: &str, chat: String) -> Option<String> {
        if self.open.contains_key(request_id) {
            return None;
        }
        self.open.insert(request_id.to_string(), chat.clone());
        Some(chat)
    }

    /// Events were lost in this session (a close among them, maybe): every
    /// told question waits to be put again, as the daemon does when the
    /// subscription is sent again. The check, for [`Waiting::rechecked`].
    pub fn recheck(&mut self) -> u64 {
        self.check += 1;
        self.unconfirmed = self.told.clone();
        self.check
    }

    /// The subscription sent for `check` was answered, after everything it
    /// put again: the told questions it did not put are over. Their chats'
    /// alerts to take back, when nothing else holds them.
    pub fn rechecked(&mut self, check: u64) -> Vec<String> {
        if check != self.check {
            return Vec::new();
        }
        let mut over: Vec<String> = self.unconfirmed.drain().collect();
        over.sort();
        over.iter().filter_map(|key| self.settled(key)).collect()
    }

    /// The daemon session a grace starting now belongs to.
    pub fn generation(&self) -> u64 {
        self.generation
    }

    /// The grace that started in `generation` ran out for `request_id`: its
    /// chat, to ask the core about an alert in, when it is still open and
    /// has not been asked about.
    pub fn due(&mut self, request_id: &str, generation: u64) -> Option<String> {
        if generation != self.generation {
            return None;
        }
        let chat = self.open.get(request_id)?.clone();
        let told = self.told.contains(request_id);
        if let Some(shown) = self.shown.get_mut(&chat) {
            // The chat's alert shows for a question the other way came by (a
            // `ui.request` and `notifications.waiting` for one chat): this one
            // joins it, so the chat alerts once.
            if shown.iter().any(|r| self.told.contains(r) != told) {
                shown.insert(request_id.to_string());
                return None;
            }
            if shown.contains(request_id) {
                return None;
            }
        }
        // The other way's question for the chat is being routed: this one
        // takes that answer, so the chat alerts once.
        if let Some(route) = self
            .routing
            .iter()
            .find(|r| self.open.get(*r) == Some(&chat) && self.told.contains(*r) != told)
            .cloned()
        {
            self.joined
                .entry(route)
                .or_default()
                .push(request_id.to_string());
            return None;
        }
        if !self.routing.insert(request_id.to_string()) {
            return None;
        }
        Some(chat)
    }

    /// The core answered about `request_id`'s alert, asked in `generation`,
    /// which `shows` (a banner or a notification) or not: whether the
    /// question is still open, to present the answer. One answered meanwhile
    /// shows nothing, nor does an answer from an earlier daemon session.
    pub fn routed(&mut self, request_id: &str, generation: u64, shows: bool) -> bool {
        if generation != self.generation || !self.routing.remove(request_id) {
            return false;
        }
        let joined = self.joined.remove(request_id).unwrap_or_default();
        let still: Vec<String> = std::iter::once(request_id.to_string())
            .chain(joined)
            .filter(|r| self.open.contains_key(r))
            .collect();
        let Some(chat) = still.first().and_then(|r| self.open.get(r)).cloned() else {
            return false;
        };
        if shows {
            self.shown.entry(chat).or_default().extend(still);
        }
        true
    }

    /// The core could not be asked about `request_id`'s alert in
    /// `generation`: forgotten, so the daemon asking it again (it does when a
    /// window subscribes, a reconnect too) starts its grace again.
    pub fn failed(&mut self, request_id: &str, generation: u64) {
        if generation == self.generation && self.routing.remove(request_id) {
            for r in std::iter::once(request_id.to_string())
                .chain(self.joined.remove(request_id).unwrap_or_default())
            {
                self.open.remove(&r);
                self.told.remove(&r);
            }
        }
    }

    /// Whether the notification `identifier` may still be delivered under
    /// `settings`: a chat's waiting notification only while a question it
    /// was shown for is open (not one settled while the system asked for
    /// permission to notify, or while it was posted), and while the user
    /// still wants waiting chats in Notification Center.
    pub fn wanted(&self, identifier: &str, settings: &NotificationSettingsDto) -> bool {
        match identifier.strip_prefix(WAITING_PREFIX) {
            Some(chat) => {
                self.shown.contains_key(chat)
                    && settings.enabled
                    && settings.system
                    && settings.waiting
            }
            None => true,
        }
    }

    /// Another daemon session took over: its questions start afresh (it
    /// asks those still open again), and the alerts this one showed are to
    /// be taken back (no `ui.settled` comes for them).
    pub fn reset(&mut self) -> Vec<String> {
        self.open.clear();
        self.routing.clear();
        self.told.clear();
        self.joined.clear();
        self.unconfirmed.clear();
        self.generation += 1;
        let mut shown: Vec<String> = self
            .shown
            .drain()
            .map(|(chat, _)| waiting_identifier(&chat))
            .collect();
        shown.sort();
        shown
    }

    /// `request_id` settled: its chat's alert, to take back, when no other
    /// question it was shown for still waits.
    pub fn settled(&mut self, request_id: &str) -> Option<String> {
        let chat = self.open.remove(request_id)?;
        // A route others joined stays out for them.
        if !self.joined.contains_key(request_id) {
            self.routing.remove(request_id);
        }
        self.told.remove(request_id);
        self.unconfirmed.remove(request_id);
        let questions = self.shown.get_mut(&chat)?;
        if !questions.remove(request_id) || !questions.is_empty() {
            return None;
        }
        self.shown.remove(&chat);
        Some(waiting_identifier(&chat))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const WORDS: Words<'static> = Words {
        untitled: "New conversation",
        ready: "Answer ready",
        failed: "The answer didn't finish",
    };

    fn screen(main_key: bool, main: Option<&str>, qa_key: bool, qa: Option<&str>) -> OnScreen {
        OnScreen {
            app_active: main_key || qa_key,
            main_key,
            main_chat: main.map(String::from),
            quick_ask_key: qa_key,
            quick_ask_chat: qa.map(String::from),
            main_channel: None,
        }
    }

    #[test]
    fn a_channel_is_on_screen_only_in_the_key_main_window() {
        let mut on_screen = screen(true, None, false, None);
        on_screen.main_channel = Some("c1".into());
        assert!(on_screen.shows_channel("c1"));
        assert!(!on_screen.shows_channel("c2"));
        on_screen.main_key = false;
        assert!(!on_screen.shows_channel("c1"));
        let title_in = |a: &str, c: &str| format!("{a} in {c}");
        let words = ChannelWords {
            title_in: &title_in,
            message: "New message",
            mention: "Mentioned you",
            unknown: "Unknown",
        };
        let n = channel_notification("c1", "Juniper", "garden-club", false, &words);
        assert_eq!(n.title, "Juniper in garden-club");
        assert_eq!(n.body, "New message");
        assert_eq!(channel_for(&n.id), Some("c1".into()));
        let dm = channel_notification("d1", "", "", true, &words);
        assert_eq!(
            (dm.title.as_str(), dm.body.as_str()),
            ("Unknown", "Mentioned you")
        );
        assert_eq!(channel_for("chat:c1"), None);
        assert_eq!(chat_for(&n.id), None);
    }

    #[test]
    fn a_chat_is_on_screen_in_the_key_window_that_shows_it() {
        // The chat in the key main window.
        assert!(screen(true, Some("c1"), false, None).shows("c1"));
        // Another chat, or the main window not key.
        assert!(!screen(true, Some("c2"), false, None).shows("c1"));
        assert!(!screen(false, Some("c1"), false, None).shows("c1"));
        // A new chat on screen (nothing stored selected).
        assert!(!screen(true, None, false, None).shows("c1"));
        // Quick Ask in front with that chat; hidden, it is not.
        assert!(screen(false, None, true, Some("q1")).shows("q1"));
        assert!(!screen(false, Some("c1"), true, Some("q1")).shows("c1"));
        assert!(!screen(false, None, false, Some("q1")).shows("q1"));
    }

    #[test]
    fn a_finished_turn_notifies_unless_its_answer_waits_in_the_outbox() {
        // The daemon hands a queued answer off with `ok` and `queued`.
        assert_eq!(Outcome::of(true, true), Outcome::Queued);
        assert_eq!(Outcome::of(true, false), Outcome::Answered);
        assert_eq!(Outcome::of(false, false), Outcome::Failed);
        assert_eq!(kind_for(Outcome::Queued), None);
        assert_eq!(kind_for(Outcome::Answered), Some(NotificationKind::Ready));
        assert_eq!(kind_for(Outcome::Failed), Some(NotificationKind::Failed));
    }

    #[test]
    fn says_the_title_and_a_neutral_line_never_the_answer() {
        let n = notification(
            NotificationKind::Ready,
            "c1",
            Some("Trip to Lisbon"),
            &WORDS,
        );
        assert_eq!(n.title, "Trip to Lisbon");
        assert_eq!(n.body, "Answer ready");
        assert_eq!(n.id, "chat:c1");

        let f = notification(
            NotificationKind::Failed,
            "c1",
            Some("Trip to Lisbon"),
            &WORDS,
        );
        assert_eq!(f.title, "The answer didn't finish");
        assert_eq!(f.body, "Trip to Lisbon");

        let untitled = notification(NotificationKind::Ready, "c2", Some("  "), &WORDS);
        assert_eq!(untitled.title, "New conversation");
        let none = notification(NotificationKind::Ready, "c2", None, &WORDS);
        assert_eq!(none.title, "New conversation");

        let long = "x".repeat(MAX_TITLE + 30);
        let cut = notification(NotificationKind::Ready, "c3", Some(&long), &WORDS);
        assert_eq!(cut.title.chars().count(), MAX_TITLE);
        assert!(cut.title.ends_with('\u{2026}'));
    }

    fn asked(id: &str, kind: UiRequestKind, chat: Option<&str>) -> UiRequest {
        let mut detail = serde_json::json!({});
        if let Some(chat) = chat {
            detail["chatId"] = chat.into();
        }
        UiRequest {
            request_id: id.into(),
            kind,
            message_code: "hermes.approval".into(),
            message_args: Default::default(),
            detail,
            timeout_ms: None,
            default_choice: "deny".into(),
            input_type: None,
            options: None,
        }
    }

    #[test]
    fn a_question_a_run_waits_on_alerts_in_its_chat() {
        for kind in [
            UiRequestKind::ToolApproval,
            UiRequestKind::InputPrompt,
            UiRequestKind::McpApproval,
            UiRequestKind::HermesDecision,
            UiRequestKind::HermesClarify,
            UiRequestKind::HermesSudo,
            UiRequestKind::HermesSecret,
        ] {
            let request = asked("r1", kind, Some("local:hermes_s1"));
            assert_eq!(waiting_chat(&request), Some("local:hermes_s1".into()));
        }
        // A LibreChat run paused on a tool call or a question.
        let librechat = "6f1d2c3b-4a5e-4b7c-8d9e-0a1b2c3d4e5f";
        for kind in [
            UiRequestKind::LibreChatToolCall,
            UiRequestKind::LibreChatQuestion,
        ] {
            let request = asked("r1", kind, Some(librechat));
            assert_eq!(waiting_chat(&request), Some(librechat.into()));
        }
        // One that names no chat, or not a run waiting on the user.
        assert_eq!(
            waiting_chat(&asked("r1", UiRequestKind::HermesDecision, None)),
            None
        );
        for kind in [
            UiRequestKind::Confirm,
            UiRequestKind::McpAppToolCall,
            UiRequestKind::McpAppOpenLink,
            UiRequestKind::HermesModelSwitch,
        ] {
            assert_eq!(waiting_chat(&asked("r1", kind, Some("c1"))), None);
        }
        assert_eq!(
            waiting_chat(&asked("r1", UiRequestKind::HermesSudo, Some("../x"))),
            None
        );
    }

    /// `request_id`'s grace ran out and the core answered: its alert shows.
    fn alerted(waiting: &mut Waiting, request_id: &str) {
        assert!(waiting.due(request_id, waiting.generation()).is_some());
        assert!(waiting.routed(request_id, waiting.generation(), true));
    }

    /// Whether `identifier` may be delivered with every switch on.
    fn wanted(waiting: &Waiting, identifier: &str) -> bool {
        waiting.wanted(
            identifier,
            &crate::stores::notifications::desktop_defaults(),
        )
    }

    #[test]
    fn a_waiting_prompt_alerts_once_after_the_grace_and_is_taken_back() {
        let mut waiting = Waiting::default();
        let request = asked("r1", UiRequestKind::HermesClarify, Some("c1"));
        assert_eq!(waiting.opened(&request), Some("c1".into()));
        // Asked again (a window connected): one alert still.
        assert_eq!(waiting.opened(&request), None);
        assert_eq!(waiting.due("r1", waiting.generation()), Some("c1".into()));
        assert_eq!(waiting.due("r1", waiting.generation()), None);
        assert!(waiting.routed("r1", waiting.generation(), true));
        assert_eq!(waiting.due("r1", waiting.generation()), None);
        assert_eq!(waiting.settled("r1"), Some(waiting_identifier("c1")));
        assert_eq!(waiting.settled("r1"), None);

        // Answered within the grace: nothing to raise or take back.
        let quick = asked("r2", UiRequestKind::HermesSudo, Some("c1"));
        waiting.opened(&quick);
        assert_eq!(waiting.settled("r2"), None);
        assert_eq!(waiting.due("r2", waiting.generation()), None);
    }

    #[test]
    fn a_chats_alert_stays_while_a_question_it_was_shown_for_waits() {
        let mut waiting = Waiting::default();
        waiting.opened(&asked("r1", UiRequestKind::HermesDecision, Some("c1")));
        waiting.opened(&asked("r2", UiRequestKind::HermesClarify, Some("c1")));
        alerted(&mut waiting, "r1");
        alerted(&mut waiting, "r2");
        // Either settling first leaves the alert for the other.
        assert_eq!(waiting.settled("r2"), None);
        assert!(wanted(&waiting, &waiting_identifier("c1")));
        assert_eq!(waiting.settled("r1"), Some(waiting_identifier("c1")));
        // One still within its grace does not hold the alert.
        waiting.opened(&asked("r3", UiRequestKind::HermesDecision, Some("c2")));
        waiting.opened(&asked("r4", UiRequestKind::HermesClarify, Some("c2")));
        alerted(&mut waiting, "r4");
        assert_eq!(waiting.settled("r4"), Some(waiting_identifier("c2")));
    }

    #[test]
    fn a_chats_alert_goes_with_its_question_when_a_later_one_was_held_back() {
        let mut waiting = Waiting::default();
        waiting.opened(&asked("r1", UiRequestKind::HermesDecision, Some("c1")));
        waiting.opened(&asked("r2", UiRequestKind::HermesClarify, Some("c1")));
        alerted(&mut waiting, "r1");
        // The chat came on screen: the core holds r2's alert back.
        waiting.due("r2", waiting.generation());
        assert!(waiting.routed("r2", waiting.generation(), false));
        assert_eq!(waiting.settled("r1"), Some(waiting_identifier("c1")));
        assert_eq!(waiting.settled("r2"), None);
    }

    fn told(key: &str, chat: &str, open: bool) -> WaitingNotice {
        WaitingNotice {
            key: key.into(),
            chat_id: chat.into(),
            open,
        }
    }

    #[test]
    fn an_open_webui_chat_told_waiting_alerts_as_a_question_does() {
        let mut waiting = Waiting::default();
        assert_eq!(
            waiting.told(&told("k1", "tide-tables", true)),
            Some("tide-tables".into())
        );
        // Told again (a window subscribed): one alert still.
        assert_eq!(waiting.told(&told("k1", "tide-tables", true)), None);
        alerted(&mut waiting, "k1");
        assert!(wanted(&waiting, &waiting_identifier("tide-tables")));
        assert_eq!(
            waiting.settled("k1"),
            Some(waiting_identifier("tide-tables"))
        );
        // Its close is not an opening, and a chat id that is not one is not
        // alerted in.
        assert_eq!(waiting.told(&told("k2", "tide-tables", false)), None);
        assert_eq!(waiting.told(&told("k3", "../x", true)), None);
    }

    #[test]
    fn a_chat_waiting_by_both_routes_alerts_once() {
        let mut waiting = Waiting::default();
        waiting.opened(&asked("r1", UiRequestKind::McpApproval, Some("c1")));
        waiting.told(&told("k1", "c1", true));
        alerted(&mut waiting, "r1");
        // Its alert shows already: the other route's question joins it
        // without a second one.
        assert_eq!(waiting.due("k1", waiting.generation()), None);
        assert_eq!(waiting.settled("r1"), None);
        assert!(wanted(&waiting, &waiting_identifier("c1")));
        assert_eq!(waiting.settled("k1"), Some(waiting_identifier("c1")));
        // Two of the same route still alert each, as before.
        waiting.opened(&asked("r2", UiRequestKind::McpApproval, Some("c2")));
        waiting.opened(&asked("r3", UiRequestKind::HermesClarify, Some("c2")));
        alerted(&mut waiting, "r2");
        assert!(waiting.due("r3", waiting.generation()).is_some());
    }

    #[test]
    fn a_question_due_while_the_other_routes_is_routed_joins_that_route() {
        let mut waiting = Waiting::default();
        waiting.opened(&asked("r1", UiRequestKind::McpApproval, Some("c1")));
        waiting.told(&told("k1", "c1", true));
        let now = waiting.generation();
        assert!(waiting.due("r1", now).is_some());
        // Due before r1's route answers: no route of its own.
        assert_eq!(waiting.due("k1", now), None);
        assert!(waiting.routed("r1", now, true));
        assert_eq!(waiting.settled("r1"), None);
        assert_eq!(waiting.settled("k1"), Some(waiting_identifier("c1")));

        // The question it joined settles while routed: the answer still
        // shows the chat's alert, for the one that waits.
        waiting.opened(&asked("r2", UiRequestKind::McpApproval, Some("c2")));
        waiting.told(&told("k2", "c2", true));
        waiting.due("r2", now);
        waiting.due("k2", now);
        waiting.settled("r2");
        assert!(waiting.routed("r2", now, true));
        assert!(wanted(&waiting, &waiting_identifier("c2")));
        // Its route failing forgets them both, to be put again.
        waiting.opened(&asked("r3", UiRequestKind::McpApproval, Some("c3")));
        waiting.told(&told("k3", "c3", true));
        waiting.due("r3", now);
        waiting.due("k3", now);
        waiting.failed("r3", now);
        assert_eq!(waiting.told(&told("k3", "c3", true)), Some("c3".into()));
    }

    #[test]
    fn after_a_gap_the_chats_put_again_are_all_that_still_wait() {
        let mut waiting = Waiting::default();
        waiting.told(&told("k1", "c1", true));
        waiting.told(&told("k2", "c2", true));
        alerted(&mut waiting, "k1");
        alerted(&mut waiting, "k2");
        waiting.opened(&asked("r1", UiRequestKind::McpApproval, Some("c3")));
        let check = waiting.recheck();
        // The subscription sent again puts k1 again; k2's close was lost.
        assert_eq!(waiting.told(&told("k1", "c1", true)), None);
        assert_eq!(waiting.rechecked(check), vec![waiting_identifier("c2")]);
        assert!(wanted(&waiting, &waiting_identifier("c1")));
        assert!(!wanted(&waiting, &waiting_identifier("c2")));
        // A question is not this event's to settle.
        assert!(waiting.due("r1", waiting.generation()).is_some());
        // An answer to an older check settles nothing.
        let older = waiting.recheck();
        let _newer = waiting.recheck();
        assert!(waiting.rechecked(older).is_empty());
    }

    #[test]
    fn a_waiting_chat_on_screen_is_asked_about_as_viewed() {
        let screen = screen(true, Some("c1"), false, None);
        let on = waiting_route("c1", &screen);
        assert_eq!(on.kind, NotifyKind::Waiting);
        assert!(on.viewing && on.foreground);
        assert!(!waiting_route("c2", &screen).viewing);
    }

    #[test]
    fn a_question_answered_while_its_alert_is_routed_shows_nothing() {
        let mut waiting = Waiting::default();
        waiting.opened(&asked("r1", UiRequestKind::McpApproval, Some("c1")));
        waiting.due("r1", waiting.generation());
        assert_eq!(waiting.settled("r1"), None);
        assert!(!waiting.routed("r1", waiting.generation(), true));
        assert!(!wanted(&waiting, &waiting_identifier("c1")));
        assert!(!waiting.routed("r9", waiting.generation(), true));
    }

    #[test]
    fn a_question_the_core_could_not_be_asked_about_is_asked_again() {
        let mut waiting = Waiting::default();
        let request = asked("r1", UiRequestKind::HermesSudo, Some("c1"));
        waiting.opened(&request);
        waiting.due("r1", waiting.generation());
        waiting.failed("r1", waiting.generation());
        assert!(!waiting.routed("r1", waiting.generation(), true));
        // The daemon puts it again: a new grace, and an alert.
        assert_eq!(waiting.opened(&request), Some("c1".into()));
        alerted(&mut waiting, "r1");
        assert!(wanted(&waiting, &waiting_identifier("c1")));
    }

    #[test]
    fn a_waiting_notification_is_delivered_only_while_its_question_shows() {
        let mut waiting = Waiting::default();
        waiting.opened(&asked("r1", UiRequestKind::HermesSudo, Some("c1")));
        alerted(&mut waiting, "r1");
        assert!(wanted(&waiting, &waiting_identifier("c1")));
        // Settled while the system asked for permission to notify.
        waiting.settled("r1");
        assert!(!wanted(&waiting, &waiting_identifier("c1")));
        // Anything else is not this tracker's to hold back.
        assert!(wanted(&waiting, &identifier("c1")));
    }

    #[test]
    fn a_new_daemon_session_takes_back_every_waiting_alert() {
        let mut waiting = Waiting::default();
        waiting.opened(&asked("r1", UiRequestKind::HermesSudo, Some("c1")));
        waiting.opened(&asked("r2", UiRequestKind::McpApproval, Some("c2")));
        waiting.opened(&asked("r3", UiRequestKind::McpApproval, Some("c3")));
        let before = waiting.generation();
        alerted(&mut waiting, "r1");
        waiting.due("r3", before);
        assert_eq!(waiting.reset(), vec![waiting_identifier("c1")]);
        assert!(!wanted(&waiting, &waiting_identifier("c1")));
        // The old session's route answer and timer raise nothing.
        assert!(!waiting.routed("r3", before, true));
        waiting.opened(&asked("r2", UiRequestKind::McpApproval, Some("c2")));
        assert_eq!(waiting.due("r2", before), None);
        assert_eq!(waiting.due("r2", waiting.generation()), Some("c2".into()));
        // r2's route from the old session completes only now, while the new
        // session's is out: it neither takes that route nor forgets r2.
        assert!(!waiting.routed("r2", before, false));
        waiting.failed("r2", before);
        assert!(waiting.routed("r2", waiting.generation(), true));
        assert!(wanted(&waiting, &waiting_identifier("c2")));
    }

    #[test]
    fn a_waiting_notification_waits_on_the_switches_until_it_is_delivered() {
        let mut waiting = Waiting::default();
        waiting.opened(&asked("r1", UiRequestKind::HermesSudo, Some("c1")));
        alerted(&mut waiting, "r1");
        let on = crate::stores::notifications::desktop_defaults();
        let id = waiting_identifier("c1");
        assert!(waiting.wanted(&id, &on));
        // Turned off after the core chose Notification Center, while macOS
        // asked for permission: nothing is delivered.
        for off in [
            NotificationSettingsDto {
                waiting: false,
                ..on.clone()
            },
            NotificationSettingsDto {
                system: false,
                ..on.clone()
            },
            NotificationSettingsDto {
                enabled: false,
                ..on.clone()
            },
        ] {
            assert!(!waiting.wanted(&id, &off));
            // Not this switch's to hold back.
            assert!(waiting.wanted(&identifier("c1"), &off));
        }
    }

    #[test]
    fn says_the_chat_and_the_waiting_line_and_opens_the_chat() {
        let words = WaitingWords {
            untitled: "New conversation",
            waiting: "Waiting for your answer",
        };
        let n = waiting_notification("c1", Some("Seed swap"), &words);
        assert_eq!(n.title, "Seed swap");
        assert_eq!(n.body, "Waiting for your answer");
        assert_eq!(chat_for(&n.id), Some("c1".into()));
        assert_ne!(n.id, identifier("c1"));
        let untitled = waiting_notification("c2", None, &words);
        assert_eq!(untitled.title, "New conversation");
    }

    #[test]
    fn a_click_opens_only_the_chats_this_app_named() {
        assert_eq!(chat_for(&identifier("c1")), Some("c1".into()));
        assert_eq!(chat_for("chat:local:abc"), Some("local:abc".into()));
        assert_eq!(chat_for("chat:../x"), None);
        assert_eq!(chat_for("other:c1"), None);
        assert_eq!(chat_for("chat:"), None);
    }
}
