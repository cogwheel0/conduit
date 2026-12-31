//! A page that follows an answer, as the pane draws it: what docks over it by itself
//! moves nothing.

use super::*;
use conduit_protocol::{Event, NoticeLevel};

struct Page<'a> {
    daemon: FakeDaemon,
    stores: Stores,
    pane: Entity<ChatPane>,
    vcx: &'a mut VisualTestContext,
    /// What was written so far.
    text: String,
}

impl<'a> Page<'a> {
    /// A long chat whose last answer is being written, followed.
    fn open(reduce: bool, cx: &'a mut TestAppContext) -> Self {
        Self::open_with(reduce, |_| {}, cx)
    }

    fn open_with(
        reduce: bool,
        before: impl FnOnce(&FakeDaemon),
        cx: &'a mut TestAppContext,
    ) -> Self {
        let (daemon, stores, pane, vcx) = bench(cx);
        before(&daemon);
        vcx.update(|_, cx| cx.set_reduce_motion(reduce));
        vcx.simulate_resize(gpui_kit::size(gpui_kit::px(800.), gpui_kit::px(600.)));
        daemon.returns::<methods::ChatsGet>(Self::chat("", true));
        stores.navigation.update(vcx, |n, cx| n.open("chat-a", cx));
        let mut page = Self {
            daemon,
            stores,
            pane,
            vcx,
            text: String::new(),
        };
        page.frames(30);
        page.hears(turn_started("chat-a", "a1", &[]));
        page.frames(10);
        page
    }

    fn chat(answer: &str, streaming: bool) -> conduit_protocol::ChatResult {
        let long: String = (0..30).map(|n| format!("Row {n} of beans.\n\n")).collect();
        chat_a(serde_json::json!([
            {"id": "u0", "role": "user", "content": "Which beans?", "timestampMs": 1},
            {"id": "a0", "role": "assistant", "content": long, "timestampMs": 2, "model": "k",
                "blocks": [{"kind": "text", "markdown": long}]},
            {"id": "u1", "role": "user", "content": "And then?", "timestampMs": 3},
            {"id": "a1", "role": "assistant", "content": answer, "timestampMs": 4,
                "blocks": [{"kind": "text", "markdown": answer}],
                "model": "k", "streaming": streaming}
        ]))
    }

    fn frames(&mut self, n: usize) {
        for _ in 0..n {
            self.vcx.run_until_parked();
            self.vcx
                .executor()
                .advance_clock(std::time::Duration::from_micros(16_667));
            self.vcx.update(|window, cx| {
                window.simulate_next_frame(cx);
                window.refresh();
                window.draw(cx).clear(cx)
            });
        }
        self.vcx.run_until_parked();
    }

    fn at(&mut self) -> f32 {
        self.pane.read_with(self.vcx, |p, cx| {
            let transcript = p.chat.as_ref().unwrap().transcript.read(cx);
            -f32::from(transcript.list_state().scroll_px_offset_for_scrollbar().y)
        })
    }

    fn hears(&mut self, event: Event) {
        let store = (self.pane).read_with(self.vcx, |p, _| p.chat.as_ref().unwrap().store.clone());
        store.update(self.vcx, |s, cx| s.on_event(&event, cx));
    }

    /// The answer so far: whole lines, and so many short words of the next one.
    fn writes(&mut self, lines: usize, words: usize) {
        let mut text: String = (0..lines).map(|n| format!("Line {n}.\n\n")).collect();
        text.push_str(&"so ".repeat(words));
        let blocks = serde_json::json!({
            "chatId": "chat-a", "messageId": "a1",
            "blocks": [{"kind": "text", "markdown": text}]
        });
        self.text = text;
        self.hears(Event::TurnBlocks(serde_json::from_value(blocks).unwrap()));
    }

    fn ends(&mut self) {
        let chat = Self::chat(&self.text, false);
        self.daemon.returns::<methods::ChatsGet>(chat);
        let ended = serde_json::json!({"chatId": "chat-a", "messageId": "a1", "text": self.text});
        self.hears(Event::TurnCompleted(serde_json::from_value(ended).unwrap()));
    }

    fn queues(&mut self, drafts: usize) {
        let drafts: Vec<_> = (0..drafts)
            .map(|n| serde_json::json!({"id": format!("d{n}"), "text": "And the leeks?"}))
            .collect();
        let queue = serde_json::json!({"chatId": "chat-a", "drafts": drafts});
        self.hears(Event::QueueChanged(serde_json::from_value(queue).unwrap()));
    }

    fn docked(&mut self) -> f32 {
        self.pane.read_with(self.vcx, |p, cx| {
            let transcript = p.chat.as_ref().unwrap().transcript.read(cx);
            transcript.composer_room().get()
        })
    }
}

/// With words that begin no line, while it comes, stands and goes, and as the answer
/// ends under it; and with a new line the page goes on, by no more than two.
#[gpui_kit::test]
fn a_page_that_follows_an_answer_stays(cx: &mut TestAppContext) {
    let mut faults = vec![];
    for reduce in [true, false] {
        for card in [false, true] {
            for goes in [false, true] {
                let page = &mut Page::open(reduce, cx);
                let name = format!("reduce {reduce}, card {card}, goes {goes}");
                page.writes(19, 1);
                page.frames(45);
                let before = page.at();
                page.writes(20, 1);
                page.frames(45);
                let line = page.at() - before;
                assert!((10. ..60.).contains(&line), "{name}: a line is {line}");

                let (still, bare) = (page.at(), page.docked());
                let mut stays = |page: &mut Page, what: &str, words: std::ops::Range<usize>| {
                    let mut moved = false;
                    for word in words {
                        page.writes(20, word);
                        for n in 0..4 {
                            page.frames(1);
                            let by = page.at() - still;
                            if by.abs() > 1. && !moved {
                                moved = true;
                                faults.push(format!("{name}, {what}: by {by}, {word}.{n}"));
                            }
                        }
                    }
                };
                if card {
                    page.queues(3);
                } else {
                    let toasts = page.stores.toasts.clone();
                    toasts.update(page.vcx, |t, cx| {
                        t.show(NoticeLevel::Info, "Seed order: The answer is ready.", cx)
                    });
                }
                stays(page, "comes", 2..8);
                let high = page.docked() - bare;
                assert!(high > 30., "{name}: nothing docked, {high}");
                if goes {
                    if card {
                        page.queues(0);
                    } else {
                        let toasts = page.stores.toasts.clone();
                        toasts.update(page.vcx, |t, cx| t.dismiss(t.toasts[0].id, cx));
                    }
                    stays(page, "goes", 8..14);
                    let left = page.docked() - bare;
                    assert!(left.abs() < 1., "{name}: {left} still docked");
                } else {
                    let before = page.at();
                    page.writes(21, 1);
                    page.frames(60);
                    let by = page.at() - before;
                    if !(line - 1. ..=2. * line + 1.).contains(&by) {
                        faults.push(format!("{name}, a line of {line}: by {by}"));
                    }
                }
                let at = page.at();
                page.ends();
                for n in 0..40 {
                    page.frames(1);
                    let by = page.at() - at;
                    if by.abs() > 1. {
                        faults.push(format!("{name}, the end: by {by}, {n}"));
                        break;
                    }
                }
            }
        }
    }
    assert!(faults.is_empty(), "{}", faults.join("\n"));
}

/// The answer is written above a card that goes and comes back, as the queue's does: the
/// page goes back for it in no frame, and moves with new lines alone.
#[gpui_kit::test]
fn a_card_that_comes_back_moves_nothing(cx: &mut TestAppContext) {
    let mut faults = vec![];
    for reduce in [true, false] {
        let page = &mut Page::open(reduce, cx);
        page.writes(19, 1);
        page.frames(45);
        let (start, bare) = (page.at(), page.docked());
        page.queues(3);
        for lines in 20..32 {
            page.writes(lines, 1);
            page.frames(6);
        }
        page.frames(45);
        let (above, card) = (page.at(), page.docked() - bare);
        assert!(card > 100., "{reduce}: nothing docked, {card}");
        assert!(above > start + card + 100., "{reduce}: still under it");
        for (round, drafts) in [0, 3, 0, 3].into_iter().enumerate() {
            page.queues(drafts);
            let mut moved = false;
            for word in 2..8 {
                page.writes(31, word + 6 * round);
                for n in 0..4 {
                    page.frames(1);
                    let by = page.at() - above;
                    if by.abs() > 1. && !moved {
                        moved = true;
                        faults.push(format!("{reduce}, {round}: by {by}, {word}.{n}"));
                    }
                }
            }
        }
        page.writes(33, 1);
        page.frames(45);
        let by = page.at() - above;
        if !(20. ..120.).contains(&by) {
            faults.push(format!("{reduce}, two lines: by {by}"));
        }
    }
    assert!(faults.is_empty(), "{}", faults.join("\n"));
}

/// "This chat used <agent>" comes once the chat's models are read, and goes with Switch.
/// It lies over the page like a card, wherever that stands.
#[gpui_kit::test]
fn the_offer_of_the_chats_agent_moves_nothing(cx: &mut TestAppContext) {
    let agent = "agent:north:codex:gpt-test";
    let models = move |selected: &str| {
        serde_json::json!({
            "models": [{"id": "k", "name": "Kestrel"}],
            "agents": [{"id": agent, "name": "Codex"}],
            "agentNames": {agent: "Codex"},
            "selectedId": selected,
            // Named while another model is chosen.
            "chatAgent": (selected != agent).then_some(agent)
        })
    };
    let mut faults = vec![];
    for reduce in [true, false] {
        for state in ["written on", "at the end", "read further up"] {
            let mut listing = None;
            let before = |daemon: &FakeDaemon| {
                daemon.on::<methods::ModelsList>(move |_| Ok(models("k")));
                daemon.on::<methods::ModelsSelect>(move |_| Ok(models(agent)));
                listing = Some(daemon.hold::<methods::ModelsList>());
            };
            let page = &mut Page::open_with(reduce, before, cx);
            let name = format!("reduce {reduce}, {state}");
            page.writes(19, 1);
            page.frames(45);
            if state != "written on" {
                page.ends();
                page.frames(45);
            }
            if state == "read further up" {
                page.vcx.simulate_event(gpui_kit::ScrollEvent {
                    position: gpui_kit::point(gpui_kit::px(400.), gpui_kit::px(200.)),
                    delta: gpui_kit::ScrollDelta::Pixels(gpui_kit::point(
                        gpui_kit::px(0.),
                        gpui_kit::px(300.),
                    )),
                    ..Default::default()
                });
                page.frames(10);
            }
            let (still, bare) = (page.at(), page.docked());
            assert!(
                page.vcx.debug_bounds("chat-agent-offer").is_none(),
                "{name}"
            );
            let mut stays = |page: &mut Page, what: &str| {
                let mut moved = false;
                for n in 0..20 {
                    if state == "written on" {
                        page.writes(19, 2 + n / 4);
                    }
                    page.frames(1);
                    let by = page.at() - still;
                    if by.abs() > 1. && !moved {
                        moved = true;
                        faults.push(format!("{name}, {what}: by {by}, {n}"));
                    }
                }
            };
            listing.take().expect("held").release();
            stays(page, "comes");
            let high = page.docked() - bare;
            assert!(high > 20., "{name}: nothing docked, {high}");
            let switch = page.vcx.debug_bounds("chat-agent-switch").expect("Switch");
            page.vcx
                .simulate_click(switch.center(), gpui_kit::Modifiers::none());
            stays(page, "goes");
            let left = page.docked() - bare;
            assert!(left.abs() < 1., "{name}: {left} still docked");
        }
    }
    assert!(faults.is_empty(), "{}", faults.join("\n"));
}
