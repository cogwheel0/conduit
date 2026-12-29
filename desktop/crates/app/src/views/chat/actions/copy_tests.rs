//! Copy, through its button's own command, on answers whose content holds
//! thinking and tool work as markup.

use std::rc::Rc;

use conduit_protocol::{Event, methods};
use gpui_kit::{AppContext as _, ClipboardItem, Entity, TestAppContext, VisualTestContext};
use serde_json::{Value, json};

use super::*;
use crate::stores::chat::{Row, RowItem, Subscribe};
use crate::stores::rpc::fake::FakeDaemon;
use crate::views::chat::rows::{RowHost, RowSink, action_command};

const THOUGHT: &str =
    "<details type=\"reasoning\" done=\"true\">\n&gt; Which bed &quot;first&quot;?\n</details>\n";
const TOOL: &str =
    "<details type=\"tool_calls\" done=\"true\" arguments=\"&quot;{}&quot;\">\n</details>";

const NOTE: &str = "> [!NOTE]\n> Water early.\n>\n> Never at noon.";
const SECTION: &str = "<details>\n<summary>Tools</summary>\n\nA rake.\n</details>";

/// An answer that thought, then said `drawn`.
fn thought(drawn: &str) -> Value {
    json!([{"kind": "reasoning", "body": "Which bed?"}, {"kind": "text", "markdown": drawn}])
}

/// `c1`: an answer with an older version, one of two parts (its last only
/// tool work), one compared with another model's, one that is a note after
/// thinking, one that is a section to open, and one with only tool work.
fn garden() -> conduit_protocol::ChatResult {
    let answer = |id: &str, content: String, blocks: Value, more: Value| {
        let mut m = json!({"id": id, "role": "assistant", "content": content,
            "timestampMs": 1, "model": "k", "blocks": blocks});
        m.as_object_mut()
            .unwrap()
            .extend(more.as_object().unwrap().clone());
        m
    };
    serde_json::from_value(json!({"chat": {
        "summary": {"id": "c1", "title": "Beds", "updatedAtMs": 1, "pinned": false,
            "archived": false, "tags": [], "shared": false, "readOnly": false},
        "readOnly": false,
        "messages": [
            answer("a1", format!("{THOUGHT}Beans for $5."), thought("Beans for \\$5."), json!({
                "versions": [{"id": "a0", "content": format!("{THOUGHT}Peas."), "timestampMs": 1,
                    "blocks": thought("Peas, drawn.")}]})),
            answer("b1", format!("{THOUGHT}Then leeks."), thought("Then leeks."), json!({})),
            answer("b2", TOOL.into(), json!([{"kind": "toolCalls"}]),
                json!({"answerParts": ["b1", "b2"]})),
            answer("d1", format!("{THOUGHT}Rake it."), thought("Rake it."), json!({
                "siblingIds": ["d1", "d2"],
                "comparison": [{"index": 0, "answerIds": ["d1"]}, {"index": 1, "answerIds": ["d2"]}],
                "versions": [{"id": "d2", "content": format!("{THOUGHT}Hoe it."), "timestampMs": 1,
                    "blocks": thought("Hoe it, drawn.")}]})),
            answer("e1", format!("{THOUGHT}{NOTE}"), json!([
                {"kind": "reasoning", "body": "Which bed?"},
                {"kind": "alert", "type": "note", "markdown": "Water early.\n\nNever at noon."}]),
                json!({})),
            answer("f1", SECTION.into(), json!([{"kind": "details", "type": "",
                "summary": "Tools", "body": "A rake."}]), json!({})),
            answer("g1", TOOL.into(), json!([{"kind": "toolCalls"}]), json!({})),
        ],
    }}))
    .unwrap()
}

fn open<'a>(
    daemon: &FakeDaemon,
    cx: &'a mut TestAppContext,
) -> (Entity<ChatStore>, &'a mut VisualTestContext) {
    daemon.returns::<methods::ChatsGet>(garden());
    let subscribe: Subscribe = Rc::new(|_, _| {});
    let rpc = daemon.rpc();
    let store = cx.new(|cx| ChatStore::new(rpc, subscribe, "c1".into(), cx));
    (store, cx.add_empty_window())
}

/// Copy on `item`, as its button runs it: what is on the clipboard after.
fn copied(store: &Entity<ChatStore>, item: &RowItem, vcx: &mut VisualTestContext) -> String {
    begin(store, item, vcx);
    vcx.run_until_parked();
    clipboard(vcx)
}

fn begin(store: &Entity<ChatStore>, item: &RowItem, vcx: &mut VisualTestContext) {
    let host = RowHost {
        store: store.downgrade(),
        pane: RowSink::None,
        server_id: None,
        composer: None,
    };
    let ctx = host.context(item, Point::default());
    let command = action_command(MessageAction::Copy, item);
    vcx.update(|window, cx| run(ctx, command, window, cx));
}

fn clipboard(vcx: &mut VisualTestContext) -> String {
    vcx.read_from_clipboard()
        .and_then(|c| c.text())
        .unwrap_or_default()
}

fn stored(store: &Entity<ChatStore>, row: usize, vcx: &mut VisualTestContext) -> RowItem {
    store.read_with(vcx, |s, _| s.item(Row::Stored(row)).unwrap())
}

/// Column `at` of the comparison, as its row draws it.
fn column(store: &Entity<ChatStore>, at: usize, vcx: &mut VisualTestContext) -> RowItem {
    let c = stored(store, 3, vcx).columns[at].clone();
    RowItem {
        key: c.answer_id,
        text: c.text,
        blocks: c.blocks,
        ..Default::default()
    }
}

/// Every answer is copied as the core gives it: the version shown, the whole
/// of an answer of several messages, a comparison's column.
#[gpui_kit::test]
fn copy_takes_the_cores_words(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    daemon.on::<methods::MessagesCopyText>(|p| {
        Ok(json!({"text": format!("{} {}", p["messageIds"], p["version"])}))
    });
    let (store, vcx) = open(&daemon, cx);
    vcx.run_until_parked();
    let item = stored(&store, 0, vcx);
    assert_eq!(copied(&store, &item, vcx), r#"["a1"] null"#);
    store.update(vcx, |s, cx| s.show_version("a1", 0, cx));
    let item = stored(&store, 0, vcx);
    assert_eq!(copied(&store, &item, vcx), r#"["a1"] 0"#);
    let item = stored(&store, 2, vcx);
    assert_eq!(copied(&store, &item, vcx), r#"["b1","b2"] null"#);
    let item = column(&store, 1, vcx);
    assert_eq!(copied(&store, &item, vcx), r#"["d1"] 0"#);
}

/// Where the core has no words to give, what is drawn is copied, never the
/// content with its markup.
#[gpui_kit::test]
fn copy_takes_the_drawn_words_where_the_core_has_none(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    let (store, vcx) = open(&daemon, cx);
    vcx.run_until_parked();
    let item = stored(&store, 0, vcx);
    assert_eq!(copied(&store, &item, vcx), "Beans for \\$5.");
    let item = stored(&store, 2, vcx);
    assert_eq!(copied(&store, &item, vcx), "Then leeks.");
    let item = column(&store, 1, vcx);
    assert_eq!(copied(&store, &item, vcx), "Hoe it, drawn.");
}

/// An answer that just ended: the core's copy may still be the one before,
/// so what is drawn is copied. One that said nothing leaves the clipboard.
#[gpui_kit::test]
fn an_answer_that_just_ended_is_copied_as_drawn(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::MessagesCopyText>(conduit_protocol::MessageCopyText {
        text: "The words before.".into(),
    });
    let (store, vcx) = open(&daemon, cx);
    vcx.run_until_parked();
    let ends = |text: &str, blocks: Value, vcx: &mut VisualTestContext| {
        store.update(vcx, |s, cx| {
            for (kind, more) in [
                ("turn.started", json!({"model": "k"})),
                ("turn.blocks", json!({"blocks": blocks})),
                ("turn.completed", json!({"text": text})),
            ] {
                let mut data = json!({"chatId": "c1", "messageId": "n1"});
                data.as_object_mut()
                    .unwrap()
                    .extend(more.as_object().unwrap().clone());
                let event = Event::decode(kind, data).unwrap();
                s.on_event(&event, cx);
            }
        });
        store.read_with(vcx, |s, _| s.item(Row::Live).unwrap())
    };
    let item = ends(&format!("{THOUGHT}Mulch."), thought("Mulch."), vcx);
    assert_eq!(copied(&store, &item, vcx), "Mulch.");
    let item = ends(TOOL, json!([{"kind": "toolCalls"}]), vcx);
    assert_eq!(copied(&store, &item, vcx), "Mulch.");
}

/// A copy still waiting for the core's words never takes the place of a
/// later one.
#[gpui_kit::test]
fn a_waiting_copy_leaves_a_later_one(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    daemon.on::<methods::MessagesCopyText>(|p| Ok(json!({"text": p["messageIds"][0]})));
    let (store, vcx) = open(&daemon, cx);
    vcx.run_until_parked();
    let (older, newer) = (stored(&store, 0, vcx), stored(&store, 3, vcx));
    let held = daemon.hold_one::<methods::MessagesCopyText>(0);
    begin(&store, &older, vcx);
    vcx.run_until_parked();
    assert_eq!(copied(&store, &newer, vcx), "d1");
    drop(held);
    vcx.run_until_parked();
    assert_eq!(clipboard(vcx), "d1");
}

/// Share, Save as Note and Copy as Markdown read an answer without a text of
/// its own to edit the same way: the version shown, and nothing for a part
/// that is only tool work.
#[gpui_kit::test]
fn stored_words_are_the_shown_versions_without_tool_work(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::MessagesAnswerText>(conduit_protocol::AnswerText { text: None });
    daemon.on::<methods::MessagesCopyText>(|p| {
        let text = match p["messageIds"][0].as_str() {
            Some("b2") => String::new(),
            id => format!("{} {}", id.unwrap(), p["version"]),
        };
        Ok(json!({"text": text}))
    });
    let (store, vcx) = open(&daemon, cx);
    vcx.run_until_parked();
    store.update(vcx, |s, cx| s.show_version("a1", 0, cx));
    for (row, words) in [(0, "a1 0"), (2, "b1 null")] {
        let item = stored(&store, row, vcx);
        let parts = item.group.parts().to_vec();
        let read = Rc::new(std::cell::RefCell::new(String::new()));
        let (weak, out) = (store.downgrade(), read.clone());
        let target = crate::views::chat::rows::shown_answer_id(&item);
        let shown = crate::views::chat::rows::whole_markdown(&item);
        vcx.update(|_, cx| {
            with_stored_text(&weak, &target, &parts, shown, cx, move |text, _| {
                *out.borrow_mut() = text;
            })
        });
        vcx.run_until_parked();
        assert_eq!(*read.borrow(), words);
    }
}

/// A note and a section to open are an answer's own words: they are copied
/// where the core has none to give, and such an answer can be shared. One with
/// only tool work can't.
#[gpui_kit::test]
fn a_note_and_a_section_to_open_are_words(cx: &mut TestAppContext) {
    use crate::views::chat::rows::{AnswerActions, RowFlags};
    let daemon = FakeDaemon::new();
    let (store, vcx) = open(&daemon, cx);
    vcx.run_until_parked();
    let l10n = crate::l10n::L10n::new("en");
    for (row, words) in [(4, NOTE), (5, SECTION), (6, "")] {
        let item = stored(&store, row, vcx);
        assert_eq!(crate::views::chat::rows::whole_markdown(&item), words);
        let offer = AnswerActions::of(&item, &RowFlags::default(), true, &l10n);
        let shares = !words.is_empty() && crate::shell::share::OFFERED;
        assert_eq!(offer.available.contains(&MessageAction::Share), shares);
        if !words.is_empty() {
            assert_eq!(copied(&store, &item, vcx), words);
        }
    }
}

/// Copy as Markdown, as Copy, leaves the clipboard as it was for an answer
/// without words.
#[gpui_kit::test]
fn copy_as_markdown_of_no_words_leaves_the_clipboard(cx: &mut TestAppContext) {
    use crate::views::chat::rows::{CopyAnswerMarkdown, register_actions, whole_markdown};
    cx.update(register_actions);
    let daemon = FakeDaemon::new();
    let (store, vcx) = open(&daemon, cx);
    vcx.run_until_parked();
    let rake = stored(&store, 3, vcx);
    assert_eq!(copied(&store, &rake, vcx), "Rake it.");
    let item = stored(&store, 6, vcx);
    vcx.update(|window, cx| {
        window.dispatch_action(
            Box::new(CopyAnswerMarkdown {
                markdown: whole_markdown(&item),
                stored: Some((store.downgrade(), item.key.clone())),
                parts: vec![],
                with_thinking: false,
                pane: None,
                quick_ask: None,
            }),
            cx,
        )
    });
    vcx.run_until_parked();
    assert_eq!(clipboard(vcx), "Rake it.");
}

/// An answer run again under its own id while its Copy waits: the one that
/// was on screen is copied, not the core's newer one.
#[gpui_kit::test]
fn copy_takes_the_answer_it_was_pressed_on(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    daemon.on::<methods::MessagesCopyText>(|_| Ok(json!({"text": "Carrots."})));
    let (store, vcx) = open(&daemon, cx);
    vcx.run_until_parked();
    let item = stored(&store, 0, vcx);
    // Stored in its place already, or only heard to begin.
    for stored_too in [true, false] {
        vcx.update(|_, cx| cx.write_to_clipboard(ClipboardItem::new_string("before".into())));
        let held = daemon.hold_one::<methods::MessagesCopyText>(0);
        begin(&store, &item, vcx);
        vcx.run_until_parked();
        store.update(vcx, |s, cx| {
            if stored_too {
                s.detail.get_mut().unwrap().messages[0].content = "Carrots.".into();
            } else {
                let data = json!({"chatId": "c1", "messageId": "a1", "model": "k"});
                s.on_event(&Event::decode("turn.started", data).unwrap(), cx);
            }
        });
        drop(held);
        vcx.run_until_parked();
        assert_eq!(clipboard(vcx), "Beans for \\$5.");
    }
}

/// An earlier version is copied as the core gives it, also when the answer in
/// front of it was run again while the copy waited: it is still the same.
#[gpui_kit::test]
fn an_earlier_version_is_copied_while_the_answer_changes(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    daemon.on::<methods::MessagesCopyText>(|p| Ok(json!({"text": format!("{p:#}")})));
    let (store, vcx) = open(&daemon, cx);
    vcx.run_until_parked();
    store.update(vcx, |s, cx| s.show_version("a1", 0, cx));
    let item = stored(&store, 0, vcx);
    for with_thinking in [false, true] {
        let held = daemon.hold_one::<methods::MessagesCopyText>(0);
        let copy = store.update(vcx, |s, cx| {
            s.answer_copy(&item.key, &[], with_thinking, cx)
        });
        let copy = vcx.update(|_, cx| cx.spawn(async move |_| copy.await));
        vcx.run_until_parked();
        store.update(vcx, |s, _| {
            let changed = format!("Carrots, {with_thinking}.");
            s.detail.get_mut().unwrap().messages[0].content = changed;
        });
        drop(held);
        vcx.run_until_parked();
        let copied = futures::FutureExt::now_or_never(copy).unwrap();
        assert!(copied.is_ok(), "{copied:?}");
    }
}
