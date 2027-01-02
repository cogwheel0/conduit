//! What the page is told while the model is at work on it, and after.

use std::sync::{Arc, Mutex};

use conduit_protocol::NotesChanged;
use gpui_kit::{TestAppContext, VisualTestContext};

use super::*;
use crate::stores::rpc::fake::{FakeDaemon, Hold};
use crate::views::notes::area::NotesArea;

const SHORT: &str = "Ridge at dawn";
const THEIRS: &str = "Ridge at dawn. Bring rope.";
const BETTER: &str = "Better words";

/// A note open in its pane, and what is stored of it: `Err` with the code that
/// reading it is refused with.
struct Shared<'a> {
    daemon: FakeDaemon,
    stores: Stores,
    area: Entity<NotesArea>,
    pane: Entity<NotePane>,
    stored: Arc<Mutex<Result<NoteDetail, &'static str>>>,
    vcx: &'a mut VisualTestContext,
}

impl<'a> Shared<'a> {
    fn open(cx: &'a mut TestAppContext) -> Self {
        let (daemon, stores, area, vcx) = bench::open(cx);
        let pane = bench::pane(&area, vcx);
        let stored = Arc::new(Mutex::new(Ok(bench::detail("n1", "main", SHORT))));
        let read = stored.clone();
        daemon.on::<methods::NotesGet>(move |_| {
            let note = read.lock().unwrap().clone();
            let note = note.map_err(|code| conduit_daemon::protocol::error(code, "refused"))?;
            Ok(serde_json::to_value(NoteResult { note: Some(note) }).unwrap())
        });
        let write = stored.clone();
        daemon.on::<methods::NotesSave>(move |p| {
            let mut stored = write.lock().unwrap();
            let note = stored.as_mut().unwrap();
            // With the title alone saved, the stored text is left as it is.
            if p["ops"] != p["baseOps"] {
                note.ops = p["ops"].as_array().unwrap().clone();
                note.markdown = note.ops[0]["insert"].as_str().unwrap().trim_end().into();
            }
            note.summary.title = p["title"].as_str().unwrap().into();
            Ok(serde_json::to_value(&*note).unwrap())
        });
        daemon.on::<methods::NotesEnhance>(|_| {
            Ok(serde_json::json!({ "ops": [{ "insert": format!("{BETTER}\n") }] }))
        });
        daemon.on::<methods::NotesGenerateTitle>(|_| {
            Ok(serde_json::json!({ "title": "Better title" }))
        });
        Self {
            daemon,
            stores,
            area,
            pane,
            stored,
            vcx,
        }
    }

    /// The model is asked, and its answer held.
    fn asks(&mut self, action: AiAction) -> Hold {
        let held = match action {
            AiAction::Title => self.daemon.hold::<methods::NotesGenerateTitle>(),
            AiAction::Enhance => self.daemon.hold::<methods::NotesEnhance>(),
        };
        self.pane.update_in(self.vcx, |p, window, cx| match action {
            AiAction::Title => p.generate_title(window, cx),
            AiAction::Enhance => p.enhance(window, cx),
        });
        self.vcx.run_until_parked();
        assert_eq!(self.pane.read_with(self.vcx, |p, _| p.ai), Some(action));
        held
    }

    fn lets_go(&mut self, held: Hold) {
        drop(held);
        self.vcx.run_until_parked();
    }

    fn store(&self, change: impl FnOnce(&mut NoteDetail)) {
        let mut stored = self.stored.lock().unwrap();
        change(stored.as_mut().unwrap());
    }

    fn store_text(&self, text: &str) {
        self.store(|note| {
            note.ops = vec![serde_json::json!({ "insert": format!("{text}\n") })];
            note.markdown = text.into();
        });
    }

    fn says_changed(&mut self) {
        self.stores.connection.update(self.vcx, |_, cx| {
            cx.emit(ConnectionEvent::Daemon(Box::new(
                conduit_protocol::Event::NotesChanged(NotesChanged {
                    note_id: None,
                    delete_refused: None,
                }),
            )))
        });
        self.vcx.run_until_parked();
    }

    fn wait(&mut self, time: Duration) {
        self.vcx.executor().advance_clock(time);
        self.vcx.run_until_parked();
    }

    fn text(&mut self) -> String {
        bench::text(&self.pane, self.vcx)
    }

    fn title(&mut self) -> String {
        self.pane
            .read_with(self.vcx, |p, cx| p.title.read(cx).value().to_string())
    }

    fn type_title(&mut self, title: &str) {
        self.pane.update_in(self.vcx, |p, window, cx| {
            p.title
                .update(cx, |t, cx| t.set_value(title.to_string(), window, cx));
            p.edited(cx)
        });
    }

    fn can_be_typed_in(&mut self) -> bool {
        self.pane.read_with(self.vcx, |p, cx| {
            let locked = p.editor.read(cx).is_read_only();
            assert_eq!(p.editable(), !locked);
            !locked
        })
    }

    fn load(&mut self) -> Load {
        self.pane.read_with(self.vcx, |p, _| p.load.clone())
    }

    fn last_said(&mut self) -> Option<String> {
        self.stores
            .toasts
            .read_with(self.vcx, |t, _| t.toasts.last().map(|t| t.message.clone()))
    }

    fn saves(&self) -> Vec<Value> {
        self.daemon.calls::<methods::NotesSave>()
    }
}

fn words() -> L10n {
    L10n::new("en")
}

/// Nothing came meanwhile: the answers go in, and are saved.
#[gpui_kit::test]
fn the_models_answers_go_into_the_note(cx: &mut TestAppContext) {
    let mut note = Shared::open(cx);
    let held = note.asks(AiAction::Title);
    note.lets_go(held);
    assert_eq!(note.title(), "Better title");
    note.wait(SAVE_DELAY);
    let held = note.asks(AiAction::Enhance);
    assert!(!note.can_be_typed_in());
    note.says_changed();
    note.lets_go(held);
    assert_eq!(note.text(), BETTER);
    assert_eq!(note.last_said(), Some(words().desktop_note_enhanced()));
    assert!(note.can_be_typed_in());
    note.wait(SAVE_DELAY);
    let saves = note.saves();
    assert_eq!(saves.len(), 2, "{saves:?}");
    assert_eq!(saves[1]["title"], "Better title");
}

/// Where the server has no models at all, that is what is said, not that it failed.
#[gpui_kit::test]
fn a_server_without_models_is_named_as_the_reason(cx: &mut TestAppContext) {
    for action in [AiAction::Title, AiAction::Enhance] {
        let mut note = Shared::open(cx);
        let none = || {
            Err(conduit_daemon::protocol::error(
                "capability.unsupported",
                "no models",
            ))
        };
        note.daemon
            .on::<methods::NotesGenerateTitle>(move |_| none());
        note.daemon.on::<methods::NotesEnhance>(move |_| none());
        let held = note.asks(action);
        note.lets_go(held);
        assert_eq!(
            note.last_said(),
            Some(words().no_models_available()),
            "{action:?}"
        );
        assert!(note.can_be_typed_in());
    }
}

/// Ordering: somebody else's words come while the note is being enhanced, whether the
/// note was asked for before the press, or told as changed after it. They don't come
/// under the model, show once it has answered or failed, and nothing is saved over them.
#[gpui_kit::test]
fn words_that_come_while_the_model_works_are_kept(cx: &mut TestAppContext) {
    for asked_before in [true, false] {
        for fails in [false, true] {
            let what = format!("asked before: {asked_before}, fails: {fails}");
            let mut note = Shared::open(cx);
            if fails {
                note.daemon.on::<methods::NotesEnhance>(|_| {
                    Err(conduit_daemon::protocol::error("rpc.timeout", "no answer"))
                });
            }
            note.store_text(THEIRS);
            let read = asked_before.then(|| {
                let read = note.daemon.hold::<methods::NotesGet>();
                note.says_changed();
                read
            });
            let model = note.asks(AiAction::Enhance);
            match read {
                Some(read) => note.lets_go(read),
                None => note.says_changed(),
            }
            assert_eq!(note.text(), SHORT, "{what}");
            assert!(!note.can_be_typed_in(), "{what}");

            note.lets_go(model);
            assert_eq!(note.text(), THEIRS, "{what}");
            assert_eq!(note.last_said(), Some(words().failed_to_enhance_note()));
            assert!(note.can_be_typed_in(), "{what}");
            note.wait(NOTE_REST);
            assert_eq!(note.saves().len(), 0, "{what}");
        }
    }
}

/// Ordering: the note's title is saved, and what is stored by then has somebody else's
/// text, which isn't shown yet. The note is enhanced, and the model answers once the page
/// has rested. Their text stays. The page's own text, which the server writes its own
/// way, is enhanced.
#[gpui_kit::test]
fn a_text_that_came_with_a_save_unseen_is_not_written_over(cx: &mut TestAppContext) {
    for theirs in [true, false] {
        let mut note = Shared::open(cx);
        if theirs {
            note.store_text(THEIRS);
            note.type_title("Ridge walk");
        } else {
            note.daemon.on::<methods::NotesSave>({
                let stored = note.stored.clone();
                move |_| {
                    let mut stored = stored.lock().unwrap();
                    let note = stored.as_mut().unwrap();
                    note.ops = vec![serde_json::json!({ "insert": "Cairn, rewritten\n" })];
                    note.markdown = "Cairn, rewritten".into();
                    Ok(serde_json::to_value(&*note).unwrap())
                }
            });
            note.pane.update(note.vcx, |p, cx| {
                p.editor.update(cx, |e, cx| e.insert_text("Cairn. ", cx))
            });
        }
        note.wait(SAVE_DELAY);
        assert_eq!(note.saves().len(), 1);
        assert_ne!(note.text(), THEIRS);

        let model = note.asks(AiAction::Enhance);
        note.wait(NOTE_REST);
        note.lets_go(model);
        let (text, said) = match theirs {
            true => (THEIRS, words().failed_to_enhance_note()),
            false => (BETTER, words().desktop_note_enhanced()),
        };
        assert_eq!(note.text(), text);
        assert_eq!(note.last_said(), Some(said));
        note.wait(SAVE_DELAY);
        assert_eq!(note.saves().len(), if theirs { 1 } else { 2 });
    }
}

/// Ordering: the model has failed, the note is read again, and it changes before that
/// read's answer is there. The change shows.
#[gpui_kit::test]
fn a_change_during_the_read_after_the_model_shows(cx: &mut TestAppContext) {
    let mut note = Shared::open(cx);
    note.daemon.on::<methods::NotesEnhance>(|_| {
        Err(conduit_daemon::protocol::error("rpc.timeout", "no answer"))
    });
    let model = note.asks(AiAction::Enhance);
    let read = note.daemon.hold::<methods::NotesGet>();
    let reads = note.daemon.calls::<methods::NotesGet>().len();
    note.lets_go(model);
    assert_eq!(note.daemon.calls::<methods::NotesGet>().len(), reads + 1);
    note.store_text(THEIRS);
    note.says_changed();
    note.lets_go(read);
    assert_eq!(note.text(), THEIRS);
    assert!(note.can_be_typed_in());
}

/// So it is where the page was just written in: it stays until it has rested, and
/// their words show then.
#[gpui_kit::test]
fn words_that_come_during_the_rest_are_kept_from_the_model(cx: &mut TestAppContext) {
    let mut note = Shared::open(cx);
    note.pane.update(note.vcx, |p, cx| {
        p.editor.update(cx, |e, cx| e.insert_text("Cairn. ", cx))
    });
    note.wait(SAVE_DELAY);
    let mine = note.text();
    let model = note.asks(AiAction::Enhance);
    note.store_text(THEIRS);
    note.says_changed();
    note.lets_go(model);
    assert_eq!(note.text(), mine);
    assert_eq!(note.last_said(), Some(words().failed_to_enhance_note()));
    note.wait(NOTE_REST + Duration::from_secs(2));
    assert_eq!(note.text(), THEIRS);
    assert_eq!(note.saves().len(), 1);
}

/// Ordering: a file is attached on another device while a note just written in is being
/// enhanced, then a word is typed before the page has rested. The card is shown, and the
/// save doesn't take the file out.
#[gpui_kit::test]
fn a_file_attached_elsewhere_while_the_model_works_is_kept(cx: &mut TestAppContext) {
    let mut note = Shared::open(cx);
    let write = |note: &mut Shared, words: &str| {
        note.pane.update(note.vcx, |p, cx| {
            p.editor.update(cx, |e, cx| e.insert_text(words, cx))
        });
        note.wait(SAVE_DELAY);
    };
    write(&mut note, "Cairn. ");
    let model = note.asks(AiAction::Enhance);
    note.store(|note| {
        let link = "/api/v1/files/f1/content";
        note.ops.extend([
            serde_json::json!({ "insert": "tide.wav", "attributes": { "link": link } }),
            serde_json::json!({ "insert": "\n" }),
        ]);
        note.markdown = format!("{}\n\n[tide.wav]({link})", note.markdown);
    });
    note.says_changed();
    note.lets_go(model);
    let cards = |note: &mut Shared| {
        let cards = |p: &NotePane, cx: &App| p.editor.read(cx).cards().len();
        note.pane.read_with(note.vcx, cards)
    };
    assert_eq!(cards(&mut note), 1);
    assert!(note.can_be_typed_in());

    write(&mut note, "Moss. ");
    let saved = note.saves().pop().unwrap();
    let text = saved["ops"].to_string();
    assert!(text.contains("Moss. "), "{text}");
    assert!(
        text.contains("/api/v1/files/f1/content"),
        "taken out: {text}"
    );
}

/// Ordering: a title or an enhancement is asked for, the server says that the note may
/// not be edited, or not read, any more, then the model answers. Nothing of it is put
/// in, and that it failed is said.
#[gpui_kit::test]
fn an_answer_for_a_note_no_longer_ones_own_to_edit_goes_nowhere(cx: &mut TestAppContext) {
    for action in [AiAction::Title, AiAction::Enhance] {
        for readable in [true, false] {
            let what = format!("{action:?}, readable: {readable}");
            let mut note = Shared::open(cx);
            let model = note.asks(action);
            if readable {
                note.store(|note| note.summary.can_edit = false);
            } else {
                *note.stored.lock().unwrap() = Err("rpc.unauthorized");
            }
            note.says_changed();
            note.lets_go(model);
            assert_eq!(note.text(), SHORT, "{what}");
            assert_eq!(note.title(), "Trail log", "{what}");
            assert!(!note.can_be_typed_in(), "{what}");
            let load = match readable {
                true => Load::Ready,
                false => Load::NoAccess,
            };
            assert_eq!(note.load(), load, "{what}");
            let said = match action {
                AiAction::Title => words().failed_to_generate_title(),
                AiAction::Enhance => words().failed_to_enhance_note(),
            };
            assert_eq!(note.last_said(), Some(said), "{what}");
            note.wait(NOTE_REST);
            assert_eq!(note.saves().len(), 0, "{what}");
        }
    }
}

/// The right to edit goes while the page rests after it was written in, with the model at
/// work or not: it is locked as that is heard, not after the rest.
#[gpui_kit::test]
fn a_page_just_written_in_locks_as_the_right_to_edit_goes(cx: &mut TestAppContext) {
    for enhanced in [true, false] {
        let mut note = Shared::open(cx);
        note.pane.update(note.vcx, |p, cx| {
            p.editor.update(cx, |e, cx| e.insert_text("Cairn. ", cx))
        });
        note.wait(SAVE_DELAY);
        let mine = note.text();
        let model = enhanced.then(|| note.asks(AiAction::Enhance));
        note.store(|note| note.summary.can_edit = false);
        note.says_changed();
        drop(model);
        // A change just after the page's own save is looked at a little later.
        note.wait(Duration::from_secs(2));
        assert!(!note.can_be_typed_in(), "enhanced: {enhanced}");
        assert_eq!(note.text(), mine);
    }
}

/// A title is written for the text that the model was given: somebody else's words come
/// meanwhile, and it is left out. One's own, saved or on their way, don't keep it out.
#[gpui_kit::test]
fn a_title_for_a_text_changed_elsewhere_is_left_out(cx: &mut TestAppContext) {
    for (what, title) in [
        ("theirs", "Trail log"),
        ("mine", "Better title"),
        ("mine, on its way", "Better title"),
    ] {
        let mut note = Shared::open(cx);
        let model = note.asks(AiAction::Title);
        let write = |note: &mut Shared| {
            note.pane.update(note.vcx, |p, cx| {
                p.editor.update(cx, |e, cx| e.insert_text("Cairn. ", cx))
            });
        };
        let save = (what == "mine, on its way").then(|| note.daemon.hold::<methods::NotesSave>());
        if what == "theirs" {
            note.store_text(THEIRS);
            note.says_changed();
        } else {
            write(&mut note);
            note.wait(SAVE_DELAY);
            assert_eq!(note.saves().len(), 1);
            if save.is_some() {
                write(&mut note);
            }
        }
        note.lets_go(model);
        assert_eq!(note.title(), title, "{what}");
        let failed = (what == "theirs").then(|| words().failed_to_generate_title());
        assert_eq!(note.last_said(), failed, "{what}");
        if what == "theirs" {
            assert_eq!(note.text(), THEIRS);
        }
    }
}

/// A title typed, or changed elsewhere, while the model writes one stays.
#[gpui_kit::test]
fn a_title_that_comes_while_the_model_writes_one_stays(cx: &mut TestAppContext) {
    for typed in [true, false] {
        let mut note = Shared::open(cx);
        let model = note.asks(AiAction::Title);
        if typed {
            note.type_title("Ridge walk");
        } else {
            note.store(|note| note.summary.title = "Ridge walk".into());
            note.says_changed();
        }
        note.lets_go(model);
        assert_eq!(note.title(), "Ridge walk", "typed: {typed}");
        note.wait(SAVE_DELAY);
        let saved: Vec<Value> = note.saves().iter().map(|s| s["title"].clone()).collect();
        let expected: &[&str] = if typed { &["Ridge walk"] } else { &[] };
        assert_eq!(saved, expected, "typed: {typed}");
    }
}

/// A note that may not be read any more says so where the open page learns it, too,
/// and after words were given up. It shows again once it may be read: as the notes
/// change, or as the window comes to the front, also after asking failed once.
#[gpui_kit::test]
fn a_note_that_may_not_be_read_says_so_until_it_may(cx: &mut TestAppContext) {
    let mut note = Shared::open(cx);
    for by_discard in [false, true] {
        let was = note.stored.lock().unwrap().clone();
        *note.stored.lock().unwrap() = Err("rpc.unauthorized");
        if by_discard {
            note.pane
                .update_in(note.vcx, |p, window, cx| p.discard_changes(window, cx));
            note.vcx.run_until_parked();
        } else {
            note.says_changed();
        }
        assert_eq!(note.load(), Load::NoAccess);
        note.says_changed();
        assert_eq!(note.load(), Load::NoAccess);
        *note.stored.lock().unwrap() = Err("rpc.timeout");
        note.says_changed();
        assert_eq!(note.load(), Load::NoAccess, "asking failed");

        *note.stored.lock().unwrap() = was;
        if by_discard {
            note.vcx.deactivate_window();
            note.vcx.run_until_parked();
            note.vcx.update(|window, _| window.activate_window());
            note.vcx.run_until_parked();
        } else {
            note.says_changed();
        }
        assert_eq!(note.load(), Load::Ready, "by discard: {by_discard}");
        assert_eq!(note.text(), SHORT);
        assert!(note.can_be_typed_in());
    }
}

/// Stopped while the model is at work: the text is free, somebody else's words show,
/// and the answer that still comes goes nowhere. It can be asked for again.
#[gpui_kit::test]
fn a_stopped_enhancement_never_comes(cx: &mut TestAppContext) {
    let mut note = Shared::open(cx);
    let model = note.asks(AiAction::Enhance);
    note.store_text(THEIRS);
    note.says_changed();
    assert_eq!(note.text(), SHORT);
    note.pane.update_in(note.vcx, |p, window, cx| {
        p.run(Command::StopEnhancing, window, cx)
    });
    note.vcx.run_until_parked();
    assert!(note.can_be_typed_in());
    assert_eq!(note.text(), THEIRS);
    note.lets_go(model);
    assert_eq!(note.text(), THEIRS);
    assert_eq!(note.last_said(), None);

    let model = note.asks(AiAction::Enhance);
    note.lets_go(model);
    assert_eq!(note.text(), BETTER);
}

/// A note left while it is enhanced, whose pane stays for a save still out and is shown
/// again: nothing of the answer came.
#[gpui_kit::test]
fn a_note_left_while_it_is_enhanced_stays_as_it_was(cx: &mut TestAppContext) {
    use crate::stores::navigation::AreaItem;
    let mut note = Shared::open(cx);
    let save = note.daemon.hold::<methods::NotesSave>();
    note.pane.update(note.vcx, |p, cx| {
        p.editor.update(cx, |e, cx| e.insert_text("Cairn. ", cx))
    });
    note.wait(SAVE_DELAY);
    let mine = note.text();
    let model = note.asks(AiAction::Enhance);
    for item in [AreaItem::AllNotes, AreaItem::Note("n1".into())] {
        note.stores
            .navigation
            .update(note.vcx, |n, cx| n.open_item(item, cx));
        note.vcx.run_until_parked();
    }
    assert_eq!(bench::pane(&note.area, note.vcx), note.pane);
    note.lets_go(model);
    note.lets_go(save);
    assert_eq!(note.text(), mine);
    assert!(note.can_be_typed_in());
    note.wait(NOTE_REST);
    assert_eq!(note.saves().len(), 1);
}
