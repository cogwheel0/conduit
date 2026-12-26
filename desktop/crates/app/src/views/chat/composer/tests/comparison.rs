//! The line that says which of the compared models alone use a switch.

use std::sync::{Arc, Mutex};

use super::*;
use conduit_protocol::{ComparisonFeaturesDto, ComparisonQuery, ModelList, ModelSummary, methods};

fn model(id: &str, name: &str) -> ModelSummary {
    serde_json::from_value(serde_json::json!({"id": id, "name": name})).unwrap()
}

/// The line follows the models chosen and the window's switches, asks once for
/// each choice, with a new chat's own settings, and goes with the comparison.
#[gpui_kit::test]
fn the_models_that_search_or_draw_alone_are_named(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    let asked: Arc<Mutex<Vec<ComparisonQuery>>> = Arc::default();
    daemon.on::<methods::ComposerComparison>({
        let asked = asked.clone();
        move |query| {
            let query: ComparisonQuery = serde_json::from_value(query.clone()).unwrap();
            let only = |ids: &[&str]| -> Vec<String> {
                query
                    .models
                    .iter()
                    .filter(|m| ids.contains(&m.as_str()))
                    .cloned()
                    .collect()
            };
            let answer = ComparisonFeaturesDto {
                web_search: only(&["k", "heron"]),
                images: only(&["owl"]),
            };
            asked.lock().unwrap().push(query);
            Ok(serde_json::to_value(answer).unwrap())
        }
    });
    let (view, cx, _) = composer_on(daemon.clone(), cx);
    daemon.returns::<methods::ModelsList>(ModelList {
        models: vec![
            model("k", "Kestrel"),
            model("owl", "Owl"),
            model("heron", "Heron"),
        ],
        selected_id: Some("k".into()),
        ..Default::default()
    });
    let offered = ComposerOptions {
        web_search: true,
        image_generation: true,
        ..Default::default()
    };
    daemon.returns::<methods::ComposerOptions>(offered.clone());
    let store = view.read_with(cx, |c, _| c.composer.clone());
    store.update(cx, |s, cx| {
        s.switch_new_chat(None, false, false, "", cx);
        s.refresh_models(cx)
    });
    cx.run_until_parked();
    set_options(&view, offered, cx);
    let said = |cx: &mut gpui_kit::VisualTestContext| {
        cx.run_until_parked();
        view.read_with(cx, |c, cx| {
            super::super::comparison::words(c.composer.read(cx), cx.l10n())
        })
    };
    let shown = |cx: &mut gpui_kit::VisualTestContext| {
        cx.update(|window, cx| window.draw(cx).clear(cx));
        cx.debug_bounds("composer-comparison").is_some()
    };

    store.update(cx, |s, cx| {
        s.draft_params = serde_json::json!({"function_calling": "native"});
        s.toggle_compare_with(model("owl", "Owl"), cx);
    });
    assert!(said(cx).is_empty(), "no switch is on");
    assert!(asked.lock().unwrap().is_empty());
    assert!(!shown(cx));

    store.update(cx, |s, cx| s.toggle_web_search(cx));
    assert_eq!(said(cx), ["Only Kestrel searches the web."]);
    assert!(shown(cx));
    assert_eq!(
        asked.lock().unwrap().as_slice(),
        [ComparisonQuery {
            models: vec!["k".into(), "owl".into()],
            chat_params: Some(serde_json::json!({"function_calling": "native"})),
            ..Default::default()
        }]
    );

    store.update(cx, |s, cx| s.toggle_image_generation(cx));
    assert_eq!(
        said(cx),
        ["Only Kestrel searches the web.", "Only Owl makes pictures."]
    );
    assert_eq!(asked.lock().unwrap().len(), 1, "asked again for a switch");

    store.update(cx, |s, cx| {
        s.toggle_compare_with(model("heron", "Heron"), cx)
    });
    assert_eq!(said(cx)[0], "Only Kestrel and Heron search the web.");

    store.update(cx, |s, cx| s.clear_compare(cx));
    assert!(said(cx).is_empty());
    assert!(!shown(cx));
}
