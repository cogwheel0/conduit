//! Where a page of Settings stands when it opens, and when one goes back to it.

use conduit_components::views::settings::PaneScrollRequest;

use super::*;

/// Where the page shown ends: it moves as the page is scrolled.
fn end(vcx: &mut gpui_kit::VisualTestContext) -> gpui_kit::Pixels {
    draw_settled(vcx);
    vcx.debug_bounds("settings-page-end").expect("a page").top()
}

/// Scrolls the page shown to `fraction` of its height; where it ends then.
fn scroll(fraction: f32, vcx: &mut gpui_kit::VisualTestContext) -> gpui_kit::Pixels {
    vcx.update(|_, cx| cx.set_global(PaneScrollRequest(Some(fraction))));
    end(vcx)
}

/// A page opened from the list or a row begins at its top, however far the one
/// before was scrolled; Back finds the page behind where it was left.
#[gpui_kit::test]
fn a_page_opens_at_its_top_and_back_finds_the_one_behind_where_it_was(cx: &mut TestAppContext) {
    let (view, vcx) = open_seeded(cx);
    vcx.simulate_resize(gpui_kit::size(px(800.), px(300.)));
    let show = |tab: Tab, vcx: &mut gpui_kit::VisualTestContext| {
        view.update(vcx, |v, cx| v.show_tab(tab, cx));
        end(vcx)
    };
    // Each shown once, so what it reads is there, and measured at its top.
    let pages = [Tab::Hermes, Tab::Direct, Tab::Keyboard, Tab::Connections];
    let tops = pages.map(|tab| {
        show(tab, vcx);
        scroll(0., vcx)
    });
    let [hermes, direct, keyboard, connections] = tops;

    // From the list.
    assert!(scroll(1., vcx) < connections, "Connections doesn't scroll");
    assert_eq!(show(Tab::Keyboard, vcx), keyboard, "Keyboard");
    assert!(scroll(1., vcx) < keyboard, "Keyboard doesn't scroll");
    assert_eq!(show(Tab::Connections, vcx), connections, "Connections");

    // A deep page, and back: one that is scrolled meanwhile, and one too short
    // for that (its list isn't answered here).
    for (tab, top, scrolls) in [(Tab::Hermes, hermes, true), (Tab::Direct, direct, false)] {
        show(Tab::Connections, vcx);
        let left = scroll(0.5, vcx);
        assert!(left < connections);
        assert_eq!(show(tab, vcx), top, "{tab:?}");
        assert_eq!(scroll(1., vcx) < top, scrolls, "{tab:?}");
        view.update(vcx, |v, cx| assert!(v.go_back(cx)));
        assert_eq!(end(vcx), left, "back from {tab:?}");
    }

    // By way of another deep page, found in the search.
    let left = scroll(0.5, vcx);
    show(Tab::Hermes, vcx);
    show(Tab::Direct, vcx);
    view.update(vcx, |v, cx| assert!(v.go_back(cx)));
    assert_eq!(end(vcx), left, "back by way of another");
    // Another page in between ends that.
    show(Tab::Hermes, vcx);
    show(Tab::Keyboard, vcx);
    show(Tab::Direct, vcx);
    view.update(vcx, |v, cx| assert!(v.go_back(cx)));
    assert_eq!(end(vcx), connections, "from elsewhere");

    // Its parent chosen in the list instead: from its top, as any page.
    scroll(0.5, vcx);
    show(Tab::Direct, vcx);
    assert_eq!(show(Tab::Connections, vcx), connections);
}

/// Why a status was refused stands below a low window's edge: it comes into view. Opened
/// again, the page begins at its top, though that still stands there.
#[gpui_kit::test]
fn an_answer_on_a_page_comes_into_view(cx: &mut TestAppContext) {
    use crate::views::sheet::bench::drawn;
    let low = px(300.);
    let (view, vcx) = open_seeded(cx);
    vcx.simulate_resize(gpui_kit::size(px(800.), low));
    let shows = |tab: Tab, vcx: &mut gpui_kit::VisualTestContext| {
        view.update(vcx, |v, cx| v.show_tab(tab, cx));
        drawn(vcx);
    };
    shows(Tab::Profile, vcx);
    let profile = view.update_in(vcx, |v, window, cx| v.profile_pane(window, cx));
    let editable = serde_json::json!({"id": "u1", "name": "Avery", "statusEditable": true});
    profile.update(vcx, |p, cx| {
        p.profile = Some(serde_json::from_value(editable).unwrap());
        cx.notify();
    });
    drawn(vcx);
    profile.update(vcx, |p, cx| {
        p.status_note = Some(false);
        cx.notify();
    });
    drawn(vcx);
    let why = |vcx: &mut gpui_kit::VisualTestContext| {
        (vcx.debug_bounds("profile-status-error")).expect("why it was refused")
    };
    let said = why(vcx);
    assert!(said.top() >= px(0.) && said.bottom() <= low, "{said:?}");
    shows(Tab::Keyboard, vcx);
    shows(Tab::Profile, vcx);
    assert!(why(vcx).top() > low, "the page opened scrolled");
}

/// A model's prompt that was refused has its editor again under the list of models: that
/// comes into view with why, which VoiceOver hears.
#[gpui_kit::test]
fn a_refused_prompts_editor_comes_into_view(cx: &mut TestAppContext) {
    use crate::views::sheet::bench::drawn;
    let low = px(480.);
    let (view, vcx) = open_seeded(cx);
    vcx.simulate_resize(gpui_kit::size(px(800.), low));
    view.update(vcx, |v, cx| v.show_tab(Tab::Chats, cx));
    drawn(vcx);
    let chats = view.update_in(vcx, |v, window, cx| v.chats_pane(window, cx));
    let models: Vec<_> = (0..12)
        .map(|i| serde_json::json!({"id": format!("m{i}"), "name": format!("Model {i}")}))
        .collect();
    chats.update(vcx, |p, cx| {
        let models = serde_json::json!({ "models": models });
        p.models = Some(serde_json::from_value(models).unwrap());
        cx.notify();
    });
    drawn(vcx);
    chats.update(vcx, |p, cx| {
        p.editor = Some(chats::PromptEditor {
            model_id: "m1".into(),
            model_name: "Model 1".into(),
            prompt: Some(conduit_protocol::ModelPrompt {
                model_id: "m1".into(),
                editable: true,
                writable: true,
                prompt: "Be curt.".into(),
            }),
            error: true,
        });
        cx.notify();
    });
    drawn(vcx);
    let editor = vcx.debug_bounds("model-prompt-editor").expect("the editor");
    let why = vcx.debug_bounds("model-prompt-error").expect("why");
    assert!(
        editor.top() >= px(0.) && editor.bottom() <= low,
        "{editor:?}"
    );
    assert!(why.bottom() <= editor.bottom(), "{why:?}");
}
