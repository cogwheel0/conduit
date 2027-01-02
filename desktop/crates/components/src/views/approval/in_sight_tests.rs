//! The answer the keys choose can be seen: in the list of answers, and in a card that
//! scrolls itself in a low window.

use std::rc::Rc;

use gpui_kit::component::Root;
use gpui_kit::component::input::InputEvent;
use gpui_kit::{Context, Focusable as _, Modifiers, TestAppContext, VisualTestContext};

use super::*;

const COUNT: usize = 30;

struct Bench {
    /// A question's answers, else a plain choice.
    question: bool,
    room: Option<f32>,
    chosen: usize,
    /// Which of two questions is shown, where a request asks both.
    step: Option<usize>,
    /// The field for own words, the last answer where there is one.
    own: Option<Entity<InputState>>,
}

impl Render for Bench {
    fn render(&mut self, _: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        let options = (0..COUNT)
            .map(|i| SelectOption {
                label: format!("Harbour {i}").into(),
                detail: None,
            })
            .collect();
        let kind = if self.question {
            ApprovalKind::Question {
                question: "Which harbour is the boat in?".into(),
                options,
                selected: Some(self.chosen).filter(|chosen| *chosen < COUNT),
                other: self.own.clone().map(|own| (own, "Another one".into())),
                other_selected: self.chosen == COUNT,
            }
        } else {
            ApprovalKind::Select {
                options,
                selected: self.chosen,
            }
        };
        let (bench, step) = (cx.entity(), self.step);
        let card = ApprovalCard::new("harbour", "Harbour", "", "", kind)
            .room(self.room.map(px))
            .when_some(step, |card, step| card.step(step, 2))
            .on_option(Rc::new(move |i, _, cx| {
                bench.update(cx, |b, cx| {
                    b.chosen = i;
                    cx.notify();
                })
            }));
        div().size_full().flex().flex_col().child(card)
    }
}

fn is_seen(vcx: &mut VisualTestContext, answer: usize, within: &'static str) -> bool {
    let name: &'static str = format!("approval-answer-{answer}").leak();
    let (answer, view) = (
        vcx.debug_bounds(name).expect("drawn"),
        vcx.debug_bounds(within).expect("drawn"),
    );
    answer.top() >= view.top() - px(0.5) && answer.bottom() <= view.bottom() + px(0.5)
}

fn dress(cx: &mut App) {
    cx.set_global(crate::theme::ConduitTheme::new_on(
        "conduit",
        false,
        crate::theme::DesignPrefs::default(),
        gpui_kit::blue(),
        true,
    ));
    cx.set_global(crate::strings::Strings::default());
}

/// The answers have the keyboard.
fn bench(
    question: bool,
    room: Option<f32>,
    step: Option<usize>,
    cx: &mut TestAppContext,
) -> (Entity<Bench>, &mut VisualTestContext) {
    let (bench, vcx) = cx.add_window_view(move |_, cx| {
        dress(cx);
        Bench {
            question,
            room,
            chosen: 0,
            step,
            own: None,
        }
    });
    vcx.run_until_parked();
    vcx.update(|window, cx| window.focus_next(cx));
    (bench, vcx)
}

#[gpui_kit::test]
fn the_answer_the_keys_choose_is_seen(cx: &mut TestAppContext) {
    for (question, room) in [
        (true, None),
        (true, Some(700.)),
        (true, Some(260.)),
        (false, Some(260.)),
    ] {
        let what = format!("a question: {question}, room {room:?}");
        let (bench, vcx) = bench(question, room, None, cx);
        let keys = [
            ("end", COUNT - 1),
            ("up", COUNT - 2),
            ("home", 0),
            ("down", 1),
        ];
        let more = (2..COUNT).map(|i| ("down", i));
        for (key, chosen) in keys.into_iter().chain(more) {
            vcx.simulate_keystrokes(key);
            vcx.run_until_parked();
            assert_eq!(
                bench.read_with(vcx, |b, _| b.chosen),
                chosen,
                "{what}: {key}"
            );
            if question {
                assert!(
                    is_seen(vcx, chosen, "approval-answers"),
                    "{what}: {key}, {chosen} in the list"
                );
            }
            if room.is_some() {
                assert!(
                    is_seen(vcx, chosen, "approval-scroll"),
                    "{what}: {key}, {chosen} in the card"
                );
            }
        }
    }
}

/// After another question of the same request, which begins at its top.
#[gpui_kit::test]
fn the_chosen_answer_is_seen_as_its_question_is_there_again(cx: &mut TestAppContext) {
    for room in [None, Some(260.)] {
        let (bench, vcx) = bench(true, room, Some(0), cx);
        vcx.simulate_keystrokes("end");
        vcx.run_until_parked();
        for (step, chosen) in [(1, 0), (0, COUNT - 1)] {
            bench.update(vcx, |b, cx| {
                (b.step, b.chosen) = (Some(step), chosen);
                cx.notify();
            });
            vcx.run_until_parked();
            let card = room.map(|_| "approval-scroll");
            for view in ["approval-answers"].into_iter().chain(card) {
                assert!(
                    is_seen(vcx, chosen, view),
                    "room {room:?}: question {step}, {chosen} in {view}"
                );
            }
        }
    }
}

/// Chosen before, and scrolled away from: the key has nothing else to choose.
#[gpui_kit::test]
fn a_key_shows_what_is_chosen_already(cx: &mut TestAppContext) {
    for question in [true, false] {
        let (bench, vcx) = bench(question, Some(260.), None, cx);
        for (key, chosen) in [("end", COUNT - 1), ("home", 0), ("down", COUNT - 1)] {
            bench.update(vcx, |b, cx| {
                b.chosen = chosen;
                cx.notify();
            });
            vcx.run_until_parked();
            assert!(!is_seen(vcx, chosen, "approval-scroll"));
            vcx.simulate_keystrokes(key);
            vcx.run_until_parked();
            assert_eq!(bench.read_with(vcx, |b, _| b.chosen), chosen);
            assert!(
                is_seen(vcx, chosen, "approval-scroll"),
                "a question: {question}, {key}"
            );
        }
    }
}

/// The field for own words is chosen as it has the keyboard, which Tab gives it. A click
/// gives it too, and moves nothing from under the pointer.
#[gpui_kit::test]
fn own_words_are_seen_as_tab_reaches_their_field(cx: &mut TestAppContext) {
    let mut bench = None;
    let (_, vcx) = cx.add_window_view(|window, cx| {
        gpui_kit::init(cx);
        dress(cx);
        let own = cx.new(|cx| InputState::new(window, cx));
        let view = cx.new(|cx: &mut Context<Bench>| {
            cx.subscribe(&own, |b, _, event: &InputEvent, cx| {
                if matches!(event, InputEvent::Focus) {
                    b.chosen = COUNT;
                    cx.notify();
                }
            })
            .detach();
            Bench {
                question: true,
                room: Some(260.),
                chosen: 0,
                step: None,
                own: Some(own.clone()),
            }
        });
        bench = Some((view.clone(), own));
        Root::new(view, window, cx)
    });
    let (bench, own) = bench.expect("made");
    // A field tells of its focus in the window in front only.
    vcx.update(|window, _| window.activate_window());
    vcx.run_until_parked();

    vcx.simulate_mouse_move(point(px(1.), px(1.)), None, Modifiers::default());
    own.update_in(vcx, |own, window, cx| {
        window.focus(&own.focus_handle(cx), cx)
    });
    vcx.run_until_parked();
    assert_eq!(bench.read_with(vcx, |b, _| b.chosen), COUNT);
    assert!(!is_seen(vcx, COUNT, "approval-scroll"));

    for keys in ["shift-tab tab", "shift-tab home tab"] {
        vcx.simulate_keystrokes(keys);
        vcx.run_until_parked();
        assert_eq!(bench.read_with(vcx, |b, _| b.chosen), COUNT, "{keys}");
        for view in ["approval-answers", "approval-scroll"] {
            assert!(is_seen(vcx, COUNT, view), "{keys}: in {view}");
        }
    }
}
