//! What alerts beyond a window's own views: the events followed for answers
//! and channel messages, and the questions a run waits on the user for.
//!
//! A question (`ui.request`, or an Open WebUI chat's told by
//! `notifications.waiting`) alerts as the phone's do: once it has waited
//! [`notify::WAITING_GRACE`] unanswered, routed by the core as a waiting
//! chat (`notifications.route`, which knows Waiting for You and whether the
//! chat on screen holds it back; it then alerts once that chat is left), and
//! its banner or notification goes when the questions it was shown for
//! settle (`ui.settled`).

use conduit_protocol::{
    NoticeLevel, NotificationRouteParams, NotifySurface, UiRequest, WaitingNotice, events, methods,
};
use gpui_kit::{App, Entity, Global};

use super::{
    AppState, NOTIFICATIONS_KEY, chat_title, notification_scope, on_screen, present,
    still_in_charge,
};
use crate::l10n::ActiveL10n as _;
use crate::shell::deep_link::OpenRequest;
use crate::shell::notify::{self, Waiting};
use crate::stores::connection::ConnectionStore;

/// What notifies: `turn.finished` is unscoped (it comes for chats that are
/// not open), `channels.posted` too (someone else posted in a channel not in
/// front), `notifications.answered` (an answer finished on another
/// device) and `notifications.waiting` (an Open WebUI chat waiting).
/// `ui.request` and `ui.settled` come with the session's events.
pub(crate) fn follow_alerts(connection: &Entity<ConnectionStore>, cx: &mut App) {
    connection.update(cx, |c, _| {
        c.subscribe(
            NOTIFICATIONS_KEY,
            &[
                events::TURN_FINISHED,
                events::CHANNELS_POSTED,
                events::NOTIFICATIONS_ANSWERED,
                events::NOTIFICATIONS_WAITING,
            ],
            vec![],
        )
    });
}

/// How long after a change of what is seen the questions held back are asked
/// about: a window that hides or is minimized loses the key while it is still
/// in view and the app still active, and only then goes. Going to another
/// window of the app begins the same way, and nothing more comes of it.
pub(crate) const LEAVING_SETTLES: std::time::Duration = std::time::Duration::from_secs(1);

#[derive(Default)]
struct WaitingQuestions(Waiting);

impl Global for WaitingQuestions {}

/// The wait after the last change of what is seen ([`LEAVING_SETTLES`]).
struct Leaving {
    _settles: gpui_kit::Task<()>,
}

impl Global for Leaving {}

/// `request` was asked: one that alerts does so after the grace, unless it
/// is answered first.
pub(crate) fn asked(request: &UiRequest, cx: &mut App) {
    if cx
        .default_global::<WaitingQuestions>()
        .0
        .opened(request)
        .is_some()
    {
        grace(request.request_id.clone(), cx);
    }
}

/// `notifications.waiting`: an Open WebUI chat began waiting, alerted as a
/// question asked is, or stopped, settled as one is.
pub(crate) fn told(notice: &WaitingNotice, cx: &mut App) {
    if !notice.open {
        settled(&notice.key, cx);
    } else if cx
        .default_global::<WaitingQuestions>()
        .0
        .told(notice)
        .is_some()
    {
        grace(notice.key.clone(), cx);
    }
}

/// The grace `request_id` waits out before its alert.
fn grace(request_id: String, cx: &mut App) {
    let raised_for = notification_scope(cx);
    let generation = cx.default_global::<WaitingQuestions>().0.generation();
    cx.spawn(async move |cx| {
        cx.background_executor().timer(notify::WAITING_GRACE).await;
        cx.update(|cx| due(&request_id, generation, raised_for, cx));
    })
    .detach();
}

fn due(request_id: &str, generation: u64, raised_for: Option<String>, cx: &mut App) {
    let questions = questions_of_today(cx);
    let Some(chat_id) = questions.due(request_id, generation) else {
        return;
    };
    let asked = notify::waiting_route(&today(&chat_id, cx), &on_screen(cx));
    route(request_id, chat_id, asked, generation, raised_for, cx);
}

/// The questions, each in its chat of today: it may have got the server's id
/// since they were asked.
fn questions_of_today(cx: &mut App) -> &mut Waiting {
    let mut questions = std::mem::take(&mut cx.default_global::<WaitingQuestions>().0);
    questions.moved(|id| today(id, cx));
    let held = &mut cx.default_global::<WaitingQuestions>().0;
    *held = questions;
    held
}

/// The id chat `id` has by now (`route.remap`).
fn today(id: &str, cx: &App) -> String {
    match cx.try_global::<AppState>() {
        Some(state) => state.stores.router.read(cx).resolve(id),
        None => id.to_string(),
    }
}

/// What the user sees has changed: a view shows another chat or none, or
/// a window came to the front or left it, for another app's too. The questions
/// held back in a chat that is not seen any more alert, once that has settled.
pub(crate) fn seen_changed(cx: &mut App) {
    if cx.default_global::<WaitingQuestions>().0.holds() {
        let _settles = cx.spawn(async move |cx| {
            cx.background_executor().timer(LEAVING_SETTLES).await;
            cx.update(left);
        });
        cx.set_global(Leaving { _settles });
    }
}

/// `request` was asked and its grace ran out with its chat on screen, which
/// no test's window is for macOS.
#[cfg(test)]
pub(crate) fn hold_for_test(request: &UiRequest, cx: &mut App) {
    let raised_for = notification_scope(cx);
    let questions = &mut cx.default_global::<WaitingQuestions>().0;
    let generation = questions.generation();
    assert!(questions.opened(request).is_some());
    assert!(questions.due(&request.request_id, generation).is_some());
    assert!(questions.held_back(&request.request_id, generation, raised_for));
}

/// Asks the core again about the questions held back in chats that are not
/// seen any more ([`on_screen`], as for the first time).
fn left(cx: &mut App) {
    if !cx.has_global::<AppState>() {
        return;
    }
    let on_screen = on_screen(cx);
    let mut questions = std::mem::take(&mut cx.default_global::<WaitingQuestions>().0);
    let routes = questions.left(|id| today(id, cx), |chat| on_screen.shows(chat));
    let generation = questions.generation();
    cx.default_global::<WaitingQuestions>().0 = questions;
    for (request_id, chat_id, raised_for) in routes {
        let asked = notify::waiting_route(&chat_id, &on_screen);
        route(&request_id, chat_id, asked, generation, raised_for, cx);
    }
}

/// Whether the settings let a waiting chat alert.
fn alerts_on(cx: &App) -> bool {
    cx.try_global::<AppState>().is_some_and(|state| {
        let settings = state.stores.notifications.read(cx).settings();
        settings.enabled && settings.waiting
    })
}

/// The alert for a question waiting in `chat_id`.
fn alert(chat_id: &str, cx: &App) -> notify::Notification {
    let title = chat_title(chat_id, cx);
    let l10n = cx.l10n().clone();
    let (untitled, waiting) = (
        l10n.desktop_new_conversation(),
        l10n.notification_waiting_body(),
    );
    notify::waiting_notification(
        chat_id,
        title.as_deref(),
        &notify::WaitingWords {
            untitled: &untitled,
            waiting: &waiting,
        },
    )
}

/// Asks the core about `request_id`'s alert, and shows its answer.
fn route(
    request_id: &str,
    chat_id: String,
    asked: NotificationRouteParams,
    generation: u64,
    raised_for: Option<String>,
    cx: &mut App,
) {
    let Some(state) = cx.try_global::<AppState>() else {
        return;
    };
    let rpc = state.connection.read(cx).rpc();
    let accounts = state.stores.accounts.clone();
    let call = rpc.call::<methods::NotificationsRoute>(&asked);
    let request_id = request_id.to_string();
    cx.spawn(async move |cx| match call.await {
        Ok(answer) => cx.update(|cx| {
            let in_charge = still_in_charge(&accounts, &raised_for, cx);
            let shows = in_charge
                && matches!(
                    answer.surface,
                    NotifySurface::Banner | NotifySurface::System
                );
            // Seen while the core was asked, under its id of today: nothing to
            // show, while it is.
            let screen = on_screen(cx);
            let seen = in_charge && screen.shows(&today(&chat_id, cx));
            // The window its banner was for has gone since, or the user has, to
            // another app: asked again.
            let missed = asked.foreground
                && answer.surface == NotifySurface::Banner
                && !(screen.app_active && screen.banner_seen);
            // Refused for being seen, not by the settings, which is final.
            let hold = asked.viewing && !shows && alerts_on(cx);
            // Answered meanwhile: nothing to show either.
            let questions = questions_of_today(cx);
            if shows && (seen || missed) {
                questions.held_back(&request_id, generation, raised_for);
                if !seen {
                    seen_changed(cx);
                }
                return;
            }
            let chat = if hold && in_charge {
                let open = questions.held_back(&request_id, generation, raised_for.clone());
                // Left meanwhile: nothing tells it again.
                if !seen {
                    seen_changed(cx);
                }
                open.then_some(chat_id)
            } else {
                questions.routed(&request_id, generation, shows)
            };
            if let Some(chat) = chat.filter(|_| in_charge) {
                let n = alert(&chat, cx);
                let open_chat = OpenRequest::Chat { id: chat };
                present(
                    answer,
                    n,
                    NoticeLevel::Info,
                    open_chat,
                    (accounts, raised_for),
                    cx,
                );
            }
        }),
        Err(e) => {
            log::warn!("notifications.route: {e}");
            cx.update(|cx| {
                cx.default_global::<WaitingQuestions>()
                    .0
                    .failed(&request_id, generation);
            });
        }
    })
    .detach();
}

/// `request_id` settled (answered here or elsewhere, or timed out): its
/// chat's alert goes when no other question it was shown for waits.
pub(crate) fn settled(request_id: &str, cx: &mut App) {
    if let Some(identifier) = cx
        .default_global::<WaitingQuestions>()
        .0
        .settled(request_id)
    {
        withdraw(&identifier, cx);
    }
}

/// Another daemon session took over: no `ui.settled` comes for the last
/// one's questions, so their notifications go now, and their graces raise
/// nothing.
pub(super) fn reset(cx: &mut App) {
    for identifier in cx.default_global::<WaitingQuestions>().0.reset() {
        withdraw(&identifier, cx);
    }
}

/// Whether the notification `identifier` may still be delivered, checked
/// right before it is and again once it is: a waiting one only while a
/// question it was shown for is open and Waiting for You is still on.
#[cfg(target_os = "macos")]
pub(super) fn still_wanted(identifier: &str, cx: &mut App) -> bool {
    let Some(state) = cx.try_global::<AppState>() else {
        return true;
    };
    let settings = state.stores.notifications.read(cx).settings().clone();
    cx.default_global::<WaitingQuestions>()
        .0
        .wanted(identifier, &settings)
}

/// Whether the notification `identifier`, about to be posted for the account
/// `raised_for`, is still to be: [`still_wanted`], and its chat not seen since
/// (macOS may have asked for the permission meanwhile). Seen, its questions
/// are held back again.
#[cfg(target_os = "macos")]
pub(crate) fn still_due(identifier: &str, raised_for: &Option<String>, cx: &mut App) -> bool {
    if !still_wanted(identifier, cx) {
        return false;
    }
    let seen = notify::waiting_chat_of(identifier)
        .is_some_and(|chat| on_screen(cx).shows(&today(chat, cx)));
    if seen {
        withdraw(identifier, cx);
        cx.default_global::<WaitingQuestions>()
            .0
            .unposted(identifier, raised_for);
    }
    !seen
}

/// The notification `identifier` was handed to macOS: one no longer wanted
/// (its question settled, or Waiting for You went off, while it was posted,
/// when taking it back found nothing yet) is taken back now.
#[cfg(target_os = "macos")]
pub(super) fn posted(identifier: &str, cx: &mut App) {
    if still_wanted(identifier, cx) {
        let questions = &mut cx.default_global::<WaitingQuestions>().0;
        questions.delivered(identifier);
    } else {
        withdraw(identifier, cx);
    }
}

/// The notification for the alert `identifier` failed. One that shows for its
/// chat already still stands for the chat's questions.
#[cfg(target_os = "macos")]
pub(super) fn failed(identifier: &str, cx: &mut App) {
    if !cx.default_global::<WaitingQuestions>().0.stands(identifier) {
        refused(identifier, cx);
    }
}

/// macOS takes no notification for the alert `identifier`. A banner that shows
/// for its chat still stands for the chat's questions. A notification from
/// before goes: nothing would take it away any more.
#[cfg(target_os = "macos")]
pub(super) fn refused(identifier: &str, cx: &mut App) {
    let banner = cx.try_global::<AppState>().is_some_and(|state| {
        let toasts = &state.stores.toasts.read(cx).toasts;
        toasts
            .iter()
            .any(|t| t.about.as_deref() == Some(identifier))
    });
    if !banner {
        withdraw(identifier, cx);
        (cx.default_global::<WaitingQuestions>().0).refused(identifier);
    }
}

/// Takes the alert `identifier` back: its in-app banner, and on the Mac
/// its notification.
fn withdraw(identifier: &str, cx: &mut App) {
    if let Some(state) = cx.try_global::<AppState>() {
        let toasts = state.stores.toasts.clone();
        toasts.update(cx, |t, cx| t.dismiss_about(identifier, cx));
    }
    #[cfg(target_os = "macos")]
    if let Some(notifier) = cx
        .try_global::<super::Desktop>()
        .and_then(|d| d.platform.notifier.as_ref())
    {
        notifier.remove(identifier);
    }
}
