//! The event sheet: what an agenda row opens, as the phone's event sheet
//! shows it. An event's day and time, place, calendar, repeat, organizer and
//! people, its description, the account's answer to an invitation (Going,
//! Maybe, Can't Go), and Edit… / Delete… (the whole series for a repeating
//! event, as the server has no way to change one occurrence).
//!
//! A scheduled-task entry is the server's projection of a task, not an
//! event: its sheet opens the task, or the chat or channel a run produced.

use std::rc::Rc;

use conduit_components::ActiveConduitTheme as _;
use conduit_components::announce::Says as _;
use conduit_components::views::kit::{Button, Segment, Segmented, grouped_section, setting_row};
use conduit_protocol::{
    AppSettingsPatch, CalendarEventDetail, CalendarItemRef, CalendarRsvpEdit, NoticeLevel,
    RpcError, methods,
};
use gpui_kit::prelude::*;
use gpui_kit::{
    AnyElement, App, AsyncApp, Context, Entity, FontWeight, Role, SharedString, Subscription, Task,
    WeakEntity, Window, div, px, relative,
};

use super::saved_behind::Filled;
use super::{color_dot, confirm_delete, format};
use crate::l10n::ActiveL10n as _;
use crate::stores::Stores;
use crate::stores::accounts::InSession;
use crate::stores::navigation::AreaItem;
use crate::stores::toasts::ToastStore;
use crate::views::sheet::{self, SheetBody};

/// The sheet's width.
pub const WIDTH: f32 = 460.;

/// Opens the sheet for the agenda item `key` on the main window.
pub fn open(stores: Stores, key: String, window: &mut Window, cx: &mut App) {
    sheet::open(window, WIDTH, cx, move |w, cx| {
        EventSheet::new(stores, key, w, cx)
    });
}

pub struct EventSheet {
    stores: Stores,
    pub key: String,
    pub detail: Option<CalendarEventDetail>,
    /// Reading the event failed.
    pub load_error: Option<RpcError>,
    /// The newest read: one begun before it has nothing to say any more.
    loading: Option<Task<()>>,
    /// The last change was refused: what to say.
    pub failure: Option<String>,
    /// The event and its answer are the opening account's: the sheet closes
    /// when another signs in.
    _account: Subscription,
}

impl EventSheet {
    pub fn new(stores: Stores, key: String, window: &mut Window, cx: &mut Context<Self>) -> Self {
        let account = sheet::close_with_account(&stores, cx);
        let mut this = Self {
            stores,
            key,
            detail: None,
            load_error: None,
            loading: None,
            failure: None,
            _account: account,
        };
        let _ = window;
        this.load(cx);
        this
    }

    pub(super) fn load(&mut self, cx: &mut Context<Self>) {
        let rpc = self.stores.connection.read(cx).rpc();
        let call = rpc.call::<methods::CalendarEvent>(&CalendarItemRef {
            key: self.key.clone(),
        });
        self.loading = Some(
            cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
                let result = call.await;
                let _ = this.update(cx, |s, cx| {
                    match result {
                        Ok(mut detail) => {
                            let calendar = s.stores.calendar.read(cx);
                            if let Some(answer) = calendar.answering(&s.key) {
                                detail.item.answer = Some(answer.into());
                            }
                            s.detail = Some(detail);
                            s.load_error = None;
                        }
                        Err(e) => {
                            log::warn!("calendar.event: {e}");
                            // What showed before can be what was refused.
                            s.detail = None;
                            s.load_error = Some(e);
                        }
                    }
                    cx.notify();
                });
            }),
        );
    }

    /// The change `filled` is of this event was refused: shown as it was stored, before
    /// it has been read again. An occurrence of a series had its own times all along. That
    /// read says whether the account is invited and what it answered: the form doesn't
    /// know which of its people the account is.
    pub(super) fn goes_back(&mut self, filled: &Filled, cx: &mut Context<Self>) {
        let Some(detail) = self.detail.as_mut() else {
            return;
        };
        if filled.key.as_ref() != Some(&self.key) {
            return;
        }
        let stored = &filled.editor.fields;
        let some = |text: &String| Some(text.clone()).filter(|text| !text.is_empty());
        detail.item.title.clone_from(&stored.title);
        detail.item.location = some(&stored.location);
        detail.description = some(&stored.description);
        detail.attendee_count = stored.attendees.len() as i64;
        detail.repeat.clone_from(&stored.repeat);
        detail.item.recurring = filled.editor.series;
        if !filled.editor.series {
            detail.item.all_day = stored.all_day;
            detail.item.start = stored.start.clone();
            detail.item.end.clone_from(&stored.end);
            detail.item.last_day.clone_from(&stored.end);
        }
        let calendar = (filled.editor.calendars.iter()).find(|c| c.id == stored.calendar_id);
        if let Some(calendar) = calendar {
            detail.calendar_name = Some(calendar.name.clone());
            detail.calendar_color.clone_from(&calendar.color);
        }
        cx.notify();
    }

    /// An answer is on its way, from this sheet or an earlier one of the event.
    pub fn responding(&self, cx: &App) -> bool {
        let calendar = self.stores.calendar.read(cx);
        calendar.answering(&self.key).is_some()
    }

    /// Sends the account's answer (`accepted`, `tentative`, `declined`): shown at
    /// once. The last one pressed while another is out follows it, also once the
    /// sheet is closed.
    pub fn respond(&mut self, answer: &str, cx: &mut Context<Self>) {
        let Some(detail) = self.detail.as_mut() else {
            return;
        };
        let mut confirmed = detail.item.answer.replace(answer.to_string());
        self.failure = None;
        cx.notify();
        let calendar = self.stores.calendar.clone();
        let Some(turn) = calendar.update(cx, |c, _| c.answers(&self.key, answer)) else {
            return;
        };
        let rpc = self.stores.connection.read(cx).rpc();
        let session = InSession::now(&self.stores.accounts, cx);
        let toasts = self.stores.toasts.clone();
        let (key, mut answer) = (self.key.clone(), answer.to_string());
        cx.spawn(async move |_, cx: &mut AsyncApp| {
            loop {
                let call = rpc.call::<methods::CalendarRespond>(&CalendarRsvpEdit {
                    key: key.clone(),
                    answer: answer.clone(),
                });
                let refused = match call.await {
                    Ok(detail) => {
                        confirmed = detail.item.answer;
                        None
                    }
                    Err(e) => {
                        log::warn!("calendar.respond: {e}");
                        Some(e)
                    }
                };
                // The next account's calendar isn't this one's.
                let last = cx.update(|cx| {
                    let last = calendar.read(cx).answering(&key).map(str::to_string);
                    last.filter(|_| session.lasts(cx))
                });
                let again = last.as_ref().is_some_and(|last| {
                    *last != answer && (refused.is_some() || Some(last) != confirmed.as_ref())
                });
                if let (true, Some(last)) = (again, &last) {
                    answer.clone_from(last);
                    continue;
                }
                cx.update(|cx| {
                    calendar.update(cx, |c, _| c.answered(&key, turn));
                    let Some(last) = last else {
                        return;
                    };
                    let refused = refused.filter(|_| last == answer);
                    Self::answered(&key, confirmed, refused, &toasts, cx);
                });
                return;
            }
        })
        .detach();
    }

    /// The server has `answer` for `key` now, and `refused` the last one pressed: told
    /// in the event's sheet, or over the window where none is open.
    fn answered(
        key: &str,
        answer: Option<String>,
        refused: Option<RpcError>,
        toasts: &Entity<ToastStore>,
        cx: &mut App,
    ) {
        let failure = refused.map(|e| {
            let l = cx.l10n().clone();
            format::failure_text(&e, l.calendar_rsvp_failed(), &l)
        });
        let sheet = sheet::current::<Self>(cx).filter(|sheet| sheet.read(cx).key == key);
        if let Some(sheet) = sheet {
            sheet.update(cx, |s, cx| {
                if let Some(shown) = s.detail.as_mut() {
                    shown.item.answer = answer;
                }
                s.failure = failure;
                cx.notify();
            });
        } else if let Some(text) = failure {
            toasts.update(cx, |t, cx| t.show(NoticeLevel::Error, text, cx));
        }
    }

    pub fn edit(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        let (stores, key) = (self.stores.clone(), self.key.clone());
        // One sheet at a time: this one goes, then the editor comes.
        sheet::dismiss(cx);
        let _ = window;
        cx.defer(move |cx| {
            with_main_window(cx, move |window, cx| {
                super::editor::open(stores, Some(key), None, window, cx)
            });
        });
    }

    pub fn delete(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        let Some(detail) = self.detail.clone() else {
            return;
        };
        // Once deleted, this sheet closes: not one opened meanwhile.
        let body = cx.entity();
        confirm_delete(
            self.stores.clone(),
            detail.item,
            Some(Box::new(move |cx: &mut App| {
                if sheet::current::<Self>(cx).is_some_and(|open| open == body) {
                    sheet::dismiss(cx);
                }
            })),
            window,
            cx,
        );
    }

    /// Opens what a scheduled entry leads to: the task, or a run's chat or
    /// channel.
    fn open_target(&mut self, target: Target, cx: &mut Context<Self>) {
        let stores = self.stores.clone();
        sheet::dismiss(cx);
        cx.defer(move |cx| match target {
            Target::Task(id) => {
                stores.tasks.update(cx, |t, cx| t.select(Some(id), cx));
                stores
                    .navigation
                    .update(cx, |n, cx| n.open_item(AreaItem::Automations, cx));
            }
            Target::Chat(id) => stores.navigation.update(cx, |n, cx| n.open(id, cx)),
            Target::Channel(id) => stores
                .navigation
                .update(cx, |n, cx| n.open_item(AreaItem::Channel(id), cx)),
            Target::Advanced => stores.app_settings.update(cx, |s, cx| {
                s.set(
                    AppSettingsPatch {
                        advanced_features_enabled: Some(true),
                        ..Default::default()
                    },
                    cx,
                )
            }),
        });
    }

    fn scheduled_body(
        &self,
        detail: &CalendarEventDetail,
        cx: &mut Context<Self>,
    ) -> Vec<AnyElement> {
        let t = cx.conduit().clone();
        let l = cx.l10n().clone();
        let item = &detail.item;
        let advanced = self.stores.session.read(cx).capabilities().scheduled_tasks;
        let mut out = vec![];
        if item.scheduled_state.as_deref() == Some("failed") {
            out.push(
                div()
                    .text_size(px(t.metrics.control))
                    .text_color(t.roles.danger)
                    .child(SharedString::from(l.calendar_scheduled_run_failed()))
                    .into_any_element(),
            );
        }
        if item.automation_id.is_some() && !advanced {
            // As the phone's task page says when Advanced is off.
            out.push(
                div()
                    .text_size(px(t.metrics.small + 0.5))
                    .line_height(relative(1.4))
                    .text_color(t.roles.text_subtle)
                    .child(SharedString::from(
                        l.advanced_required_message(&l.scheduled_tasks_title()),
                    ))
                    .into_any_element(),
            );
        }
        out
    }

    fn event_body(&self, detail: &CalendarEventDetail, cx: &mut Context<Self>) -> Vec<AnyElement> {
        let t = cx.conduit().clone();
        let r = t.roles;
        let l = cx.l10n().clone();
        let item = &detail.item;
        let mut out = vec![];
        let mut rows: Vec<AnyElement> = vec![];
        let value = |text: String| {
            div()
                .max_w(px(260.))
                .truncate()
                .text_size(px(t.metrics.control))
                .text_color(r.text_subtle)
                .child(SharedString::from(text))
        };
        if let Some(name) = detail.calendar_name.clone() {
            let dot = format::parse_color(detail.calendar_color.as_deref()).unwrap_or(r.text_faint);
            rows.push(
                setting_row(
                    l.calendar_field_calendar(),
                    None,
                    div()
                        .flex()
                        .items_center()
                        .gap(px(6.))
                        .child(color_dot(dot, 9.))
                        .child(value(name)),
                    cx,
                )
                .into_any_element(),
            );
        }
        if item.recurring {
            rows.push(
                setting_row(
                    l.calendar_field_repeat(),
                    None,
                    value(format::repeat_label(&detail.repeat, &l)),
                    cx,
                )
                .into_any_element(),
            );
        }
        if let Some(organizer) = detail.organizer.clone() {
            rows.push(
                setting_row(l.calendar_field_organizer(), None, value(organizer), cx)
                    .into_any_element(),
            );
        }
        if detail.attendee_count > 0 {
            rows.push(
                setting_row(
                    l.calendar_field_attendees(),
                    None,
                    value(detail.attendee_count.to_string()),
                    cx,
                )
                .into_any_element(),
            );
        }
        if !rows.is_empty() {
            out.push(
                grouped_section(
                    None,
                    rows,
                    item.recurring
                        .then(|| SharedString::from(l.calendar_event_series_note())),
                    cx,
                )
                .into_any_element(),
            );
        }
        if let Some(description) = detail.description.clone().filter(|d| !d.trim().is_empty()) {
            out.push(
                grouped_section(
                    Some(l.calendar_field_description().into()),
                    vec![
                        div()
                            .id("calendar-event-description")
                            .px(px(12.))
                            .py(px(10.))
                            .text_size(px(t.metrics.control))
                            .line_height(relative(1.4))
                            .text_color(r.text)
                            .child(SharedString::from(description))
                            .into_any_element(),
                    ],
                    None,
                    cx,
                )
                .into_any_element(),
            );
        }
        if item.invited && detail.status != "gone" {
            let answers = ["accepted", "tentative", "declined"];
            let selected = answers
                .iter()
                .position(|a| item.answer.as_deref() == Some(*a))
                .unwrap_or(answers.len());
            let view = cx.entity().downgrade();
            out.push(
                div()
                    .flex()
                    .flex_col()
                    .gap(px(6.))
                    .child(
                        div()
                            .id("calendar-rsvp-prompt")
                            .role(Role::Heading)
                            .px(px(12.))
                            .text_size(px(t.metrics.small))
                            .text_color(r.text_subtle)
                            .child(SharedString::from(l.calendar_rsvp_prompt())),
                    )
                    .child(
                        Segmented::new(
                            "calendar-rsvp",
                            l.calendar_rsvp_prompt(),
                            vec![
                                Segment::new(l.calendar_rsvp_accepted()),
                                Segment::new(l.calendar_rsvp_tentative()),
                                Segment::new(l.calendar_rsvp_declined()),
                            ],
                            selected,
                        )
                        .on_select(Rc::new(move |i, _, cx| {
                            let _ = view.update(cx, |s, cx| s.respond(answers[i], cx));
                        })),
                    )
                    .into_any_element(),
            );
        }
        let notice = if detail.status == "gone" {
            Some((l.calendar_event_gone(), true))
        } else if !detail.can_edit {
            Some((
                if item.invited {
                    l.calendar_event_read_only()
                } else {
                    l.calendar_event_read_only_not_invited()
                },
                false,
            ))
        } else {
            None
        };
        if let Some((text, error)) = notice {
            out.push(
                div()
                    .id("calendar-event-notice")
                    .role(Role::Status)
                    .px(px(4.))
                    .text_size(px(t.metrics.small + 0.5))
                    .line_height(relative(1.4))
                    .text_color(if error { r.danger } else { r.text_subtle })
                    .says(SharedString::from(text))
                    .into_any_element(),
            );
        }
        out
    }
}

/// Where a scheduled entry leads.
enum Target {
    Task(String),
    Chat(String),
    Channel(String),
    /// Settings' Advanced, which the task needs.
    Advanced,
}

/// Runs `f` on the main window, if there is one.
pub fn with_main_window(cx: &mut App, f: impl FnOnce(&mut Window, &mut App) + 'static) {
    if let Some(handle) = cx
        .try_global::<crate::AppState>()
        .and_then(|s| s.main_window)
    {
        let _ = handle.update(cx, |_, window, cx| f(window, cx));
    }
}

impl SheetBody for EventSheet {
    fn footer(&mut self, _: &mut Window, cx: &mut Context<Self>) -> Option<AnyElement> {
        let l = cx.l10n().clone();
        let view = cx.entity().downgrade();
        let mut row = div().w_full().flex().items_center().gap(px(8.));
        let done_view = view.clone();
        match self.detail.clone() {
            Some(detail) if detail.item.kind == "scheduled" => {
                let item = detail.item.clone();
                let advanced = self.stores.session.read(cx).capabilities().scheduled_tasks;
                if let Some(id) = item.automation_id.clone() {
                    let task_view = view.clone();
                    row = row.child(if advanced {
                        Button::new("calendar-open-task", l.desktop_calendar_open_task()).on_click(
                            Rc::new(move |_, _, cx| {
                                let id = id.clone();
                                let _ = task_view
                                    .update(cx, |s, cx| s.open_target(Target::Task(id), cx));
                            }),
                        )
                    } else {
                        Button::new("calendar-turn-on-advanced", l.advanced_turn_on()).on_click(
                            Rc::new(move |_, _, cx| {
                                let _ = task_view
                                    .update(cx, |s, cx| s.open_target(Target::Advanced, cx));
                            }),
                        )
                    });
                }
                let result = item
                    .result_channel_id
                    .clone()
                    .map(|c| (l.scheduled_task_view_channel(), Target::Channel(c)))
                    .or_else(|| {
                        item.result_chat_id
                            .clone()
                            .map(|c| (l.scheduled_task_view_chat(), Target::Chat(c)))
                    });
                if let Some((label, target)) = result {
                    let open_view = view.clone();
                    let target = Rc::new(std::cell::RefCell::new(Some(target)));
                    row = row.child(Button::new("calendar-view-result", label).on_click(Rc::new(
                        move |_, _, cx| {
                            if let Some(target) = target.borrow_mut().take() {
                                let _ = open_view.update(cx, |s, cx| s.open_target(target, cx));
                            }
                        },
                    )));
                }
            }
            Some(detail) if detail.can_edit => {
                let series = detail.item.recurring;
                let delete_view = view.clone();
                let edit_view = view.clone();
                row = row
                    .child(
                        Button::new(
                            "calendar-event-delete",
                            if series {
                                l.desktop_calendar_delete_series_ellipsis()
                            } else {
                                l.desktop_delete_ellipsis()
                            },
                        )
                        .danger()
                        .on_click(Rc::new(move |_, window, cx| {
                            let _ = delete_view.update(cx, |s, cx| s.delete(window, cx));
                        })),
                    )
                    .child(div().flex_1())
                    .child(
                        Button::new(
                            "calendar-event-edit",
                            if series {
                                l.desktop_calendar_edit_series_ellipsis()
                            } else {
                                l.desktop_edit_ellipsis()
                            },
                        )
                        .on_click(Rc::new(move |_, window, cx| {
                            let _ = edit_view.update(cx, |s, cx| s.edit(window, cx));
                        })),
                    );
            }
            _ => {}
        }
        Some(
            row.child(div().flex_1())
                .child(
                    Button::new("calendar-event-done", l.done())
                        .primary()
                        .on_click(Rc::new(move |_, window, cx| {
                            let _ = done_view.update(cx, |s, cx| s.cancel(window, cx));
                        })),
                )
                .into_any_element(),
        )
    }

    fn cancel(&mut self, _: &mut Window, cx: &mut Context<Self>) {
        sheet::dismiss(cx);
    }

    fn label(&self, cx: &App) -> SharedString {
        let l = cx.l10n();
        match &self.detail {
            Some(d) if d.item.kind == "scheduled" => l.desktop_calendar_scheduled_title().into(),
            _ => l.calendar_event_detail_title().into(),
        }
    }
}

impl Render for EventSheet {
    fn render(&mut self, _window: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        let t = cx.conduit().clone();
        let r = t.roles;
        let l = cx.l10n().clone();
        let Some(detail) = self.detail.clone() else {
            let text = match &self.load_error {
                Some(e) => format::failure_text(e, l.calendar_event_load_failed(), &l),
                None => l.desktop_loading(),
            };
            return div()
                .id("calendar-event-loading")
                .role(Role::Status)
                .py(px(24.))
                .text_size(px(t.metrics.control))
                .text_color(r.text_subtle)
                .says(SharedString::from(text))
                .into_any_element();
        };
        let item = &detail.item;
        let scheduled = item.kind == "scheduled";
        let title = if item.title.trim().is_empty() {
            l.calendar_untitled_event()
        } else {
            item.title.clone()
        };
        let mut head = div()
            .flex()
            .flex_col()
            .gap(px(4.))
            .child(
                div()
                    .id("sheet-title")
                    .role(Role::Heading)
                    .text_size(px(t.metrics.body + 4.))
                    .font_weight(FontWeight::SEMIBOLD)
                    .text_color(if item.cancelled {
                        r.text_subtle
                    } else {
                        r.text
                    })
                    .when(item.cancelled, |d| d.line_through())
                    .child(SharedString::from(title)),
            )
            .child(
                div()
                    .id("calendar-event-when")
                    .text_size(px(t.metrics.control))
                    .text_color(r.text_subtle)
                    .child(SharedString::from(if scheduled {
                        format!(
                            "{} · {}",
                            format::when(item, &l),
                            format::scheduled_label(item, &l)
                        )
                    } else {
                        format::when(item, &l)
                    })),
            );
        if let Some(location) = item.location.clone().filter(|s| !s.trim().is_empty()) {
            head = head.child(
                div()
                    .id("calendar-event-location")
                    .text_size(px(t.metrics.control))
                    .text_color(r.text_subtle)
                    .child(SharedString::from(location)),
            );
        }
        let mut body = vec![head.into_any_element()];
        body.extend(if scheduled {
            self.scheduled_body(&detail, cx)
        } else {
            self.event_body(&detail, cx)
        });
        if let Some(failure) = self.failure.clone() {
            body.push(
                div()
                    .id("calendar-event-error")
                    .role(Role::Alert)
                    .text_size(px(t.metrics.small + 0.5))
                    .text_color(r.danger)
                    .says(SharedString::from(failure))
                    .into_any_element(),
            );
        }
        div()
            .flex()
            .flex_col()
            .gap(px(16.))
            .children(body)
            .into_any_element()
    }
}

#[cfg(test)]
mod tests {
    use serde_json::{Value, json};

    use super::*;
    use crate::views::sheet::bench::{bench, switch_account};

    fn event(answer: &str) -> Value {
        let day = json!({"year": 2026, "month": 11, "day": 12, "hour": 9, "minute": 0});
        json!({"item": {
            "key": "k1", "kind": "event", "id": "k1", "calendarId": "c",
            "title": "Harvest fair", "recurring": false, "allDay": false,
            "cancelled": false, "start": day, "time": {"kind": "allDay"},
            "invited": true, "answer": answer, "editable": false,
        }})
    }

    /// Each answer shows at once, and the last one pressed is what the server ends
    /// with, also when the sheet closes in between. Refused, it is as before and
    /// said: in the sheet, or once that is closed over the window.
    #[gpui_kit::test]
    fn the_last_answer_pressed_counts(cx: &mut gpui_kit::TestAppContext) {
        // (the presses, how many the server refuses, what was sent, how it ends)
        let table: [(&[&str], usize, &[&str], &str); 5] = [
            (&["accepted"], 0, &["accepted"], "accepted"),
            (&["accepted"], 1, &["accepted"], "tentative"),
            (
                &["accepted", "tentative", "declined"],
                0,
                &["accepted", "declined"],
                "declined",
            ),
            (
                &["accepted", "declined"],
                1,
                &["accepted", "declined"],
                "declined",
            ),
            (
                &["accepted", "declined", "accepted"],
                0,
                &["accepted"],
                "accepted",
            ),
        ];
        let (daemon, stores, vcx) = bench(cx);
        daemon.on::<methods::CalendarRespond>(|p| Ok(event(p["answer"].as_str().unwrap())));
        daemon.on::<methods::CalendarEvent>(|_| Ok(event("tentative")));
        let open = |vcx: &mut gpui_kit::VisualTestContext| {
            let s = stores.clone();
            vcx.update(|window, cx| super::open(s, "k1".into(), window, cx));
            vcx.run_until_parked();
            vcx.update(|_, cx| sheet::current::<EventSheet>(cx))
                .unwrap()
        };
        let sent = || {
            let calls = daemon.calls::<methods::CalendarRespond>();
            let answers = calls
                .iter()
                .map(|c| c["answer"].as_str().unwrap().to_string());
            answers.collect::<Vec<_>>()
        };
        let toasts = |cx: &App| stores.toasts.read(cx).toasts.len();
        for closed in [false, true] {
            for (presses, refused, asked, end) in &table {
                let before = sent().len();
                let said = vcx.update(|_, cx| {
                    stores.toasts.update(cx, |t, _| t.toasts.clear());
                    toasts(cx)
                });
                for _ in 0..*refused {
                    let e = RpcError::new(conduit_protocol::ErrorCode::ConnectionFailed);
                    daemon.once::<methods::CalendarRespond>(Err(e));
                }
                let held = daemon.hold::<methods::CalendarRespond>();
                let view = open(vcx);
                let shown = |s: &EventSheet| s.detail.as_ref().unwrap().item.answer.clone();
                view.update(vcx, |s, cx| {
                    for answer in *presses {
                        s.respond(answer, cx);
                        assert_eq!(shown(s).as_deref(), Some(*answer));
                    }
                });
                let gone = view.downgrade();
                if closed {
                    drop(view);
                    vcx.update(|_, cx| sheet::dismiss(cx));
                    vcx.run_until_parked();
                    assert!(gone.upgrade().is_none());
                }
                held.release();
                vcx.run_until_parked();
                assert_eq!(sent()[before..], **asked, "{presses:?}");
                let failed = *end == "tentative";
                vcx.update(|_, cx| {
                    assert_eq!(toasts(cx) - said, usize::from(closed && failed));
                });
                if let Some(view) = gone.upgrade() {
                    view.read_with(vcx, |s, cx| {
                        assert_eq!(shown(s).as_deref(), Some(*end), "{presses:?}");
                        assert_eq!(s.failure.is_some(), failed);
                        assert!(!s.responding(cx));
                    });
                    vcx.update(|_, cx| sheet::dismiss(cx));
                    vcx.run_until_parked();
                }
            }
        }
        // Closed with an answer waiting, and answered otherwise in a new sheet: that one
        // counts, and is not overtaken.
        let before = sent().len();
        let held = daemon.hold::<methods::CalendarRespond>();
        let first = open(vcx);
        first.update(vcx, |s, cx| {
            s.respond("accepted", cx);
            s.respond("tentative", cx);
        });
        drop(first);
        vcx.update(|_, cx| sheet::dismiss(cx));
        let again = open(vcx);
        again.update(vcx, |s, cx| {
            let answer = |s: &EventSheet| s.detail.as_ref().unwrap().item.answer.clone();
            assert_eq!(answer(s).as_deref(), Some("tentative"));
            s.respond("declined", cx);
        });
        held.release();
        vcx.run_until_parked();
        assert_eq!(sent()[before..], ["accepted", "declined"]);
        drop(again);
        vcx.update(|_, cx| sheet::dismiss(cx));
        vcx.run_until_parked();
        // Another account by the time the first is answered: nothing more goes out.
        let before = sent().len();
        let held = daemon.hold::<methods::CalendarRespond>();
        let view = open(vcx);
        view.update(vcx, |s, cx| {
            s.respond("accepted", cx);
            s.respond("declined", cx);
        });
        drop(view);
        switch_account(&stores, vcx);
        held.release();
        vcx.run_until_parked();
        assert_eq!(sent()[before..], ["accepted"]);
    }
}
