//! An event is saved once its form has closed: the agenda has it, or its change, at once.
//! Refused, a notice says so, and its button opens the form as it was filled in.

use conduit_protocol::{
    CalendarDraftEdit, CalendarEditor, CalendarEventFields, CalendarWallTime, NoticeLevel, methods,
};
use gpui_kit::{App, AsyncApp};

use super::editor::{EventEditor, WIDTH};
use super::event_sheet::EventSheet;
use super::format;
use crate::l10n::ActiveL10n as _;
use crate::stores::Stores;
use crate::stores::accounts::InSession;
use crate::stores::toasts::Retry;
use crate::views::sheet;

/// A form as it was filled in.
#[derive(Clone)]
pub(super) struct Filled {
    /// The agenda's item it is of.
    pub key: Option<String>,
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
    let on_its_way = sheet::hold_quit(cx);
    cx.spawn(async move |cx: &mut AsyncApp| {
        let _on_its_way = on_its_way;
        let result = call.await;
        cx.update(|cx| {
            // The agenda's item that was a new event, and is there no more.
            let not_made = (result.as_ref().err())
                .and_then(|e| e.args.get("notMade"))
                .filter(|_| asked_in.lasts(cx))
                .cloned();
            // Opened meanwhile, an event shows as it was to be, and a series when it was.
            let open = sheet::current::<EventSheet>(cx)
                .filter(|open| Some(&open.read(cx).key) != not_made.as_ref());
            if let Some(open) = open {
                open.update(cx, |s, cx| {
                    // The next account can have the same event open.
                    if !matches!(&result, Ok(state) if state.saved) && asked_in.lasts(cx) {
                        s.goes_back(&filled, cx);
                    }
                    s.load(cx)
                });
            }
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
            let mut filled = filled;
            if let Some(key) = not_made {
                // Open to be changed, its form can still make it.
                let form = sheet::current::<EventEditor>(cx).filter(|e| e.read(cx).is_of(&key));
                if let Some(form) = form {
                    return form.update(cx, |e, cx| {
                        e.failure = Some(text);
                        e.was_not_made(cx)
                    });
                }
                filled.editor.is_new = true;
                filled.editor.series = false;
                filled.key = Some(key);
            }
            if asked_in.lasts(cx) {
                offer_again(stores, filled, text, asked_in, cx);
            }
        });
    })
    .detach();
}

fn offer_again(stores: Stores, filled: Filled, text: String, asked_in: InSession, cx: &mut App) {
    let l = cx.l10n();
    let label = format::editor_title(Some(&filled.editor), l);
    let gone = filled.key.clone().filter(|_| filled.editor.is_new);
    let about = format!("calendar-save:{}", filled.editor.token);
    let (toasts, said) = (stores.toasts.clone(), text.clone());
    let reopen = move |cx: &mut App| -> bool {
        let (stores, filled, said) = (stores.clone(), filled.clone(), said.clone());
        let main = |cx: &App| cx.try_global::<crate::AppState>()?.main_window;
        // A sheet that is just closing can still be the active one.
        let window = main(cx).or_else(|| cx.active_window());
        let Some(window) = window.filter(|_| asked_in.lasts(cx)) else {
            return false;
        };
        window
            .update(cx, |_, window, cx| {
                sheet::open(window, WIDTH, cx, move |w, cx| {
                    EventEditor::filled_in(stores, filled, said, w, cx)
                })
                .is_some()
            })
            .unwrap_or(false)
    };
    let again = reopen.clone();
    // Pressed, its window is busy until the press is over.
    let run = Retry::new(move |cx| {
        let again = again.clone();
        cx.defer(move |cx| {
            again(cx);
        })
    });
    let notice = move |cx: &mut App| {
        toasts.update(cx, |t, cx| {
            t.show_with_action(NoticeLevel::Error, text, label, run, about, cx)
        })
    };
    // Nobody would see a notice of an app that is quitting, unless another form keeps it.
    if sheet::quit_waits(cx) && !sheet::holds_quit(cx) {
        sheet::make_way(cx, move |cx| {
            if !reopen(cx) {
                notice(cx)
            }
        });
    } else {
        // The sheet of an event that is there no more has nothing to show.
        let open = sheet::current::<EventSheet>(cx);
        if open.is_some_and(|open| Some(&open.read(cx).key) == gone.as_ref()) {
            sheet::dismiss(cx);
        }
        notice(cx)
    }
}

#[cfg(test)]
mod tests {
    use serde_json::json;

    use super::*;
    use crate::views::sheet::bench::bench;

    fn editing(daemon: &crate::stores::rpc::fake::FakeDaemon) {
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
            let empty = p["fields"]["title"] == "";
            let issues = if empty {
                json!(["titleRequired"])
            } else {
                json!([])
            };
            // As the form of each token was opened: the tests type a title, if anything.
            let opened = match p["token"].as_str() {
                Some("new") => "",
                Some("change") => "Seed fair",
                _ => "Seed swap",
            };
            let changed = p["fields"]["title"] != opened || !p["movedStart"].is_null();
            Ok(json!({"fields": p["fields"], "changed": changed, "issues": issues}))
        });
    }

    /// A new event's form, and with a key that of the event it made, "Seed fair".
    fn making(daemon: &crate::stores::rpc::fake::FakeDaemon) {
        editing(daemon);
        daemon.on::<methods::CalendarEditor>(|p| {
            Ok(json!({
                "token": if p["key"].is_null() { "new" } else { "change" },
                "isNew": p["key"].is_null(), "calendars": [],
                "fields": {
                    "title": if p["key"].is_null() { "" } else { "Seed fair" },
                    "calendarId": "c", "repeat": "none",
                    "start": {"year": 2026, "month": 11, "day": 12, "hour": 9, "minute": 0},
                },
            }))
        });
    }

    /// Opened while its event is being made, a form whose first check failed saves from
    /// within. Told there that nothing was made, it is the only copy, though nothing was
    /// typed in it, until a save goes through.
    #[gpui_kit::test]
    fn a_form_told_that_nothing_was_made_is_the_only_copy(cx: &mut gpui_kit::TestAppContext) {
        let (daemon, stores, vcx) = bench(cx);
        making(&daemon);
        let saved = json!({"saved": true, "fields": {
            "title": "Seed fair", "calendarId": "c", "repeat": "none",
            "start": {"year": 2026, "month": 11, "day": 12, "hour": 9, "minute": 0},
        }});
        // The refusal is the last save's to tell.
        daemon.once::<methods::CalendarSave>(Ok(serde_json::from_value(saved).unwrap()));
        let mut refused = conduit_daemon::RpcError::internal("no");
        refused.args.insert("notMade".into(), "own".into());
        daemon.once::<methods::CalendarSave>(Err(refused));
        daemon.on::<methods::CalendarSave>(|p| Ok(json!({"fields": p["fields"], "saved": true})));
        let form = |vcx: &mut gpui_kit::VisualTestContext| {
            vcx.update(|_, cx| sheet::current::<EventEditor>(cx))
        };
        let s = stores.clone();
        vcx.update(|window, cx| super::super::editor::open(s, None, None, window, cx));
        vcx.run_until_parked();
        let held = daemon.hold::<methods::CalendarSave>();
        let editor = form(vcx).expect("the form");
        editor.update_in(vcx, |e, window, cx| {
            e.type_title("Seed fair", window, cx);
            e.save(window, cx)
        });
        vcx.run_until_parked();
        assert!(form(vcx).is_none(), "the form waits");

        daemon.once::<methods::CalendarCheckDraft>(Err(conduit_daemon::RpcError::internal("no")));
        vcx.update(|window, cx| {
            super::super::editor::open(stores, Some("own".into()), None, window, cx)
        });
        vcx.run_until_parked();
        let editor = form(vcx).expect("the event's form");
        editor.update_in(vcx, |e, window, cx| e.save(window, cx));
        vcx.run_until_parked();
        assert_eq!(daemon.calls::<methods::CalendarSave>().len(), 2);
        assert!(form(vcx).is_some(), "it saved behind the form");
        held.release();
        vcx.run_until_parked();

        vcx.update(|_, cx| cx.set_global(crate::shell::sheet::AutoAnswer(Some(false))));
        editor.update_in(vcx, |e, window, cx| {
            assert!(e.failure.is_some());
            assert!(e.editor.as_ref().unwrap().is_new);
            assert!(sheet::SheetBody::unsaved(&*e, cx), "Quit would lose it");
            sheet::SheetBody::cancel(e, window, cx);
        });
        vcx.run_until_parked();
        assert!(form(vcx).is_some(), "Cancel lost it");

        // Typed in while the next save is out, it stays. That one made the event.
        let held = daemon.hold::<methods::CalendarSave>();
        editor.update_in(vcx, |e, window, cx| e.save(window, cx));
        editor.update_in(vcx, |e, window, cx| e.type_title("Seed fairs", window, cx));
        vcx.run_until_parked();
        held.release();
        vcx.run_until_parked();
        assert!(form(vcx).is_some(), "what was typed is lost");
        editor.update_in(vcx, |e, window, cx| {
            assert!(!e.editor.as_ref().unwrap().is_new);
            assert!(sheet::SheetBody::unsaved(&*e, cx));
            e.type_title("Seed fair", window, cx)
        });
        vcx.run_until_parked();
        editor.update(vcx, |e, cx| {
            assert!(!sheet::SheetBody::unsaved(&*e, cx), "it is saved")
        });
    }

    /// The form of a new event goes with Save. Refused, the notice leads back to it; the
    /// event's own sheet, opened meanwhile, goes, and a form that is changing it stays, to
    /// make it from there. Saved there without a change, it is the only copy all the same.
    #[gpui_kit::test]
    fn a_new_event_is_made_behind_its_form(cx: &mut gpui_kit::TestAppContext) {
        let as_it_was = "its form, saved as it was";
        for opened in ["nothing", "its sheet", "its form", as_it_was] {
            let (daemon, stores, vcx) = bench(cx);
            making(&daemon);
            daemon.on::<methods::CalendarEvent>(|_| {
                Ok(json!({
                    "item": {
                        "key": "own", "kind": "event", "id": "own", "title": "Seed fair",
                        "calendarId": "c", "time": {"kind": "range"},
                        "start": {"year": 2026, "month": 11, "day": 12, "hour": 9, "minute": 0},
                    },
                    "status": "fresh",
                }))
            });
            let mut refused = conduit_daemon::RpcError::internal("no");
            refused.args.insert("notMade".into(), "own".into());
            if opened == as_it_was {
                // The refusal is the last save's to tell.
                let saved = json!({"saved": true, "fields": {
                    "title": "Seed fair", "calendarId": "c", "repeat": "none",
                    "start": {"year": 2026, "month": 11, "day": 12, "hour": 9, "minute": 0},
                }});
                daemon.once::<methods::CalendarSave>(Ok(serde_json::from_value(saved).unwrap()));
            }
            daemon.once::<methods::CalendarSave>(Err(refused));
            let form = |vcx: &mut gpui_kit::VisualTestContext| {
                vcx.update(|_, cx| sheet::current::<EventEditor>(cx))
            };
            let s = stores.clone();
            vcx.update(|window, cx| super::super::editor::open(s, None, None, window, cx));
            vcx.run_until_parked();
            let held = daemon.hold::<methods::CalendarSave>();
            let editor = form(vcx).expect("the form");
            editor.update_in(vcx, |e, window, cx| {
                e.type_title("Seed fair", window, cx);
                e.save(window, cx)
            });
            vcx.run_until_parked();
            assert_eq!(daemon.calls::<methods::CalendarSave>().len(), 1);
            assert!(form(vcx).is_none(), "the form waits");

            let s = stores.clone();
            vcx.update(|window, cx| match opened {
                "its sheet" => super::super::event_sheet::open(s, "own".into(), window, cx),
                "nothing" => {}
                _ => super::super::editor::open(s, Some("own".into()), None, window, cx),
            });
            vcx.run_until_parked();
            assert_eq!(vcx.update(|_, cx| sheet::is_open(cx)), opened != "nothing");
            if opened == as_it_was {
                let editor = form(vcx).expect("the event's form");
                editor.update_in(vcx, |e, window, cx| e.save(window, cx));
                vcx.run_until_parked();
            }
            let asked = daemon.calls::<methods::CalendarSave>().len();
            held.release();
            vcx.run_until_parked();

            let toasts = stores.toasts.read_with(vcx, |t, _| t.toasts.clone());
            if opened == "its form" {
                assert!(toasts.is_empty(), "told twice");
            } else {
                assert!(!vcx.update(|_, cx| sheet::is_open(cx)), "{opened} stays");
                let again = toasts[0].retry.clone().expect("a button");
                vcx.update(|window, cx| {
                    window.activate_window();
                    (again.0)(cx)
                });
                vcx.run_until_parked();
            }
            let editor = form(vcx).expect("the form");
            editor.update_in(vcx, |e, window, cx| {
                assert_eq!(e.fields.as_ref().unwrap().title, "Seed fair");
                assert!(e.editor.as_ref().unwrap().is_new);
                assert!(e.failure.is_some());
                assert!(sheet::SheetBody::unsaved(&*e, cx), "Quit would lose it");
                daemon.on::<methods::CalendarSave>(|p| {
                    Ok(json!({"fields": p["fields"], "saved": true}))
                });
                e.save(window, cx)
            });
            vcx.run_until_parked();
            assert!(form(vcx).is_none());
            assert_eq!(daemon.calls::<methods::CalendarSave>().len(), asked + 1);
        }
    }

    /// Quit waits for a change on its way. Refused then, the form is there again as it was
    /// filled in, and the app stays, also where an event was opened meanwhile.
    #[gpui_kit::test]
    fn quit_waits_for_a_change_and_a_refusal_keeps_the_app(cx: &mut gpui_kit::TestAppContext) {
        use std::{cell::Cell, rc::Rc};
        let (daemon, stores, vcx) = bench(cx);
        editing(&daemon);
        vcx.update(|window, _| window.activate_window());
        let form = |vcx: &mut gpui_kit::VisualTestContext| {
            vcx.update(|_, cx| sheet::current::<EventEditor>(cx))
        };
        for (refused, event) in [(false, false), (true, false), (true, true)] {
            vcx.update(|_, cx| sheet::dismiss(cx));
            vcx.run_until_parked();
            let s = stores.clone();
            vcx.update(|window, cx| {
                super::super::editor::open(s, Some("ev".into()), None, window, cx)
            });
            vcx.run_until_parked();
            daemon.once::<methods::CalendarSave>(if refused {
                Err(conduit_daemon::RpcError::internal("no"))
            } else {
                Ok(serde_json::from_value(json!({
                    "fields": daemon.calls::<methods::CalendarCheckDraft>()[0]["fields"],
                    "saved": true,
                }))
                .unwrap())
            });
            let held = daemon.hold::<methods::CalendarSave>();
            let editor = form(vcx).expect("the form");
            vcx.update(|window, cx| {
                editor.update(cx, |e, cx| {
                    e.type_title("Seed fair", window, cx);
                    e.save(window, cx)
                })
            });
            vcx.run_until_parked();
            let quits = Rc::new(Cell::new(0));
            let counted = quits.clone();
            vcx.update(|_, cx| {
                sheet::quit_with(cx, Rc::new(move |_| counted.set(counted.get() + 1)))
            });
            vcx.run_until_parked();
            assert_eq!(quits.get(), 0, "it didn't wait");
            if event {
                vcx.update(|window, cx| {
                    super::super::event_sheet::open(stores.clone(), "ev".into(), window, cx)
                });
                vcx.run_until_parked();
                assert!(
                    vcx.update(|_, cx| sheet::current::<EventSheet>(cx))
                        .is_some()
                );
                vcx.update(|window, _| window.activate_window());
            }
            held.release();
            vcx.run_until_parked();
            // A sheet that Quit closes has a moment to go.
            vcx.executor()
                .advance_clock(std::time::Duration::from_secs(1));
            vcx.run_until_parked();
            assert_eq!(quits.get(), usize::from(!refused));
            assert_eq!(form(vcx).is_some(), refused);
        }
        let editor = form(vcx).expect("the form again");
        editor.read_with(vcx, |e, _| {
            assert_eq!(e.fields.as_ref().unwrap().title, "Seed fair")
        });
    }

    /// Of two refused while Quit waits, the first has its form again and the second its
    /// notice. One saved after Quit was asked for is waited for, too.
    #[gpui_kit::test]
    fn quit_waits_for_every_change_and_loses_none(cx: &mut gpui_kit::TestAppContext) {
        use std::{cell::Cell, rc::Rc};
        for refused in [false, true] {
            let (daemon, stores, vcx) = bench(cx);
            editing(&daemon);
            vcx.update(|window, _| window.activate_window());
            let fields = |title: &str| CalendarEventFields {
                title: title.into(),
                ..serde_json::from_value(json!({
                    "title": "", "description": "", "location": "", "calendarId": "c",
                    "allDay": false, "repeat": "none", "attendees": [],
                    "start": {"year": 2026, "month": 11, "day": 12, "hour": 9, "minute": 0},
                }))
                .unwrap()
            };
            let save = |title: &str, vcx: &mut gpui_kit::VisualTestContext| {
                let editor = serde_json::from_value(json!({
                    "token": title, "isNew": false, "calendars": [],
                    "fields": serde_json::to_value(fields("As it was")).unwrap(),
                }))
                .unwrap();
                daemon.once::<methods::CalendarSave>(if refused {
                    Err(conduit_daemon::RpcError::internal("no"))
                } else {
                    Ok(
                        serde_json::from_value(json!({"fields": fields(title), "saved": true}))
                            .unwrap(),
                    )
                });
                let filled = Filled {
                    key: None,
                    editor,
                    fields: fields(title),
                    start: None,
                };
                vcx.update(|_, cx| send(&stores, filled, cx));
                vcx.run_until_parked();
            };
            let held = daemon.hold::<methods::CalendarSave>();
            save("Seed fair", vcx);
            let quits = Rc::new(Cell::new(0));
            let counted = quits.clone();
            vcx.update(|_, cx| {
                sheet::quit_with(cx, Rc::new(move |_| counted.set(counted.get() + 1)))
            });
            vcx.run_until_parked();
            save("Plant swap", vcx);
            assert_eq!(daemon.calls::<methods::CalendarSave>().len(), 2);
            held.release_one();
            vcx.run_until_parked();
            assert_eq!(quits.get(), 0, "it did not wait for the second");
            held.release_one();
            vcx.run_until_parked();
            assert_eq!(quits.get(), usize::from(!refused));
            let form = vcx.update(|_, cx| sheet::current::<EventEditor>(cx));
            let told = stores.toasts.read_with(vcx, |t, _| t.toasts.len());
            assert_eq!((form.is_some(), told), (refused, usize::from(refused)));
            vcx.update(|_, cx| sheet::dismiss(cx));
            vcx.run_until_parked();
        }
    }

    /// A Save that waits for the check is taken back with the form, and a start picked just
    /// before it goes along where that check fails.
    #[gpui_kit::test]
    fn a_save_that_waits_for_its_check(cx: &mut gpui_kit::TestAppContext) {
        for discarded in [true, false] {
            let (daemon, stores, vcx) = bench(cx);
            editing(&daemon);
            daemon
                .on::<methods::CalendarSave>(|p| Ok(json!({"fields": p["fields"], "saved": true})));
            vcx.update(|_, cx| cx.set_global(crate::shell::sheet::AutoAnswer(Some(true))));
            vcx.update(|window, cx| {
                super::super::editor::open(stores.clone(), Some("ev".into()), None, window, cx)
            });
            vcx.run_until_parked();
            let editor = vcx
                .update(|_, cx| sheet::current::<EventEditor>(cx))
                .expect("the form");
            if !discarded {
                daemon.once::<methods::CalendarCheckDraft>(Err(
                    conduit_daemon::RpcError::internal("no"),
                ));
            }
            let check = daemon.hold::<methods::CalendarCheckDraft>();
            let start: CalendarWallTime = serde_json::from_value(
                json!({"year": 2026, "month": 11, "day": 14, "hour": 18, "minute": 30}),
            )
            .unwrap();
            editor.update_in(vcx, |e, window, cx| {
                if discarded {
                    e.type_title("Seed fair", window, cx);
                } else {
                    e.set_start(start.clone(), cx);
                }
                e.save(window, cx);
                if discarded {
                    sheet::SheetBody::cancel(e, window, cx);
                }
            });
            vcx.run_until_parked();
            check.release();
            vcx.run_until_parked();
            let saves = daemon.calls::<methods::CalendarSave>();
            if discarded {
                assert!(saves.is_empty(), "a discarded change was saved");
            } else {
                assert_eq!(saves.len(), 1);
                assert_eq!(
                    saves[0]["movedStart"],
                    serde_json::to_value(&start).unwrap()
                );
            }
        }
    }

    /// Save pressed before the daemon has said what stops it waits for that, with the form.
    #[gpui_kit::test]
    fn what_stops_a_save_is_said_in_the_form(cx: &mut gpui_kit::TestAppContext) {
        let (daemon, stores, vcx) = bench(cx);
        editing(&daemon);
        daemon.on::<methods::CalendarSave>(|p| {
            Ok(json!({"fields": p["fields"], "saved": false, "issues": ["titleRequired"]}))
        });
        vcx.update(|window, cx| {
            super::super::editor::open(stores.clone(), Some("ev".into()), None, window, cx)
        });
        vcx.run_until_parked();
        let form = |vcx: &mut gpui_kit::VisualTestContext| {
            vcx.update(|_, cx| sheet::current::<EventEditor>(cx))
        };
        let editor = form(vcx).expect("the form");
        vcx.update(|window, cx| {
            editor.update(cx, |e, cx| {
                e.type_title("", window, cx);
                e.save(window, cx)
            })
        });
        vcx.run_until_parked();
        let editor = form(vcx).expect("the form stays");
        editor.read_with(vcx, |e, _| {
            assert!(e.attempted);
            assert_eq!(e.issues, ["titleRequired"]);
        });
        assert_eq!(stores.toasts.read_with(vcx, |t, _| t.toasts.len()), 0);
    }

    /// An open event is as it was stored once its change is refused, before it has been
    /// read again: a series repeats again, and keeps its times. Another event's sheet stays
    /// as it is, and so does the same event's in the next account.
    #[gpui_kit::test]
    fn an_open_event_goes_back_at_once(cx: &mut gpui_kit::TestAppContext) {
        for (open, series, switched, title, hour) in [
            ("ev", false, false, "Seed swap", 9),
            ("ev", true, false, "Seed swap", 18),
            ("other", false, false, "Seed fair", 18),
            ("ev", false, true, "Seed fair", 18),
        ] {
            let (daemon, stores, vcx) = bench(cx);
            editing(&daemon);
            if series {
                daemon.on::<methods::CalendarEditor>(|_| {
                    Ok(json!({
                        "token": "ed-1", "isNew": false, "series": true, "calendars": [],
                        "fields": {
                            "title": "Seed swap", "calendarId": "c", "repeat": "weekly",
                            "start": {"year": 2026, "month": 11, "day": 12, "hour": 9, "minute": 0},
                        },
                    }))
                });
            }
            daemon.once::<methods::CalendarSave>(Err(conduit_daemon::RpcError::internal("no")));
            let s = stores.clone();
            vcx.update(|window, cx| {
                super::super::editor::open(s, Some("ev".into()), None, window, cx)
            });
            vcx.run_until_parked();
            let held = daemon.hold::<methods::CalendarSave>();
            let editor = vcx
                .update(|_, cx| sheet::current::<EventEditor>(cx))
                .expect("the form");
            editor.update_in(vcx, |e, window, cx| {
                e.type_title("Seed fair", window, cx);
                e.save(window, cx)
            });
            vcx.run_until_parked();
            if switched {
                crate::views::sheet::bench::switch_account(&stores, vcx);
            }
            daemon.on::<methods::CalendarEvent>(move |_| {
                Ok(json!({
                    "item": {
                        "key": open, "kind": "event", "id": open, "title": "Seed fair",
                        "calendarId": "c", "location": "Pier", "time": {"kind": "range"},
                        "start": {"year": 2026, "month": 11, "day": 12, "hour": 18, "minute": 0},
                    },
                    "description": "Bring a rope", "attendeeCount": 2, "status": "fresh",
                }))
            });
            vcx.update(|window, cx| {
                super::super::event_sheet::open(stores.clone(), open.into(), window, cx)
            });
            vcx.run_until_parked();
            let reads = daemon.hold::<methods::CalendarEvent>();
            held.release();
            vcx.run_until_parked();
            let event = vcx
                .update(|_, cx| sheet::current::<EventSheet>(cx))
                .expect("the event");
            event.read_with(vcx, |s, _| {
                let shown = s.detail.as_ref().expect("no gap while it is read");
                assert_eq!(
                    (shown.item.title.as_str(), shown.item.start.hour),
                    (title, hour)
                );
                let typed = open == "other" || switched;
                assert_eq!(shown.item.recurring, series);
                assert_eq!(shown.repeat, if series { "weekly" } else { "none" });
                assert_eq!(shown.item.location.is_some(), typed);
                assert_eq!(shown.description.is_some(), typed);
                assert_eq!(shown.attendee_count, if typed { 2 } else { 0 });
            });
            assert_eq!(
                daemon.calls::<methods::CalendarEvent>().len(),
                2,
                "read again"
            );
            reads.release();
            vcx.update(|_, cx| sheet::dismiss(cx));
            vcx.run_until_parked();
        }
    }

    /// The form goes with Save. Refused, a notice says so, and its button opens the form
    /// with what was typed, over the event as it is stored.
    #[gpui_kit::test]
    fn a_refused_change_leads_back_to_the_form(cx: &mut gpui_kit::TestAppContext) {
        let (daemon, stores, vcx) = bench(cx);
        editing(&daemon);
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
        // Opened meanwhile, the event is read again once the change is refused.
        let titled = |title: &str| {
            serde_json::from_value(json!({
                "item": {
                    "key": "ev", "kind": "event", "id": "ev", "title": title, "calendarId": "c",
                    "start": {"year": 2026, "month": 11, "day": 12, "hour": 9, "minute": 0},
                    "time": {"kind": "range"},
                },
                "status": "fresh",
            }))
            .unwrap()
        };
        daemon.once::<methods::CalendarEvent>(Ok(titled("Seed fair")));
        let reads = daemon.hold::<methods::CalendarEvent>();
        vcx.update(|window, cx| {
            super::super::event_sheet::open(stores.clone(), "ev".into(), window, cx)
        });
        vcx.run_until_parked();

        daemon.once::<methods::CalendarEvent>(Ok(titled("Seed swap")));
        drop(held);
        vcx.run_until_parked();
        assert_eq!(daemon.calls::<methods::CalendarEvent>().len(), 2);
        reads.release_newest();
        vcx.run_until_parked();
        reads.release();
        vcx.run_until_parked();
        let event = vcx
            .update(|_, cx| sheet::current::<EventSheet>(cx))
            .expect("the event");
        let title = |vcx: &mut gpui_kit::VisualTestContext| {
            event.read_with(vcx, |s, _| s.detail.as_ref().map(|d| d.item.title.clone()))
        };
        assert_eq!(title(vcx).as_deref(), Some("Seed swap"), "the older read");
        daemon.once::<methods::CalendarEvent>(Err(conduit_daemon::RpcError::internal("no")));
        event.update(vcx, |s, cx| s.load(cx));
        vcx.run_until_parked();
        assert_eq!(title(vcx), None, "it can be what was refused");
        vcx.update(|_, cx| sheet::dismiss(cx));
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
        let held = daemon.hold::<methods::CalendarSave>();
        vcx.update(|window, cx| editor.update(cx, |e, cx| e.save(window, cx)));
        vcx.run_until_parked();
        assert!(form(vcx).is_none());
        assert_eq!(daemon.calls::<methods::CalendarSave>().len(), 2);
        // Saved, it is read again as well: a series shows its new times only then.
        vcx.update(|window, cx| {
            super::super::event_sheet::open(stores.clone(), "ev".into(), window, cx)
        });
        vcx.run_until_parked();
        let reads = daemon.calls::<methods::CalendarEvent>().len();
        drop(held);
        vcx.run_until_parked();
        assert_eq!(daemon.calls::<methods::CalendarEvent>().len(), reads + 1);
    }
}
