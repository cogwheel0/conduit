//! A changed event is saved once its form has closed: the agenda has the change at once.
//! Refused, a notice says so, and its button opens the form as it was filled in.

use conduit_protocol::{
    CalendarDraftEdit, CalendarEditor, CalendarEventFields, CalendarWallTime, NoticeLevel, methods,
};
use gpui_kit::{App, AsyncApp};

use super::editor::{EventEditor, WIDTH};
use super::format;
use crate::l10n::ActiveL10n as _;
use crate::stores::Stores;
use crate::stores::accounts::InSession;
use crate::stores::toasts::Retry;
use crate::views::sheet;

/// A form as it was filled in.
#[derive(Clone)]
pub(super) struct Filled {
    /// With the fields of the event as it was stored.
    pub editor: CalendarEditor,
    pub fields: CalendarEventFields,
    /// A start picked that the daemon had not settled.
    pub start: Option<CalendarWallTime>,
}

pub(super) fn send(stores: &Stores, filled: Filled, cx: &mut App) {
    let rpc = stores.connection.read(cx).rpc();
    let call = rpc.call::<methods::CalendarSave>(&CalendarDraftEdit {
        token: filled.editor.token.clone(),
        fields: filled.fields.clone(),
        moved_start: filled.start.clone(),
    });
    let stores = stores.clone();
    let asked_in = InSession::now(&stores.accounts, cx);
    cx.spawn(async move |cx: &mut AsyncApp| {
        let result = call.await;
        cx.update(|cx| {
            let l = cx.l10n().clone();
            let failed = l.calendar_save_failed();
            let text = match &result {
                Ok(state) if state.saved => return,
                Ok(_) => failed,
                Err(e) => {
                    log::warn!("calendar.save: {e}");
                    format::failure_text(e, failed, &l)
                }
            };
            if asked_in.lasts(cx) {
                offer_again(stores, filled, text, asked_in, cx);
            }
        });
    })
    .detach();
}

fn offer_again(stores: Stores, filled: Filled, text: String, asked_in: InSession, cx: &mut App) {
    let l = cx.l10n();
    let label = if filled.editor.series {
        l.calendar_edit_series_title()
    } else {
        l.calendar_edit_event_title()
    };
    let about = format!("calendar-save:{}", filled.editor.token);
    let (toasts, said) = (stores.toasts.clone(), text.clone());
    // Pressed, its window is the active one, and busy until the press is over.
    let run = Retry::new(move |cx| {
        let (stores, filled, said) = (stores.clone(), filled.clone(), said.clone());
        let asked_in = asked_in.clone();
        cx.defer(move |cx| {
            let main = |cx: &App| cx.try_global::<crate::AppState>()?.main_window;
            let window = cx.active_window().or_else(|| main(cx));
            let Some(window) = window.filter(|_| asked_in.lasts(cx)) else {
                return;
            };
            let _ = window.update(cx, |_, window, cx| {
                sheet::open(window, WIDTH, cx, move |w, cx| {
                    EventEditor::filled_in(stores, filled, said, w, cx)
                })
            });
        })
    });
    toasts.update(cx, |t, cx| {
        t.show_with_action(NoticeLevel::Error, text, label, run, about, cx)
    });
}

#[cfg(test)]
mod tests {
    use serde_json::json;

    use super::*;
    use crate::views::sheet::bench::bench;

    /// The form goes with Save. Refused, a notice says so, and its button opens the form
    /// with what was typed, over the event as it is stored.
    #[gpui_kit::test]
    fn a_refused_change_leads_back_to_the_form(cx: &mut gpui_kit::TestAppContext) {
        let (daemon, stores, vcx) = bench(cx);
        daemon.on::<methods::CalendarEditor>(|_| {
            Ok(json!({
                "token": "ed-1", "isNew": false, "calendars": [],
                "fields": {
                    "title": "Seed swap", "description": "", "location": "",
                    "calendarId": "c", "allDay": false, "repeat": "none", "attendees": [],
                    "start": {"year": 2026, "month": 11, "day": 12, "hour": 9, "minute": 0},
                },
            }))
        });
        daemon.on::<methods::CalendarCheckDraft>(|p| {
            Ok(json!({"fields": p["fields"], "changed": true}))
        });
        daemon.once::<methods::CalendarSave>(Err(conduit_daemon::RpcError::internal("no")));
        daemon.on::<methods::CalendarSave>(|p| Ok(json!({"fields": p["fields"], "saved": true})));
        let s = stores.clone();
        vcx.update(|window, cx| super::super::editor::open(s, Some("ev".into()), None, window, cx));
        vcx.run_until_parked();
        let form = |vcx: &mut gpui_kit::VisualTestContext| {
            vcx.update(|_, cx| sheet::current::<EventEditor>(cx))
        };
        let editor = form(vcx).expect("the form");
        let held = daemon.hold::<methods::CalendarSave>();
        vcx.update(|window, cx| {
            editor.update(cx, |e, cx| {
                e.type_title("Seed fair", window, cx);
                e.save(window, cx)
            })
        });
        vcx.run_until_parked();
        assert!(form(vcx).is_none(), "the form waits");
        assert_eq!(stores.toasts.read_with(vcx, |t, _| t.toasts.len()), 0);

        drop(held);
        vcx.run_until_parked();
        let toast = stores.toasts.read_with(vcx, |t, _| t.toasts[0].clone());
        vcx.update(|window, cx| {
            window.activate_window();
            (toast.retry.expect("a button").0)(cx)
        });
        vcx.run_until_parked();
        let editor = form(vcx).expect("the form again");
        editor.read_with(vcx, |e, _| {
            assert_eq!(e.fields.as_ref().unwrap().title, "Seed fair");
            assert_eq!(e.editor.as_ref().unwrap().fields.title, "Seed swap");
            assert_eq!(e.failure.as_deref(), Some(toast.message.as_str()));
        });
        vcx.update(|window, cx| editor.update(cx, |e, cx| e.save(window, cx)));
        vcx.run_until_parked();
        assert!(form(vcx).is_none());
        assert_eq!(daemon.calls::<methods::CalendarSave>().len(), 2);
    }
}
