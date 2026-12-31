//! A chat that was left stands where it was when it is shown again.

use super::*;
use std::sync::{Arc, Mutex};

use crate::views::chat::transcript::Transcript;

mod while_written;

const HEADER: f32 = 48.;

type Chats = Arc<Mutex<std::collections::HashMap<String, serde_json::Value>>>;

struct Page<'a> {
    daemon: FakeDaemon,
    chats: Chats,
    stores: Stores,
    pane: Entity<ChatPane>,
    vcx: &'a mut VisualTestContext,
}

fn lines(from: usize, to: usize) -> String {
    (from..to)
        .map(|n| format!("Row {n} says a good deal about beans, and about row {n} itself.\n\n"))
        .collect()
}

/// A question and its answer.
fn turn(n: usize, answer: &str) -> [serde_json::Value; 2] {
    [
        serde_json::json!({"id": format!("u{n}"), "role": "user",
            "content": format!("Question {n}?"), "timestampMs": n * 2 + 1}),
        serde_json::json!({"id": format!("a{n}"), "role": "assistant", "content": answer,
            "timestampMs": n * 2 + 2, "model": "k",
            "blocks": [{"kind": "text", "markdown": answer}]}),
    ]
}

impl<'a> Page<'a> {
    /// Chat `a` is long, and `b` is another one.
    fn open(cx: &'a mut TestAppContext) -> Self {
        let (daemon, stores, pane, vcx) = bench(cx);
        vcx.update(|_, cx| cx.set_reduce_motion(true));
        vcx.simulate_resize(gpui_kit::size(gpui_kit::px(800.), gpui_kit::px(600.)));
        let chats = Chats::default();
        let read = chats.clone();
        daemon.on::<methods::ChatsGet>(move |p| {
            let id = p["id"].as_str().unwrap_or_default().to_string();
            let messages = read.lock().unwrap().get(&id).cloned();
            let mut chat = serde_json::to_value(chat_a(messages.unwrap_or_default())).unwrap();
            chat["chat"]["summary"]["id"] = id.into();
            Ok(chat)
        });
        let mut page = Self {
            daemon,
            chats,
            stores,
            pane,
            vcx,
        };
        page.stores_chat("chat-a", &[turn(0, &lines(0, 30)), turn(1, &lines(40, 90))]);
        page.stores_chat("chat-b", &[turn(5, "A short one.")]);
        page.shows("chat-a");
        page.frames(30);
        page
    }

    fn stores_chat(&mut self, id: &str, turns: &[[serde_json::Value; 2]]) {
        let messages: Vec<_> = turns.iter().flatten().cloned().collect();
        let mut chats = self.chats.lock().unwrap();
        chats.insert(id.into(), serde_json::Value::Array(messages));
    }

    fn shows(&mut self, id: &str) {
        let navigation = self.stores.navigation.clone();
        navigation.update(self.vcx, |n, cx| n.open(id, cx));
    }

    /// One frame, and where each line begins in it.
    fn frame(&mut self) -> Vec<(String, f32)> {
        let mut rows = self.texts();
        rows.retain(|(text, _)| text.starts_with("Row "));
        rows
    }

    /// [`Self::frame`], with everything it says.
    fn texts(&mut self) -> Vec<(String, f32)> {
        self.vcx.run_until_parked();
        self.vcx
            .executor()
            .advance_clock(std::time::Duration::from_micros(16_667));
        let (_, texts) = gpui_kit::watch_text(|| {
            self.vcx.update(|window, cx| {
                window.simulate_next_frame(cx);
                window.refresh();
                window.draw(cx).clear(cx)
            });
        });
        let texts = texts.into_iter();
        texts
            .map(|text| (text.text.to_string(), f32::from(text.bounds.top())))
            .collect()
    }

    fn frames(&mut self, n: usize) {
        (0..n).for_each(|_| drop(self.frame()));
    }

    fn transcript(&mut self) -> Entity<Transcript> {
        let pane = self.pane.clone();
        pane.read_with(self.vcx, |p, _| p.chat.as_ref().unwrap().transcript.clone())
    }

    fn scrolls(&mut self, by: f32) {
        let transcript = self.transcript();
        transcript.update(self.vcx, |t, cx| t.scroll_by(gpui_kit::px(by), cx));
        self.frames(5);
    }

    fn reads_again(&mut self) {
        let store = (self.pane).read_with(self.vcx, |p, _| p.chat.as_ref().unwrap().store.clone());
        store.update(self.vcx, |s, cx| s.fetch(cx));
    }

    /// The first line that begins on the page.
    fn first(&mut self) -> (String, f32) {
        let on_page = self.frame().into_iter().filter(|(_, top)| *top >= HEADER);
        on_page
            .min_by(|a, b| a.1.total_cmp(&b.1))
            .expect("a line on the page")
    }

    /// In every one of the next frames with lines of the chat on it, `line` is where it was.
    fn stays(&mut self, (line, top): &(String, f32), what: &str, faults: &mut Vec<String>) {
        let mut seen = false;
        for frame in 0..60 {
            let texts = self.frame();
            let on_page = texts.iter().any(|(_, at)| (HEADER..600.).contains(at));
            if !on_page {
                continue;
            }
            seen = true;
            let is = texts.iter().find(|(text, _)| text == line);
            if is.is_none_or(|(_, at)| (at - top).abs() > 1.) {
                let is = is.map(|(_, at)| *at);
                faults.push(format!("{what}, frame {frame}: from {top} to {is:?}"));
                return;
            }
        }
        assert!(seen, "{what}: the chat is shown");
    }

    fn follows(&mut self) -> bool {
        let transcript = self.transcript();
        transcript.read_with(self.vcx, |t, _| t.follows_end())
    }
}

/// In the middle of the last answer, and of one before; also where the chat has changed.
#[gpui_kit::test]
fn a_chat_is_shown_again_where_it_was_left(cx: &mut TestAppContext) {
    let long = || turn(1, &lines(40, 90));
    let mut faults = vec![];
    for (what, up, now) in [
        ("as it was", 900., None),
        ("in the answer before", 2600., None),
        (
            "a turn more since",
            900.,
            Some(vec![
                turn(0, &lines(0, 30)),
                long(),
                turn(2, &lines(100, 130)),
            ]),
        ),
        (
            "more above in the same answer",
            900.,
            Some(vec![
                turn(0, &lines(0, 30)),
                turn(1, &(lines(200, 206) + &lines(40, 90))),
            ]),
        ),
    ] {
        let page = &mut Page::open(cx);
        page.scrolls(-up);
        let line = page.first();
        page.shows("chat-b");
        page.frames(10);
        if let Some(turns) = now {
            page.stores_chat("chat-a", &turns);
        }
        page.shows("chat-a");
        page.stays(&line, what, &mut faults);
    }
    assert!(faults.is_empty(), "{}", faults.join("\n"));
}

/// The first copy on the way back is an older one, without the turn that was read.
#[gpui_kit::test]
fn an_older_copy_first_doesnt_lose_the_place(cx: &mut TestAppContext) {
    let page = &mut Page::open(cx);
    page.scrolls(-900.);
    let line = page.first();
    page.shows("chat-b");
    page.frames(10);
    page.stores_chat("chat-a", &[turn(0, &lines(0, 30))]);
    page.shows("chat-a");
    page.frames(20);
    page.stores_chat("chat-a", &[turn(0, &lines(0, 30)), turn(1, &lines(40, 90))]);
    page.reads_again();
    page.frames(20);
    let mut faults = vec![];
    page.stays(&line, "once it is there", &mut faults);
    assert!(faults.is_empty(), "{}", faults.join("\n"));
}

/// Left at its end, a chat is at its end again, and goes on from there. Somebody who
/// scrolls on the way back isn't taken anywhere.
#[gpui_kit::test]
fn a_chat_left_at_its_end_is_there_again(cx: &mut TestAppContext) {
    let page = &mut Page::open(cx);
    assert!(page.follows(), "the premise");
    page.shows("chat-b");
    page.frames(10);
    page.shows("chat-a");
    page.frames(30);
    assert!(page.follows());

    page.scrolls(-900.);
    page.shows("chat-b");
    page.frames(10);
    page.shows("chat-a");
    page.frames(30);
    page.scrolls(-300.);
    let line = page.first();
    page.reads_again();
    let mut faults = vec![];
    page.stays(&line, "scrolled since", &mut faults);
    assert!(faults.is_empty(), "{}", faults.join("\n"));
}

/// A link and a notification are about what is new: they show the chat's end. So does a chat
/// of another account, whatever its id.
#[gpui_kit::test]
fn a_link_and_another_account_show_the_chats_end(cx: &mut TestAppContext) {
    let page = &mut Page::open(cx);
    page.scrolls(-900.);
    page.shows("chat-b");
    page.frames(10);
    let navigation = page.stores.navigation.clone();
    navigation.update(page.vcx, |n, cx| n.open_at_end("chat-a", cx));
    page.frames(30);
    assert!(page.follows(), "a link");

    page.scrolls(-900.);
    let line = page.first();
    page.shows("chat-b");
    page.frames(10);
    page.shows("chat-a");
    let mut faults = vec![];
    page.stays(&line, "opened from the list after it", &mut faults);
    assert!(faults.is_empty(), "{}", faults.join("\n"));
    assert!(!page.follows());

    let pane = page.pane.clone();
    pane.update(page.vcx, |p, cx| {
        p.start_over_for(Some("another".into()), cx)
    });
    page.shows("chat-b");
    page.frames(10);
    pane.update(page.vcx, |p, cx| {
        p.start_over_for(Some("a-third".into()), cx)
    });
    page.shows("chat-a");
    page.frames(30);
    assert!(page.follows(), "another account");
}

/// The chat gets its server's id while another one is shown.
#[gpui_kit::test]
fn the_place_goes_with_the_chat_to_its_new_id(cx: &mut TestAppContext) {
    let page = &mut Page::open(cx);
    page.scrolls(-900.);
    let line = page.first();
    page.shows("chat-b");
    page.frames(10);
    let turns = [turn(0, &lines(0, 30)), turn(1, &lines(40, 90))];
    page.stores_chat("chat-z", &turns);
    let router = page.stores.router.clone();
    router.update(page.vcx, |r, cx| {
        r.on_remap("chat-a".into(), "chat-z".into(), cx)
    });
    page.frames(3);
    page.shows("chat-z");
    let mut faults = vec![];
    page.stays(&line, "by its new id", &mut faults);
    assert!(faults.is_empty(), "{}", faults.join("\n"));
}

/// A question asked here stands on top while it is answered, and after it.
#[gpui_kit::test]
fn a_question_on_top_is_there_again(cx: &mut TestAppContext) {
    let page = &mut Page::open(cx);
    let answer = "Row 200 is the whole answer.";
    let mut turns = vec![
        turn(0, &lines(0, 30)),
        turn(1, &lines(40, 90)),
        turn(2, answer),
    ];
    page.stores_chat("chat-a", &turns);
    page.reads_again();
    page.frames(10);
    let top = |page: &mut Page| {
        let transcript = page.transcript();
        transcript.read_with(page.vcx, |t, _| {
            let ix = t.list_state().logical_scroll_top();
            (ix.item_ix, t.holds_turn())
        })
    };
    let transcript = page.transcript();
    transcript.update(page.vcx, |t, cx| t.pin_question("u2", cx));
    page.frames(10);
    assert_eq!(top(page), (4, true), "the premise");
    page.shows("chat-b");
    page.frames(10);
    // Asked elsewhere since: it comes below.
    turns.push(turn(3, &lines(300, 330)));
    page.stores_chat("chat-a", &turns);
    page.shows("chat-a");
    page.frames(20);
    assert_eq!(top(page), (4, true));
}

/// The find bar stays open over the next chat: that goes to what is found.
#[gpui_kit::test]
fn find_goes_to_what_it_finds(cx: &mut TestAppContext) {
    let page = &mut Page::open(cx);
    page.scrolls(-900.);
    page.shows("chat-b");
    page.frames(10);
    let pane = page.pane.clone();
    page.vcx.update(|window, cx| {
        pane.update(cx, |p, cx| {
            p.find_open = true;
            p.find_input
                .update(cx, |s, cx| s.set_value("about row 88 itself", window, cx));
        });
    });
    page.shows("chat-a");
    page.frames(40);
    let is = page
        .frame()
        .into_iter()
        .find(|(text, _)| text.starts_with("Row 88 "));
    let is = is.expect("the line found").1;
    assert!((HEADER..600.).contains(&is), "at {is}");
}

/// A link or a notification for the chat that is shown already, also from behind another
/// area, takes it to its end; a click on it in the list doesn't. An open Find goes first.
#[gpui_kit::test]
fn a_link_to_the_chat_that_is_shown_goes_to_its_end(cx: &mut TestAppContext) {
    let page = &mut Page::open(cx);
    let navigation = page.stores.navigation.clone();
    page.scrolls(-900.);
    navigation.update(page.vcx, |n, cx| n.open_at_end("chat-a", cx));
    page.frames(20);
    assert!(page.follows(), "a link");

    page.scrolls(-900.);
    page.shows("chat-a");
    page.frames(20);
    assert!(!page.follows(), "a click in the list");

    use crate::stores::navigation::AreaItem;
    navigation.update(page.vcx, |n, cx| n.open_item(AreaItem::AllNotes, cx));
    page.frames(5);
    navigation.update(page.vcx, |n, cx| n.open_at_end("chat-a", cx));
    page.frames(20);
    assert!(page.follows(), "a link, from the notes");
    // It counts once: what else changes there takes nobody to the end.
    page.scrolls(-900.);
    navigation.update(page.vcx, |n, cx| n.set_usual_folder(Some("f1".into()), cx));
    page.frames(20);
    assert!(!page.follows(), "another folder for new chats");

    let pane = page.pane.clone();
    page.vcx.update(|window, cx| {
        pane.update(cx, |p, cx| {
            p.find_open = true;
            p.find_input
                .update(cx, |s, cx| s.set_value("about row 60 itself", window, cx));
        });
    });
    navigation.update(page.vcx, |n, cx| n.open_at_end("chat-a", cx));
    page.frames(20);
    assert!(!page.follows(), "Find is open");
}

/// The chat's last turn is deleted elsewhere while another chat is shown. Once the lines are
/// found, the way back is over: a later copy takes nobody back there.
#[gpui_kit::test]
fn the_way_back_ends_without_the_last_message(cx: &mut TestAppContext) {
    let page = &mut Page::open(cx);
    let two = [turn(0, &lines(0, 30)), turn(1, &lines(40, 90))];
    let three = [two.as_slice(), &[turn(2, &lines(100, 130))]].concat();
    page.stores_chat("chat-a", &three);
    page.reads_again();
    page.frames(10);
    page.scrolls(-2500.);
    let line = page.first();
    page.shows("chat-b");
    page.frames(10);
    page.stores_chat("chat-a", &two);
    page.shows("chat-a");
    let mut faults = vec![];
    page.stays(&line, "back", &mut faults);
    assert!(faults.is_empty(), "{}", faults.join("\n"));
    let transcript = page.transcript();
    let is_over = transcript.read_with(page.vcx, |t, _| !t.is_coming_back());
    assert!(is_over);
}

/// The same for a Hermes session's chat, which is shown as another area's item.
#[gpui_kit::test]
fn a_link_to_the_hermes_chat_that_is_shown_goes_to_its_end(cx: &mut TestAppContext) {
    let page = &mut Page::open(cx);
    let id = "local:hermes_s1";
    page.stores_chat(id, &[turn(0, &lines(0, 30)), turn(1, &lines(40, 90))]);
    page.shows(id);
    page.frames(30);
    page.scrolls(-900.);
    assert!(!page.follows(), "the premise");
    let navigation = page.stores.navigation.clone();
    navigation.update(page.vcx, |n, cx| n.open_at_end(id, cx));
    page.frames(20);
    assert!(page.follows());
}

/// Two links at once, the first for the chat that is shown: the second one's chat, which was
/// left further up, is shown at its end.
#[gpui_kit::test]
fn of_two_links_the_last_one_is_shown_at_its_end(cx: &mut TestAppContext) {
    let page = &mut Page::open(cx);
    page.stores_chat("chat-b", &[turn(5, &lines(300, 360))]);
    page.shows("chat-b");
    page.frames(30);
    page.scrolls(-900.);
    page.shows("chat-a");
    page.frames(30);
    let navigation = page.stores.navigation.clone();
    navigation.update(page.vcx, |n, cx| {
        n.open_at_end("chat-a", cx);
        n.open_at_end("chat-b", cx);
    });
    page.frames(30);
    let shown = page.first().0;
    assert!(shown.starts_with("Row 3"), "the premise: {shown}");
    assert!(page.follows());
}

/// Neither what was read nor the chat's last message is there any more: the way back ends by
/// itself, and the chat is left where it is then.
#[gpui_kit::test]
fn a_place_that_is_gone_is_forgotten(cx: &mut TestAppContext) {
    let page = &mut Page::open(cx);
    page.scrolls(-900.);
    page.shows("chat-b");
    page.frames(10);
    let there = [turn(0, &lines(0, 30)), turn(1, &lines(40, 90))];
    page.stores_chat("chat-a", &[turn(3, &lines(100, 150))]);
    page.shows("chat-a");
    page.frames(10);
    page.vcx
        .executor()
        .advance_clock(std::time::Duration::from_secs(11));
    page.frames(3);
    assert!(page.follows(), "the premise");
    page.shows("chat-b");
    page.frames(10);
    page.stores_chat("chat-a", &there);
    page.shows("chat-a");
    page.frames(30);
    assert!(page.follows());
}
