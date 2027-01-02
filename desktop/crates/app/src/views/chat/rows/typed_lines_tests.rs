//! One's own message, drawn as Markdown, has the lines it was typed with.

use gpui_kit::{TestAppContext, VisualTestContext, px, size};

use super::*;

#[gpui_kit::test]
fn a_question_has_the_lines_it_was_typed_with(cx: &mut TestAppContext) {
    cx.update(crate::views::test_globals);
    let asked = |text: &str| RowItem {
        key: "q1".into(),
        role: MessageRole::User,
        text: text.into(),
        ..Default::default()
    };
    let flags = || RowFlags {
        interface: conduit_protocol::InterfaceSettingsDto {
            render_markdown_in_user_messages: true,
            ..Default::default()
        },
        ..Default::default()
    };
    let host = RowHost {
        store: WeakEntity::new_invalid(),
        pane: RowSink::None,
        server_id: None,
        composer: None,
    };
    let (row, vcx) = cx.add_window_view(|_, _| UserRow::new(host, asked("The blue one"), flags()));
    vcx.simulate_resize(size(px(700.), px(600.)));
    let height = |item: RowItem, vcx: &mut VisualTestContext| {
        row.update(vcx, |row, cx| row.set(item, flags(), cx));
        for _ in 0..3 {
            vcx.run_until_parked();
            vcx.update(|window, cx| window.draw(cx).clear(cx));
        }
        let bubble = vcx.debug_bounds("question-bubble-q1").expect("the bubble");
        f32::from(bubble.size.height)
    };
    let one = height(asked("The blue one The old one"), vcx);
    let two = height(asked("The blue one\nThe old one"), vcx);
    let three = height(asked("The blue one\nThe old one\nNone"), vcx);
    assert!(two > one + 10., "{one} {two}");
    assert!(
        (three - two - (two - one)).abs() < 1.,
        "{one} {two} {three}"
    );
    // As it comes back from the server.
    let read = RowItem {
        stored: true,
        ..asked("The blue one\nThe old one")
    };
    assert_eq!(height(read, vcx), two);
}
