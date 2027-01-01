//! What an event's Save was refused for, in a window too low for its form.

use gpui_kit::{TestAppContext, VisualTestContext, px, size};

use super::{editor, methods, sheet};
use crate::views::sheet::bench::{drawn, in_view, scrolled};

/// A Save without a calendar, in a window too low for the form, on every press.
#[gpui_kit::test]
fn a_missing_calendar_comes_into_view(cx: &mut TestAppContext) {
    let (daemon, editor, vcx) = editor(cx);
    daemon.on::<methods::CalendarSave>(|p| {
        Ok(serde_json::json!({
            "fields": p["fields"], "saved": false, "issues": ["calendarRequired"],
        }))
    });
    let window = vcx.update(|_, cx| sheet::current_window(cx)).unwrap();
    let vcx = VisualTestContext::from_window(window, vcx).into_mut();
    vcx.simulate_resize(size(px(600.), px(260.)));
    editor.update(vcx, |e, cx| {
        let calendar = serde_json::json!({"id": "c", "name": "Allotment"});
        let calendar = serde_json::from_value(calendar).unwrap();
        e.editor.as_mut().unwrap().calendars = vec![calendar];
        e.fields.as_mut().unwrap().calendar_id = String::new();
        cx.notify();
    });
    drawn(vcx);
    for press in 1..=2 {
        scrolled(0., vcx);
        if press == 2 {
            assert!(!in_view("part-error", vcx), "the premise");
        }
        editor.update_in(vcx, |e, window, cx| e.save(window, cx));
        drawn(vcx);
        assert_eq!(daemon.calls::<methods::CalendarSave>().len(), press);
        let seen = in_view("part-error", vcx);
        assert!(seen, "press {press}");
    }
}
