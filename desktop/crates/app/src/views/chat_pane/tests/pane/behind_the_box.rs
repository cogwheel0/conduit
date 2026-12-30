//! The message box floats over the chat: what lies behind it isn't there for the mouse.

use gpui_kit::{point, px};

use super::*;

/// Suggestions behind the box, the strip under it and the round button above it: a click
/// there sends none of them. In the open, it does.
#[gpui_kit::test]
fn a_click_on_the_message_box_presses_nothing_behind_it(cx: &mut TestAppContext) {
    let (daemon, stores, pane, vcx) = bench(cx);
    // So many that the first is well above the chat's end: the round button shows there.
    let suggestions: Vec<_> = (0..8).map(|n| format!("And tide {n}?")).collect();
    let text = "A line about the tides.\n\n".repeat(80);
    daemon.returns::<methods::ChatsGet>(chat_a(serde_json::json!([
        {"id": "u1", "role": "user", "content": "When is high tide?", "timestampMs": 1},
        {"id": "a1", "role": "assistant", "content": text, "timestampMs": 2, "model": "k", "blocks": [
            {"kind": "text", "markdown": text},
            {"kind": "followUps", "followUps": suggestions},
        ]},
    ])));
    stores.navigation.update(vcx, |n, cx| n.open("a", cx));
    let draw = |vcx: &mut VisualTestContext| {
        for _ in 0..8 {
            vcx.run_until_parked();
            vcx.executor()
                .advance_clock(std::time::Duration::from_millis(100));
            vcx.update(|window, cx| {
                window.refresh();
                window.draw(cx).clear(cx)
            });
        }
    };
    draw(vcx);
    let transcript = pane.read_with(vcx, |p, _| {
        p.chat.as_ref().expect("a chat is shown").transcript.clone()
    });
    for (place, below, click) in [
        ("composer-capsule", 0., "the box"),
        ("composer-capsule", 30., "the strip under it"),
        ("scroll-to-bottom", 0., "the round button"),
    ] {
        // Away from the end the round button shows.
        transcript.update(vcx, |t, cx| t.scroll_by(px(-100.), cx));
        draw(vcx);
        let suggestion = |vcx: &mut VisualTestContext| {
            vcx.debug_bounds("follow-up-a1-0")
                .expect("the suggestion is laid out")
        };
        let at = vcx.debug_bounds(place).expect(click).center() + point(px(0.), px(below));
        let up = suggestion(vcx).center().y - at.y;
        transcript.update(vcx, |t, cx| t.scroll_by(up, cx));
        draw(vcx);
        assert!(suggestion(vcx).contains(&at), "behind {click}");
        let there = vcx.debug_bounds(place).expect(click);
        assert_eq!(there.center() + point(px(0.), px(below)), at, "{click}");
        vcx.simulate_click(at, gpui_kit::Modifiers::none());
        vcx.run_until_parked();
        assert!(daemon.calls::<methods::TurnsSend>().is_empty(), "{click}");
    }
    transcript.update(vcx, |t, cx| t.scroll_to_end(cx));
    draw(vcx);
    let open = vcx.debug_bounds("follow-up-a1-0").expect("in the open");
    vcx.simulate_click(open.center(), gpui_kit::Modifiers::none());
    vcx.run_until_parked();
    assert_eq!(daemon.calls::<methods::TurnsSend>().len(), 1);
}
