//! A chat that is shown again while its answer is still being written. The answer's words
//! can be there before the chat is read.

use conduit_protocol::{Event, TurnBlocks, TurnStarted};

use super::*;

/// The answer to the third question, `a2`, is written: Open WebUI stores an empty one at
/// once, Hermes none before it has ended.
const CHATS: [(&str, bool); 2] = [("chat-a", true), ("local:hermes_s1", false)];

fn stored(has_answer: bool) -> Vec<serde_json::Value> {
    let mut turns = [turn(0, &lines(0, 30)), turn(1, &lines(40, 90)), turn(2, "")].concat();
    if !has_answer {
        turns.pop();
    }
    turns
}

impl Page<'_> {
    /// Chat `id`, whose third question is being answered, at its end.
    fn answers(&mut self, (id, has_answer): (&str, bool)) {
        let stored = serde_json::Value::Array(stored(has_answer));
        self.chats.lock().unwrap().insert(id.into(), stored);
        self.shows("chat-b");
        self.frames(5);
        self.shows(id);
        self.frames(10);
        self.begins(id);
        // From here on the page goes along with it.
        let transcript = self.transcript();
        transcript.update(self.vcx, |t, cx| t.scroll_to_end(cx));
        self.writes(id, 4);
        self.frames(60);
    }

    fn tells(&mut self, event: Event) {
        let store = (self.pane).read_with(self.vcx, |p, _| p.chat.as_ref().unwrap().store.clone());
        store.update(self.vcx, |s, cx| s.on_event(&event, cx));
    }

    fn begins(&mut self, id: &str) {
        self.tells(Event::TurnStarted(TurnStarted {
            display_names: Default::default(),
            queued_here: false,
            over: vec![],
            companion_ids: vec![],
            chat_id: id.into(),
            message_id: "a2".into(),
            model: "k".into(),
        }));
    }

    fn writes(&mut self, id: &str, rows: usize) {
        let block = serde_json::json!({"kind": "text", "markdown": lines(200, 200 + rows)});
        self.tells(Event::TurnBlocks(TurnBlocks {
            chat_id: id.into(),
            message_id: "a2".into(),
            blocks: vec![serde_json::from_value(block).unwrap()],
            artifacts: vec![],
            tasks: None,
            open_web_ui_links: None,
            change: None,
        }));
    }

    /// Another chat, and back: each frame with something of the chat on it, while more is
    /// written. The answer is told before the chat is read.
    fn leaves_and_comes_back(&mut self, id: &str) -> Vec<Vec<(String, f32)>> {
        self.shows("chat-b");
        self.frames(10);
        let read = self.daemon.hold::<methods::ChatsGet>();
        self.shows(id);
        self.vcx.run_until_parked();
        self.begins(id);
        self.writes(id, 6);
        let mut frames: Vec<_> = (0..3).map(|_| self.texts()).collect();
        // The window draws by itself as the chat comes: what it says in all those frames.
        let (_, first) = gpui_kit::watch_text(|| {
            read.release();
            self.vcx.run_until_parked();
        });
        let first = first.into_iter();
        frames.push(
            first
                .map(|text| (text.text.to_string(), f32::from(text.bounds.top())))
                .collect(),
        );
        for n in 0..60 {
            if n % 15 == 9 {
                self.writes(id, 7 + n / 15);
            }
            frames.push(self.texts());
        }
        let of_chat =
            |(text, _): &(String, f32)| text.starts_with("Row ") || text.starts_with("Question ");
        for frame in &mut frames {
            frame.retain(|text| of_chat(text) && (0. ..600.).contains(&text.1));
        }
        frames.retain(|frame| !frame.is_empty());
        assert!(!frames.is_empty(), "{id}: the chat is shown");
        frames
    }
}

/// Where `line` isn't at `top` in one of `frames`.
fn moved(frames: &[Vec<(String, f32)>], (line, top): &(String, f32)) -> Option<String> {
    frames.iter().enumerate().find_map(|(n, frame)| {
        let mut is = frame.iter().filter(|(text, _)| text == line).map(|is| is.1);
        let away = is.clone().find(|is| (is - top).abs() > 1.);
        let is = away.or_else(|| is.next());
        let there = is.is_some_and(|is| (is - top).abs() <= 1.);
        (!there).then(|| format!("frame {n}: {line:.20} from {top} to {is:?}"))
    })
}

/// Scrolled up, in the answer before and at the question.
#[gpui_kit::test]
fn it_is_shown_where_it_was_left(cx: &mut TestAppContext) {
    let mut faults = vec![];
    for chat in CHATS {
        for up in [500., 1500.] {
            let page = &mut Page::open(cx);
            page.answers(chat);
            page.scrolls(-up);
            assert!(!page.follows(), "the premise");
            let line = page.first();
            let frames = page.leaves_and_comes_back(chat.0);
            faults.extend(moved(&frames, &line).map(|by| format!("{} {up}: {by}", chat.0)));
        }
    }
    assert!(faults.is_empty(), "{}", faults.join("\n"));
}

#[gpui_kit::test]
fn its_question_is_on_top_again(cx: &mut TestAppContext) {
    let mut faults = vec![];
    for chat in CHATS {
        let page = &mut Page::open(cx);
        page.answers(chat);
        let transcript = page.transcript();
        transcript.update(page.vcx, |t, cx| t.pin_question("u2", cx));
        page.frames(30);
        let texts = page.texts();
        let question = texts.into_iter().find(|(text, _)| text == "Question 2?");
        let question = question.expect("the question");
        assert!(
            (0. ..120.).contains(&question.1),
            "the premise: {question:?}"
        );
        let frames = page.leaves_and_comes_back(chat.0);
        faults.extend(moved(&frames, &question).map(|by| format!("{}: {by}", chat.0)));
    }
    assert!(faults.is_empty(), "{}", faults.join("\n"));
}

/// The first copy read is an older one, without the question: it is waited for.
#[gpui_kit::test]
fn an_older_copy_beside_the_answer_doesnt_lose_the_question(cx: &mut TestAppContext) {
    for chat in CHATS {
        let page = &mut Page::open(cx);
        page.answers(chat);
        let transcript = page.transcript();
        transcript.update(page.vcx, |t, cx| t.pin_question("u2", cx));
        page.frames(30);
        let messages = page.chats.lock().unwrap().get(chat.0).cloned().unwrap();
        page.stores_chat(chat.0, &[turn(0, &lines(0, 30)), turn(1, &lines(40, 90))]);
        page.leaves_and_comes_back(chat.0);
        page.chats.lock().unwrap().insert(chat.0.into(), messages);
        page.reads_again();
        page.frames(20);
        let texts = page.texts();
        let question = texts.iter().find(|(text, _)| text == "Question 2?");
        let question = question.expect("the question");
        assert!(
            (0. ..120.).contains(&question.1),
            "{}: {question:?}",
            chat.0
        );
    }
}

/// Left before the stored copy has the question that was just asked.
#[gpui_kit::test]
fn a_question_on_its_way_is_on_top_again(cx: &mut TestAppContext) {
    let page = &mut Page::open(cx);
    page.daemon
        .returns::<methods::TurnsSend>(conduit_protocol::SendTurnAccepted {
            chat_id: "chat-a".into(),
            user_message_id: "u2".into(),
            assistant_message_id: "a2".into(),
        });
    let store = (page.pane).read_with(page.vcx, |p, _| p.chat.as_ref().unwrap().store.clone());
    store.update(page.vcx, |s, cx| {
        let turn = crate::stores::chat::TurnOptions::default();
        let turn = turn.into_turn("Question 2?".into(), None, false);
        let asked = crate::stores::chat::PendingMessage::new("Question 2?");
        s.send(turn, asked, cx).detach();
    });
    let transcript = page.transcript();
    transcript.update(page.vcx, |t, cx| t.pin_sent(false, cx));
    page.frames(5);
    page.begins("chat-a");
    page.writes("chat-a", 4);
    page.frames(90);
    let texts = page.texts();
    let question = texts.into_iter().find(|(text, _)| text == "Question 2?");
    let question = question.expect("the question");
    assert!(
        (0. ..120.).contains(&question.1),
        "the premise: {question:?}"
    );
    let messages = serde_json::Value::Array(stored(true));
    page.chats.lock().unwrap().insert("chat-a".into(), messages);
    let frames = page.leaves_and_comes_back("chat-a");
    // The time over it comes with the stored copy.
    let last = frames.last().unwrap();
    let is = last.iter().find(|(text, _)| *text == question.0);
    let top = is.expect("the question").1;
    assert!((0. ..120.).contains(&top), "at {top}");
    assert_eq!(moved(&frames, &(question.0, top)), None);
}

/// Who went along with the answer does so again, from the first frame: with the chat above
/// the answer, never the answer alone.
#[gpui_kit::test]
fn at_its_end_it_goes_along_again(cx: &mut TestAppContext) {
    for chat in CHATS {
        let page = &mut Page::open(cx);
        page.answers(chat);
        assert!(page.follows(), "the premise");
        let frames = page.leaves_and_comes_back(chat.0);
        for (n, frame) in frames.iter().enumerate() {
            let above = frame.iter().any(|(text, _)| text.starts_with("Row 89 "));
            assert!(above, "{}, frame {n}: {frame:?}", chat.0);
        }
        assert!(page.follows(), "{}", chat.0);
    }
}

/// Nothing is stored of a chat yet, or it can't be read: its answer shows.
#[gpui_kit::test]
fn an_answer_shows_where_nothing_else_is_there(cx: &mut TestAppContext) {
    for fails in [false, true] {
        let page = &mut Page::open(cx);
        page.shows("chat-b");
        page.frames(5);
        page.daemon.on::<methods::ChatsGet>(move |_| match fails {
            true => Err(conduit_daemon::RpcError::new(
                conduit_protocol::ErrorCode::ServerError,
            )),
            false => Ok(serde_json::json!({"chat": null})),
        });
        let read = page.daemon.hold::<methods::ChatsGet>();
        page.shows("chat-c");
        page.vcx.run_until_parked();
        page.begins("chat-c");
        page.writes("chat-c", 2);
        read.release();
        page.frames(3);
        let shown = page.frame();
        assert!(
            shown.iter().any(|(text, _)| text.starts_with("Row 201 ")),
            "{fails}: {shown:?}"
        );
    }
}
