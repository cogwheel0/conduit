//! A sheet's dialog in the accessibility tree: its name, and its modal
//! boundary around the body and the footer.

use serde_json::Value;

use super::*;

/// Off the Mac the dialog's title (its name to screen readers) follows
/// the sheet's label as it changes.
#[gpui_kit::test]
fn a_dialogs_title_follows_its_label(cx: &mut gpui_kit::TestAppContext) {
    let (_daemon, _stores, vcx) = bench::bench(cx);
    let label = Rc::new(std::cell::RefCell::new("Synthetic Settings…".to_string()));
    let named = label.clone();
    let body = vcx
        .update(|window, cx| open_on(Hang::Dialog, window, 400., cx, move |_, _| Renamer(named)))
        .expect("the sheet opens");
    vcx.run_until_parked();
    let sheet = vcx.update(|_, cx| current_window(cx)).unwrap();
    let mut sheet_cx = gpui_kit::VisualTestContext::from_window(sheet, &vcx.cx);
    sheet_cx.update(|window, cx| window.draw(cx).clear(cx));
    assert_eq!(
        sheet_cx.window_title().as_deref(),
        Some("Synthetic Settings…")
    );
    *label.borrow_mut() = "Synthetic Server".into();
    body.update(&mut sheet_cx, |_, cx| cx.notify());
    sheet_cx.update(|window, cx| window.draw(cx).clear(cx));
    sheet_cx.run_until_parked();
    assert_eq!(sheet_cx.window_title().as_deref(), Some("Synthetic Server"));
}

/// A body with Cancel in the sheet's footer, as the Hermes model picker's.
struct Footed;

impl Render for Footed {
    fn render(&mut self, _: &mut Window, _: &mut Context<Self>) -> impl IntoElement {
        div().child("Pick a model")
    }
}

impl SheetBody for Footed {
    fn cancel(&mut self, _: &mut Window, _: &mut Context<Self>) {}

    fn label(&self, _: &App) -> SharedString {
        "Default Model".into()
    }

    fn footer(&mut self, _: &mut Window, _: &mut Context<Self>) -> Option<AnyElement> {
        Some(
            conduit_components::views::kit::Button::new("footed-cancel", "Cancel")
                .into_any_element(),
        )
    }
}

/// A sheet is one modal dialog to VoiceOver, its footer (Cancel) inside
/// it with the body: a sighted user's way out is never outside the
/// boundary a screen reader keeps to.
#[gpui_kit::test]
fn a_sheets_footer_is_inside_its_modal_dialog(cx: &mut gpui_kit::TestAppContext) {
    let (_daemon, _stores, vcx) = bench::bench(cx);
    vcx.update(|window, cx| open_on(Hang::Dialog, window, 400., cx, |_, _| Footed))
        .expect("the sheet opens");
    vcx.run_until_parked();
    let sheet = vcx.update(|_, cx| current_window(cx)).unwrap();
    let mut sheet_cx = gpui_kit::VisualTestContext::from_window(sheet, &vcx.cx);
    sheet_cx.update(|window, _| {
        window.simulate_a11y_activation();
        window.refresh();
    });
    sheet_cx.run_until_parked();
    let json = sheet_cx
        .update(|window, _| window.debug_a11y_tree_json())
        .expect("no tree");
    let tree: Value = serde_json::from_str(&json).unwrap();
    let nodes = tree["nodes"].as_object().unwrap();
    let (modal, _) = nodes
        .iter()
        .find(|(_, n)| n["aria"]["role"] == "Dialog" && n["aria"]["modal"] == true)
        .expect("no modal dialog in the sheet");
    let mut inside = vec![];
    let mut next = vec![modal.clone()];
    while let Some(id) = next.pop() {
        for c in nodes[&id]["children"].as_array().into_iter().flatten() {
            let c = c.as_str().unwrap().to_string();
            inside.push(
                nodes[&c]["aria"]["label"]
                    .as_str()
                    .unwrap_or("")
                    .to_string(),
            );
            next.push(c);
        }
    }
    assert!(
        inside.iter().any(|l| l == "Cancel"),
        "Cancel is outside: {inside:?}"
    );
}
