//! One line of what an answer did: its reasoning, a tool call, a status.

use conduit_components::assets::{IconName, icon};
use conduit_components::theme::ConduitTheme;
use conduit_protocol::{MessageStatusDto, StatusPhrase};
use gpui_kit::prelude::*;
use gpui_kit::{Div, SharedString, div, px};

use super::blocks::{ACTIVITY_ROW, DISCLOSURE_TEXT};

/// One activity line's row: [`ACTIVITY_ROW`] high, its parts centred. A
/// focusable line wraps it: the keyboard outline grows outward from the
/// wrapper (its margin cancels its border and padding), so the row's own
/// height must be on this child, or the line would take 8 pt less than it
/// draws whenever Full Keyboard Access is on (r2's uneven 30/26/22 pitch).
pub(super) fn activity_line() -> Div {
    div()
        .h(px(ACTIVITY_ROW))
        .min_w_0()
        .flex()
        .items_center()
        .gap(px(6.))
}

/// `line` with a title that wraps where it is too long for the column. The
/// marks beside it stay on its first line ([`line_mark`]).
pub(super) fn wrapping(line: Div) -> Div {
    line.h_auto().min_h(px(ACTIVITY_ROW)).items_start()
}

/// A line that is a title alone ([`line_title`]) and its marks.
pub(super) fn wrapping_line() -> Div {
    wrapping(activity_line())
}

pub(super) fn line_mark(mark: impl IntoElement) -> Div {
    div()
        .flex_none()
        .h(px(ACTIVITY_ROW))
        .flex()
        .items_center()
        .child(mark)
}

pub(super) fn line_title(title: String) -> Div {
    div()
        .min_w_0()
        .py(px((ACTIVITY_ROW - 18.) / 2.))
        .line_height(px(18.))
        .text_size(px(DISCLOSURE_TEXT))
        .child(SharedString::from(title))
}

/// A step of an opened line: `said` wraps beside its mark, a failed tool's the one that
/// its own line has.
pub(super) fn timeline_step(step: &MessageStatusDto, said: String, t: &ConduitTheme) -> Div {
    let r = t.roles;
    let failed = step.phrase == Some(StatusPhrase::HermesToolFailed);
    let (glyph, tint) = match (failed, step.done) {
        (true, _) => (IconName::CircleAlert, r.danger),
        (false, true) => (IconName::Check, r.text_faint),
        (false, false) => (IconName::Circle, r.text_faint),
    };
    let mark = div().flex_none().h(px(18.)).flex().items_center();
    div()
        .flex()
        .items_start()
        .gap(px(6.))
        .line_height(px(18.))
        .text_size(px(t.metrics.control))
        .text_color(r.text_subtle)
        .child(mark.child(icon(glyph, 12., tint)))
        .child(div().flex_1().min_w_0().child(SharedString::from(said)))
}

#[cfg(test)]
mod tests {
    use gpui_kit::TestAppContext;

    use super::*;
    use crate::stores::chat::{ChatStore, Role, RowItem};
    use crate::views::chat::rows::{AssistantRow, RowHost, RowSink};

    /// A long title from the server takes the lines it needs in a narrow
    /// window, and what follows starts under them.
    #[gpui_kit::test]
    fn a_long_title_of_a_line_takes_the_room_it_needs(cx: &mut TestAppContext) {
        cx.update(crate::views::test_globals);
        let daemon = crate::stores::rpc::fake::FakeDaemon::new();
        let store =
            cx.new(|cx| ChatStore::new(daemon.rpc(), std::rc::Rc::new(|_, _| {}), "c1".into(), cx));
        let long = "Compared the tide tables of the last six weeks with the harbour's own \
                    notes, and looked up when the ferry leaves on a Sunday";
        let mut drawn = vec![];
        for words in ["Tides", long] {
            let host = RowHost {
                store: store.downgrade(),
                pane: RowSink::None,
                server_id: None,
                composer: None,
            };
            let item = RowItem {
                key: "a1".into(),
                role: Role::Assistant,
                stored: true,
                blocks: serde_json::from_value(serde_json::json!([
                    {"kind": "reasoning", "title": "summary", "summary": words, "body": "Low."},
                    {"kind": "status", "statuses": [{"description": words, "done": true}]},
                ]))
                .unwrap(),
                ..Default::default()
            };
            let (_, vcx) =
                cx.add_window_view(|_, _| AssistantRow::new(host, item, Default::default()));
            vcx.simulate_resize(gpui_kit::size(px(320.), px(600.)));
            vcx.run_until_parked();
            let reasoning = vcx.debug_bounds("reasoning-line").expect("the reasoning");
            let status = vcx.debug_bounds("status-line").expect("the status");
            drawn.push((
                [reasoning, status].map(|line| f32::from(line.size.height)),
                f32::from(status.top() - reasoning.bottom()),
            ));
        }
        // Against a short one: a line's frame has its focus ring's room too.
        let [(short, apart), (long, still)] = drawn[..] else {
            panic!("{drawn:?}");
        };
        for (short, long) in short.into_iter().zip(long) {
            let more = (long - short) / 18.;
            assert!(more >= 2. && more.fract() == 0., "{drawn:?}");
        }
        assert_eq!(apart, still, "the next line isn't under it: {drawn:?}");
    }
}
