//! What is dictated last, where the note isn't shown any more by then.

use super::*;
use crate::stores::dictation::Phase;
use crate::stores::navigation::AreaItem;

#[derive(Clone, Copy, Debug, PartialEq)]
enum Goes {
    ToAnotherNote,
    ToAnotherPage,
    /// To another page, and then from the note, before the words are there.
    ToBoth,
    /// And back to the note, before the page changed.
    AndBack,
    /// The window closes after another page was asked for.
    PageThenWindow,
}

/// A note is left, or its page is, while its last words are being transcribed: they come
/// into the page they were said for, and are saved there. However long they take, once the
/// note was left: the page asked for before that isn't wanted any more.
#[gpui_kit::test]
fn the_last_words_come_after_the_note_was_left(cx: &mut gpui_kit::TestAppContext) {
    use Goes::*;
    for goes in [
        ToAnotherNote,
        ToAnotherPage,
        ToBoth,
        AndBack,
        PageThenWindow,
    ] {
        let (daemon, stores, area, vcx) = bench::open(cx);
        daemon.on::<methods::NotesSave>(|p| {
            let page = p["pageId"].as_str().unwrap_or("main").to_string();
            Ok(serde_json::to_value(bench::detail("n1", &page, "kept")).unwrap())
        });
        let open = |item: AreaItem, vcx: &mut gpui_kit::VisualTestContext| {
            stores.navigation.update(vcx, |n, cx| n.open_item(item, cx));
            vcx.run_until_parked();
        };
        let pane = bench::pane(&area, vcx);
        let _asked = daemon.hold::<methods::DictationStatus>();
        pane.update_in(vcx, |p, window, cx| p.toggle_dictation(window, cx));
        let dictation = pane.read_with(vcx, |p, _| p.dictation.clone());
        dictation.update(vcx, |d, _| d.phase = Phase::Transcribing);
        if goes != ToAnotherNote {
            pane.update_in(vcx, |p, window, cx| p.show_page("p2".into(), window, cx));
            vcx.run_until_parked();
        }
        match goes {
            ToAnotherPage => {}
            PageThenWindow => pane.update(vcx, |p, cx| p.window_gone(cx)),
            _ => open(AreaItem::AllNotes, vcx),
        }
        drop(pane);
        if goes == AndBack {
            open(AreaItem::Note("n1".into()), vcx);
        }
        if goes != ToAnotherPage {
            vcx.executor().advance_clock(RUN_END_WAIT);
        }
        vcx.run_until_parked();
        let goes_on = dictation.read_with(vcx, |d, _| d.is_active());
        assert!(goes_on, "{goes:?}: dropped");
        dictation.update(vcx, |d, cx| {
            d.phase = Phase::Idle;
            cx.emit(DictationEvent::Text {
                text: "Cairn on the left".into(),
                done: true,
            });
            cx.emit(DictationEvent::Ended { restore: false });
        });
        vcx.run_until_parked();
        if goes == AndBack {
            // The note that is open has them, on the page it showed, and saves them as
            // what is typed there.
            let open = bench::pane(&area, vcx);
            let heard = open.read_with(vcx, |p, _| p.dictation.entity_id());
            assert_eq!(heard, dictation.entity_id(), "another pane");
            assert_eq!(open.read_with(vcx, |p, _| p.page_id.clone()), "main");
            let text = bench::text(&open, vcx);
            assert!(text.contains("Cairn on the left"), "{text}");
            vcx.executor().advance_clock(SAVE_DELAY);
            vcx.run_until_parked();
        }
        let saves = daemon.calls::<methods::NotesSave>();
        let its = saves
            .iter()
            .find(|s| s["ops"].to_string().contains("Cairn on the left"));
        let its = its.unwrap_or_else(|| panic!("{goes:?}: not saved"));
        assert_eq!(its["pageId"], "main", "{goes:?}");
    }
}
