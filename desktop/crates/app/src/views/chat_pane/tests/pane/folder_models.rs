//! New Chat in Folder, for a folder that saved two models to compare.

use super::outside_text::keep_drafts;
use super::*;

/// The second model taken away stays away while its words wait in the box, also
/// where the folder has other models by then. With no words, the folder's new
/// chat starts with both again.
#[gpui_kit::test]
fn a_second_model_taken_away_stays_away_with_the_words(cx: &mut TestAppContext) {
    let (daemon, stores, pane, vcx) = bench(cx);
    let _kept = keep_drafts(&daemon);
    let model = |id: &str| -> conduit_protocol::ModelSummary {
        serde_json::from_value(serde_json::json!({"id": id, "name": id})).unwrap()
    };
    daemon.returns::<methods::ModelsList>(conduit_protocol::ModelList {
        models: ["k", "owl", "heron"].map(model).into(),
        selected_id: Some("k".into()),
        ..Default::default()
    });
    let saved = |first: &str, second: &str| {
        let found = serde_json::json!({
            "folderId": "f1", "modelIds": [first, second], "compare": true,
        });
        daemon.returns::<methods::FoldersDraftModel>(serde_json::from_value(found).unwrap());
    };
    let go = |to: Option<&str>, vcx: &mut VisualTestContext| {
        stores.navigation.update(vcx, |n, cx| match to {
            Some(id) => n.open(id, cx),
            None => n.new_chat_in_folder("f1".into(), cx),
        });
        vcx.run_until_parked();
    };
    let shown = |vcx: &mut VisualTestContext| {
        pane.read_with(vcx, |p, cx| {
            let beside = &p.composer_store.read(cx).compare_with;
            let ids: Vec<_> = beside.iter().map(|m| m.id.clone()).collect();
            (p.composer.read(cx).text(cx), ids)
        })
    };
    let (words, none) = ("words typed here".to_string(), Vec::<String>::new());

    saved("k", "owl");
    go(Some("c1"), vcx);
    go(None, vcx);
    assert_eq!(shown(vcx), (String::new(), vec!["owl".into()]));
    pane.update_in(vcx, |p, window, cx| {
        p.composer
            .update(cx, |c, cx| c.set_text(&words, window, cx));
    });
    wait_past_saves(vcx);
    saved("owl", "heron");
    go(Some("c1"), vcx);
    go(None, vcx);
    assert_eq!(shown(vcx), (words.clone(), vec!["heron".into()]));

    pane.update(vcx, |p, cx| {
        p.composer_store
            .update(cx, |c, cx| c.remove_compare_with("heron", cx));
    });
    for (first, second) in [("owl", "heron"), ("k", "owl")] {
        saved(first, second);
        go(Some("c1"), vcx);
        go(None, vcx);
        assert_eq!(shown(vcx), (words.clone(), none.clone()));
    }

    pane.update_in(vcx, |p, window, cx| {
        p.composer.update(cx, |c, cx| c.set_text("", window, cx));
    });
    wait_past_saves(vcx);
    go(Some("c1"), vcx);
    go(None, vcx);
    assert_eq!(shown(vcx), (String::new(), vec!["owl".into()]));
}
