//! What alerts beyond a window's own views: the events followed for answers
//! and channel messages, and the questions a run waits on the user for.
//!
//! A question (`ui.request`, or an Open WebUI chat's told by
//! `notifications.waiting`) alerts as the phone's do: once it has waited
//! [`notify::WAITING_GRACE`] unanswered, routed by the core as a waiting
//! chat (`notifications.route`, which knows Waiting for You and whether the
//! chat on screen holds it back), and its banner or notification goes when
//! the questions it was shown for settle (`ui.settled`).

use conduit_protocol::{NoticeLevel, NotifySurface, UiRequest, WaitingNotice, events, methods};
use gpui_kit::{App, Entity, Global};

use super::{
    AppState, NOTIFICATIONS_KEY, chat_title, notification_scope, on_screen, present,
    still_in_charge,
};
use crate::l10n::ActiveL10n as _;
use crate::shell::deep_link::OpenRequest;
use crate::shell::notify::{self, Waiting};
use crate::stores::connection::{ConnectionEvent, ConnectionStore};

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
    let watched = connection.clone();
    cx.subscribe(connection, move |_, event, cx| {
        if matches!(event, ConnectionEvent::Gap) {
            gap(&watched, cx);
        }
    })
    .detach();
}

/// Events were lost in this session: a `notifications.waiting` close among
/// them would leave its alert up. The subscription goes again, and the
/// daemon puts every Open WebUI chat still waiting again before it answers;
/// once it has, the told questions it did not put are over.
fn gap(connection: &Entity<ConnectionStore>, cx: &mut App) {
    let (rpc, subscription) = {
        let c = connection.read(cx);
        (c.rpc(), c.subscription())
    };
    let check = cx.default_global::<WaitingQuestions>().0.recheck();
    let call = rpc.call::<methods::EventsSubscribe>(&subscription);
    cx.spawn(async move |cx| match call.await {
        Ok(_) => cx.update(|cx| {
            for identifier in cx.default_global::<WaitingQuestions>().0.rechecked(check) {
                withdraw(&identifier, cx);
            }
        }),
        Err(e) => log::warn!("events.subscribe after a gap: {e}"),
    })
    .detach();
}

#[derive(Default)]
struct WaitingQuestions(Waiting);

impl Global for WaitingQuestions {}

/// `request` was asked: one that alerts does so after the grace, unless it
/// is answered first.
pub(super) fn asked(request: &UiRequest, cx: &mut App) {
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
pub(super) fn told(notice: &WaitingNotice, cx: &mut App) {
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
    let questions = &mut cx.default_global::<WaitingQuestions>().0;
    let Some(chat_id) = questions.due(request_id, generation) else {
        return;
    };
    let on_screen = on_screen(cx);
    let title = chat_title(&chat_id, cx);
    let l10n = cx.l10n().clone();
    let (untitled, waiting) = (
        l10n.desktop_new_conversation(),
        l10n.notification_waiting_body(),
    );
    let n = notify::waiting_notification(
        &chat_id,
        title.as_deref(),
        &notify::WaitingWords {
            untitled: &untitled,
            waiting: &waiting,
        },
    );
    let Some(state) = cx.try_global::<AppState>() else {
        return;
    };
    let rpc = state.connection.read(cx).rpc();
    let accounts = state.stores.accounts.clone();
    let call =
        rpc.call::<methods::NotificationsRoute>(&notify::waiting_route(&chat_id, &on_screen));
    let request_id = request_id.to_string();
    cx.spawn(async move |cx| match call.await {
        Ok(answer) => cx.update(|cx| {
            let in_charge = still_in_charge(&accounts, &raised_for, cx);
            let shows = in_charge
                && matches!(
                    answer.surface,
                    NotifySurface::Banner | NotifySurface::System
                );
            // Answered while the core was asked: nothing to show.
            let open =
                cx.default_global::<WaitingQuestions>()
                    .0
                    .routed(&request_id, generation, shows);
            if open && in_charge {
                let open_chat = OpenRequest::Chat { id: chat_id };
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
pub(super) fn settled(request_id: &str, cx: &mut App) {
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

/// The notification `identifier` was handed to macOS: one no longer wanted
/// (its question settled, or Waiting for You went off, while it was posted,
/// when taking it back found nothing yet) is taken back now.
#[cfg(target_os = "macos")]
pub(super) fn posted(identifier: &str, cx: &mut App) {
    if !still_wanted(identifier, cx) {
        withdraw(identifier, cx);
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
