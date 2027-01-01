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
    /// A window that draws banners is on screen: the main or the setup one,
    /// not Quick Ask.
    pub banner_seen: bool,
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
    /// The chat whose question the window in front shows the card of, whatever
    /// else that window shows.
    pub card_chat: Option<String>,
}

impl OnScreen {
    /// Whether the app is in front, for an alert the user is `viewing` the
    /// subject of or not: active, and with a window a banner can be seen in.
    /// With the main window closed to the menu bar it can stay active.
    pub fn in_front(&self, viewing: bool) -> bool {
        self.app_active && (viewing || self.banner_seen)
    }

    /// Whether `chat_id` is in front of the user.
    pub fn shows(&self, chat_id: &str) -> bool {
        (self.main_key && self.main_chat.as_deref() == Some(chat_id))
            || (self.quick_ask_key && self.quick_ask_chat.as_deref() == Some(chat_id))
    }

    /// Whether what waits in `chat_id` is in front of the user: the chat, or the
    /// question's card under something else.
    pub fn shows_waiting(&self, chat_id: &str) -> bool {
        self.shows(chat_id) || self.card_chat.as_deref() == Some(chat_id)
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
    /// Stopped before anything of it came: there is no answer.
    StoppedEmpty,
}

impl Outcome {
    pub fn of(finished: &conduit_protocol::TurnFinished) -> Self {
        if finished.queued || finished.held {
            Self::Queued
        } else if finished.stopped_empty {
            Self::StoppedEmpty
        } else if finished.ok {
            Self::Answered
        } else {
            Self::Failed
        }
    }
}

/// Which notification a `turn.finished` would get. A queued answer gets
/// none: nothing is ready until it goes out, and its own turn ends then. Nor
/// does one that was stopped before anything of it came.
/// Whether it goes out, and how, is the core's decision.
pub fn kind_for(outcome: Outcome) -> Option<NotificationKind> {
    match outcome {
        Outcome::Answered => Some(NotificationKind::Ready),
        Outcome::Failed => Some(NotificationKind::Failed),
        Outcome::Queued | Outcome::StoppedEmpty => None,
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
    /// What the chat it opens is called, where that is known: neither the title nor
    /// the body says whether it is a name or a line of the app's.
    pub chat_name: Option<String>,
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
    let chat_name = chat_name(chat_title);
    let title = (chat_name.clone()).unwrap_or_else(|| words.untitled.to_string());
    let (title, body) = match kind {
        NotificationKind::Ready => (title, words.ready.to_string()),
        NotificationKind::Failed => (words.failed.to_string(), title),
    };
    Notification {
        id: identifier(chat_id),
        title,
        body,
        chat_name,
        sound: false,
    }
}

/// A chat's title as a notification says it.
fn chat_name(title: Option<&str>) -> Option<String> {
    let title = title.map(str::trim).filter(|t| !t.is_empty());
    title.map(|t| truncate(t, MAX_TITLE))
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
        chat_name: None,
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

/// The chat of a waiting notification's `identifier`; none of another's.
pub fn waiting_chat_of(identifier: &str) -> Option<&str> {
    identifier.strip_prefix(WAITING_PREFIX)
}

/// The chat `request` waits on the user in, when it alerts: an approval or
/// a question a run stops for (a LibreChat pause's cards too), as the phone
/// alerts for, named with its chat (`detail.chatId`). A confirmation does
/// too, and an MCP App's own question: its page can ask while Quick Ask, which
/// has it, is hidden. A model switch doesn't, nor does a question that names
/// no chat.
pub fn waiting_chat(request: &UiRequest) -> Option<String> {
    match request.kind {
        UiRequestKind::Confirm
        | UiRequestKind::ToolApproval
        | UiRequestKind::InputPrompt
        | UiRequestKind::McpApproval
        | UiRequestKind::McpAppToolCall
        | UiRequestKind::McpAppOpenLink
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
    let chat_name = chat_name(chat_title);
    Notification {
        id: waiting_identifier(chat_id),
        title: (chat_name.clone()).unwrap_or_else(|| words.untitled.to_string()),
        body: words.waiting.to_string(),
        chat_name,
        sound: false,
    }
}

/// What the core is asked about a waiting chat's alert
/// (`notifications.route`): whether the app is in front, and whether the
/// chat or its question's card is on screen, which holds the alert back.
pub fn waiting_route(chat_id: &str, on_screen: &OnScreen) -> NotificationRouteParams {
    let viewing = on_screen.shows_waiting(chat_id);
    NotificationRouteParams {
        kind: NotifyKind::Waiting,
        foreground: on_screen.in_front(viewing),
        viewing,
        alert: true,
        mention: false,
        direct: false,
    }
}

/// The questions waiting on the user, from `ui.request` to `ui.settled`.
/// Each alerts once, [`WAITING_GRACE`] after it was asked, if still open, or
/// once its chat is left when that was on screen then; a chat's alert stands
/// for the questions it was shown for, and goes when the last of them
/// settles.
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
    /// The open questions whose alert the chat on screen held back, by
    /// request: the account they were asked for. They alert once the chat is
    /// left.
    held: HashMap<String, Option<String>>,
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

    /// The daemon session a grace starting now belongs to.
    pub fn generation(&self) -> u64 {
        self.generation
    }

    /// The open questions are in their chats of today (`now` gives a chat's id
    /// after `route.remap`), so that one chat's share an alert whichever id
    /// they were asked under. An alert that shows keeps the id it has, and its
    /// chat's others go by that.
    pub fn moved(&mut self, now: impl Fn(&str) -> String) {
        let shown: HashMap<String, String> =
            self.shown.keys().map(|c| (now(c), c.clone())).collect();
        for chat in self.open.values_mut() {
            let today = now(chat);
            *chat = shown.get(&today).cloned().unwrap_or(today);
        }
    }

    /// The alert `identifier` was not posted after all, as its chat was seen
    /// by then: its questions, asked for the account `raised_for`, are held
    /// back again.
    pub fn unposted(&mut self, identifier: &str, raised_for: &Option<String>) {
        let chat = waiting_chat_of(identifier);
        for request in chat.and_then(|c| self.shown.remove(c)).unwrap_or_default() {
            self.held.insert(request, raised_for.clone());
        }
    }

    /// The alert `identifier` was never shown, as macOS allows the app no
    /// notifications: it stands for no question, and the chat's next one alerts
    /// on its own. Whether `identifier` is a waiting chat's that counted as
    /// alerted.
    pub fn refused(&mut self, identifier: &str) -> bool {
        waiting_chat_of(identifier).is_some_and(|chat| self.shown.remove(chat).is_some())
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
    pub fn routed(&mut self, request_id: &str, generation: u64, shows: bool) -> Option<String> {
        let still = self.answered(request_id, generation);
        let chat = still.first().and_then(|r| self.open.get(r)).cloned()?;
        if shows {
            self.shown.entry(chat.clone()).or_default().extend(still);
        }
        Some(chat)
    }

    /// As [`Self::routed`], when the core showed nothing while the chat was
    /// on screen: the question, asked for the account `raised_for`, waits
    /// for the chat to be left ([`Self::left`]).
    pub fn held_back(
        &mut self,
        request_id: &str,
        generation: u64,
        raised_for: Option<String>,
    ) -> bool {
        let still = self.answered(request_id, generation);
        let open = !still.is_empty();
        self.held
            .extend(still.into_iter().map(|r| (r, raised_for.clone())));
        open
    }

    /// The route for `request_id`, asked in `generation`, is answered: the
    /// questions it was for that are still open.
    fn answered(&mut self, request_id: &str, generation: u64) -> Vec<String> {
        if generation != self.generation || !self.routing.remove(request_id) {
            return Vec::new();
        }
        let joined = self.joined.remove(request_id).unwrap_or_default();
        std::iter::once(request_id.to_string())
            .chain(joined)
            .filter(|r| self.open.contains_key(r))
            .collect()
    }

    /// Whether a question is held back, which [`Self::left`] may let go.
    pub fn holds(&self) -> bool {
        !self.held.is_empty()
    }

    /// The questions held back whose chat is not `seen` any more, to ask the
    /// core about again: each a request, its chat and the account it was
    /// asked for. One for each chat, which the chat's others join. `now`
    /// gives a chat's id after `route.remap`.
    pub fn left(
        &mut self,
        now: impl Fn(&str) -> String,
        seen: impl Fn(&str) -> bool,
    ) -> Vec<(String, String, Option<String>)> {
        self.moved(&now);
        let mut left: Vec<(String, String)> = self
            .held
            .keys()
            .filter_map(|r| Some((self.open.get(r)?.clone(), r.clone())))
            .filter(|(chat, _)| !seen(&now(chat)))
            .collect();
        left.sort();
        let mut routes: Vec<(String, String, Option<String>)> = Vec::new();
        for (chat, request) in left {
            let raised_for = self.held.remove(&request).flatten();
            match routes.last() {
                Some((route, routed, _)) if *routed == chat => {
                    self.joined.entry(route.clone()).or_default().push(request);
                }
                _ => {
                    if self.due(&request, self.generation).is_some() {
                        routes.push((request, chat, raised_for));
                    }
                }
            }
        }
        routes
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
        match waiting_chat_of(identifier) {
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
        self.held.clear();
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
        self.held.remove(request_id);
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
            banner_seen: main_key,
            main_key,
            main_chat: main.map(String::from),
            quick_ask_key: qa_key,
            quick_ask_chat: qa.map(String::from),
            main_channel: None,
            card_chat: None,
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
        let ends = |ok, queued, held, stopped_empty| {
            let finished = conduit_protocol::TurnFinished {
                chat_id: "c1".into(),
                message_id: "a1".into(),
                ok,
                code: None,
                queued,
                held,
                stopped_empty,
            };
            kind_for(Outcome::of(&finished))
        };
        assert_eq!(ends(true, true, false, false), None, "queued");
        assert_eq!(ends(true, false, true, false), None, "held");
        assert_eq!(ends(true, false, false, true), None, "stopped empty");
        let ready = Some(NotificationKind::Ready);
        assert_eq!(ends(true, false, false, false), ready);
        let failed = Some(NotificationKind::Failed);
        assert_eq!(ends(false, false, false, false), failed);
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
            UiRequestKind::Confirm,
            UiRequestKind::ToolApproval,
            UiRequestKind::InputPrompt,
            UiRequestKind::McpApproval,
            UiRequestKind::McpAppToolCall,
            UiRequestKind::McpAppOpenLink,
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
        let switch = asked("r1", UiRequestKind::HermesModelSwitch, Some("c1"));
        assert_eq!(waiting_chat(&switch), None);
        assert_eq!(
            waiting_chat(&asked("r1", UiRequestKind::HermesSudo, Some("../x"))),
            None
        );
    }

    /// `request_id`'s grace ran out and the core answered: its alert shows.
    fn alerted(waiting: &mut Waiting, request_id: &str) {
        assert!(waiting.due(request_id, waiting.generation()).is_some());
        assert!(
            waiting
                .routed(request_id, waiting.generation(), true)
                .is_some()
        );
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
        assert!(waiting.routed("r1", waiting.generation(), true).is_some());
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
        assert!(waiting.routed("r2", waiting.generation(), false).is_some());
        assert_eq!(waiting.settled("r1"), Some(waiting_identifier("c1")));
        assert_eq!(waiting.settled("r2"), None);
    }

    /// `request_id`'s grace ran out with its chat on screen.
    fn held(waiting: &mut Waiting, request_id: &str) {
        assert!(waiting.due(request_id, waiting.generation()).is_some());
        assert!(waiting.held_back(request_id, waiting.generation(), Some("a".into())));
    }

    /// What is asked about again now, with no chat's id moved and `seen` in
    /// front.
    fn left(waiting: &mut Waiting, seen: &str) -> Vec<(String, String)> {
        let routes = waiting.left(str::to_string, |chat| chat == seen);
        assert!(routes.iter().all(|r| r.2.as_deref() == Some("a")));
        routes.into_iter().map(|(r, chat, _)| (r, chat)).collect()
    }

    #[test]
    fn a_question_held_back_alerts_once_its_chat_is_not_seen() {
        let mut waiting = Waiting::default();
        waiting.opened(&asked("r1", UiRequestKind::HermesClarify, Some("c1")));
        waiting.told(&told("k1", "c1", true));
        held(&mut waiting, "r1");
        held(&mut waiting, "k1");
        assert!(waiting.holds());
        assert_eq!(left(&mut waiting, "c1"), []);
        // Both of the chat's questions share one alert.
        assert_eq!(left(&mut waiting, "c2"), [("k1".into(), "c1".into())]);
        assert_eq!(left(&mut waiting, "c2"), []);
        assert!(waiting.routed("k1", waiting.generation(), true).is_some());
        assert_eq!(waiting.settled("k1"), None);
        assert_eq!(waiting.settled("r1"), Some(waiting_identifier("c1")));
        // Seen and left again: it alerted already.
        assert!(!waiting.holds());
    }

    /// A chat's two questions, one asked under the id it had before: they
    /// share the alert, whether that is being routed or shows.
    #[test]
    fn a_chat_that_moved_alerts_once() {
        let now = |id: &str| if id == "local:1" { "c9" } else { id }.to_string();
        for shows in [false, true] {
            let mut waiting = Waiting::default();
            let generation = waiting.generation();
            waiting.opened(&asked("r1", UiRequestKind::HermesClarify, Some("local:1")));
            waiting.moved(str::to_string);
            assert_eq!(waiting.due("r1", generation), Some("local:1".into()));
            if shows {
                assert!(waiting.routed("r1", generation, true).is_some());
            }
            waiting.told(&told("k1", "c9", true));
            waiting.moved(now);
            assert_eq!(waiting.due("k1", generation), None, "shows: {shows}");
            if !shows {
                assert!(waiting.routed("r1", generation, true).is_some());
            }
            assert_eq!(waiting.settled("r1"), None);
            let shown = if shows { "local:1" } else { "c9" };
            assert_eq!(waiting.settled("k1"), Some(waiting_identifier(shown)));
        }
    }

    #[test]
    fn a_question_held_back_that_settled_or_moved_does_not_alert_for_the_old_chat() {
        let mut waiting = Waiting::default();
        waiting.opened(&asked("r1", UiRequestKind::HermesClarify, Some("c1")));
        held(&mut waiting, "r1");
        waiting.settled("r1");
        assert_eq!(left(&mut waiting, "c2"), []);

        // Its chat's id moves while it is on screen: not left.
        waiting.opened(&asked("r2", UiRequestKind::HermesClarify, Some("local:1")));
        held(&mut waiting, "r2");
        let now = |id: &str| if id == "local:1" { "c9" } else { id }.to_string();
        assert_eq!(waiting.left(now, |chat| chat == "c9"), []);
        let routes = waiting.left(now, |_| false);
        assert_eq!(routes, [("r2".into(), "c9".into(), Some("a".into()))]);
        assert!(waiting.routed("r2", waiting.generation(), true).is_some());
        assert!(wanted(&waiting, &waiting_identifier("c9")));

        // Another daemon session: its questions are asked anew.
        waiting.opened(&asked("r3", UiRequestKind::HermesClarify, Some("c3")));
        held(&mut waiting, "r3");
        waiting.reset();
        assert_eq!(left(&mut waiting, "c2"), []);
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
        assert!(waiting.routed("r1", now, true).is_some());
        assert_eq!(waiting.settled("r1"), None);
        assert_eq!(waiting.settled("k1"), Some(waiting_identifier("c1")));

        // The question it joined settles while routed: the answer still
        // shows the chat's alert, for the one that waits.
        waiting.opened(&asked("r2", UiRequestKind::McpApproval, Some("c2")));
        waiting.told(&told("k2", "c2", true));
        waiting.due("r2", now);
        waiting.due("k2", now);
        waiting.settled("r2");
        assert!(waiting.routed("r2", now, true).is_some());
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
    fn a_waiting_chat_on_screen_is_asked_about_as_viewed() {
        let screen = screen(true, Some("c1"), false, None);
        let on = waiting_route("c1", &screen);
        assert_eq!(on.kind, NotifyKind::Waiting);
        assert!(on.viewing && on.foreground);
        assert!(!waiting_route("c2", &screen).viewing);
    }

    /// Active, but with no window that draws banners: the core is told that
    /// the app isn't in front, and tells the system.
    #[test]
    fn the_app_is_in_front_only_with_a_window_that_shows_banners() {
        let asked = |screen: &OnScreen, chat: &str| {
            let route = waiting_route(chat, screen);
            (route.foreground, route.viewing)
        };
        // The main window behind another one of the app's.
        let mut screen = OnScreen {
            app_active: true,
            banner_seen: true,
            main_chat: Some("c1".into()),
            ..OnScreen::default()
        };
        assert_eq!(asked(&screen, "c1"), (true, false));
        // Closed to the menu bar.
        screen.banner_seen = false;
        assert_eq!(asked(&screen, "c1"), (false, false));
        // Quick Ask alone draws none; the chat it shows is seen there.
        screen.quick_ask_key = true;
        screen.quick_ask_chat = Some("c2".into());
        assert_eq!(asked(&screen, "c1"), (false, false));
        assert_eq!(asked(&screen, "c2"), (true, true));
        assert!(!screen.in_front(screen.shows_channel("ch1")));
    }

    #[test]
    fn a_question_answered_while_its_alert_is_routed_shows_nothing() {
        let mut waiting = Waiting::default();
        waiting.opened(&asked("r1", UiRequestKind::McpApproval, Some("c1")));
        waiting.due("r1", waiting.generation());
        assert_eq!(waiting.settled("r1"), None);
        assert!(waiting.routed("r1", waiting.generation(), true).is_none());
        assert!(!wanted(&waiting, &waiting_identifier("c1")));
        assert!(waiting.routed("r9", waiting.generation(), true).is_none());
    }

    #[test]
    fn a_question_the_core_could_not_be_asked_about_is_asked_again() {
        let mut waiting = Waiting::default();
        let request = asked("r1", UiRequestKind::HermesSudo, Some("c1"));
        waiting.opened(&request);
        waiting.due("r1", waiting.generation());
        waiting.failed("r1", waiting.generation());
        assert!(waiting.routed("r1", waiting.generation(), true).is_none());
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
        assert!(waiting.routed("r3", before, true).is_none());
        waiting.opened(&asked("r2", UiRequestKind::McpApproval, Some("c2")));
        assert_eq!(waiting.due("r2", before), None);
        assert_eq!(waiting.due("r2", waiting.generation()), Some("c2".into()));
        // r2's route from the old session completes only now, while the new
        // session's is out: it neither takes that route nor forgets r2.
        assert!(waiting.routed("r2", before, false).is_none());
        waiting.failed("r2", before);
        assert!(waiting.routed("r2", waiting.generation(), true).is_some());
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
