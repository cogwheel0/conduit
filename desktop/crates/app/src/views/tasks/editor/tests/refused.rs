//! What a task's Save was refused for, in a window too low for its form.

use gpui_kit::{TestAppContext, VisualTestContext, px, size};

use super::{bench, daily_editor, methods, sheet};
use crate::views::sheet::bench::{drawn, in_view, scrolled};

/// Refused for its name, and then failed as a whole with nothing drawn between: why it
/// failed comes into view, and not the name again, which still stands there in error.
#[gpui_kit::test]
fn why_a_save_failed_comes_into_view_below_a_field_in_error(cx: &mut TestAppContext) {
    let (daemon, stores, vcx) = bench(cx);
    let task = daily_editor(&daemon, &stores, vcx);
    let window = vcx.update(|_, cx| sheet::current_window(cx)).unwrap();
    let vcx = VisualTestContext::from_window(window, vcx).into_mut();
    vcx.simulate_resize(size(px(600.), px(260.)));
    drawn(vcx);
    daemon.on::<methods::AutomationsSave>(|p| {
        Ok(serde_json::json!({
            "fields": p["fields"], "changed": false, "saved": false, "issues": ["nameRequired"],
        }))
    });
    scrolled(1., vcx);
    task.update_in(vcx, |e, window, cx| e.save(window, cx));
    drawn(vcx);
    assert!(in_view("field-refused", vcx), "the name");

    // As the failed Save leaves it, with no frame since the press.
    task.update(vcx, |e, cx| {
        sheet::asked(cx);
        e.failure = Some("Could not save this task.".into());
        cx.notify();
    });
    drawn(vcx);
    assert!(vcx.debug_bounds("field-refused").is_some(), "the premise");
    assert!(in_view("task-error", vcx));
}

/// What is missing below the name is said under its own part of the form: in view on
/// every press.
#[gpui_kit::test]
fn what_is_missing_comes_into_view(cx: &mut TestAppContext) {
    for (issue, away) in [
        ("promptRequired", 1.),
        ("modelRequired", 0.),
        ("scheduleIncomplete", 0.),
        ("channelRequired", 0.),
    ] {
        let (daemon, stores, vcx) = bench(cx);
        let task = daily_editor(&daemon, &stores, vcx);
        let window = vcx.update(|_, cx| sheet::current_window(cx)).unwrap();
        let vcx = VisualTestContext::from_window(window, vcx).into_mut();
        vcx.simulate_resize(size(px(600.), px(260.)));
        drawn(vcx);
        daemon.on::<methods::AutomationsSave>(move |p| {
            Ok(serde_json::json!({
                "fields": p["fields"], "changed": false, "saved": false, "issues": [issue],
            }))
        });
        for press in 1..=2 {
            scrolled(away, vcx);
            if press == 2 {
                assert!(!in_view("task-issue", vcx), "the premise: {issue}");
            }
            task.update_in(vcx, |e, window, cx| e.save(window, cx));
            drawn(vcx);
            assert!(in_view("task-issue", vcx), "{issue}, press {press}");
        }
        vcx.update(|_, cx| sheet::dismiss(cx));
    }
}
