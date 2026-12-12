//! The notes list in the accessibility tree.

use conduit_protocol::{NoteList, NoteSection, NoteSummary};
use gpui_kit::VisualTestContext;
use serde_json::Value;

use super::*;
use crate::stores::navigation::Area;

/// The window's accessibility tree, drawn with accessibility on: each
/// node's role and label, with its children's ids.
fn tree(vcx: &mut VisualTestContext) -> (String, Value) {
    vcx.update(|window, _| {
        window.simulate_a11y_activation();
        window.refresh();
    });
    vcx.run_until_parked();
    let json = vcx
        .update(|window, _| window.debug_a11y_tree_json())
        .expect("no tree: accessibility is off");
    let tree: Value = serde_json::from_str(&json).unwrap();
    (
        tree["root"].as_str().unwrap().to_string(),
        tree["nodes"].clone(),
    )
}

fn role(node: &Value) -> &str {
    node["aria"]["role"].as_str().unwrap_or("")
}

fn label(node: &Value) -> &str {
    node["aria"]["label"].as_str().unwrap_or("")
}

/// Every node under `id`, depth first.
fn under<'a>(nodes: &'a Value, id: &str) -> Vec<&'a Value> {
    let mut out = vec![];
    let mut next: Vec<String> = vec![id.to_string()];
    while let Some(id) = next.pop() {
        let node = &nodes[&id];
        if let Some(children) = node["children"].as_array() {
            for c in children.iter().filter_map(|c| c.as_str()) {
                out.push(&nodes[c]);
                next.push(c.to_string());
            }
        }
    }
    out
}

fn summary(id: &str, title: &str) -> NoteSummary {
    NoteSummary {
        id: id.into(),
        title: title.into(),
        updated_at_ms: 1,
        pinned: false,
        preview: String::new(),
        conflict_copy: false,
        section: NoteSection::Today,
        can_edit: true,
        access_unverified: false,
        can_share: false,
        owner: None,
    }
}

/// A search that finds nothing says so to VoiceOver: "No Notes Found" and
/// its hint are a Status, not text only drawn.
#[gpui_kit::test]
fn a_search_that_finds_nothing_is_a_status(cx: &mut gpui_kit::TestAppContext) {
    let (_daemon, stores, area, vcx) = bench::open(cx);
    stores
        .areas
        .update(vcx, |a, cx| a.set_wanted(&[Area::Notes], cx));
    vcx.run_until_parked();
    let list = area.read_with(vcx, |a, _| a.list.clone());
    list.update(vcx, |l, cx| l.set_query("zzqq".into(), cx));
    vcx.run_until_parked();
    let (root, nodes) = tree(vcx);
    let statuses: Vec<&str> = under(&nodes, &root)
        .into_iter()
        .filter(|n| role(n) == "Status")
        .map(label)
        .collect();
    assert!(
        statuses.contains(&"No Notes Found, Try fewer or different words."),
        "{statuses:?}"
    );
}

/// The list holds only its notes and their headings: the search field
/// above it is not one of its items.
#[gpui_kit::test]
fn the_notes_list_holds_only_its_notes(cx: &mut gpui_kit::TestAppContext) {
    let (daemon, stores, area, vcx) = bench::open(cx);
    daemon.returns::<methods::NotesList>(NoteList {
        notes: vec![summary("n1", "Trail log"), summary("n2", "Seed swap")],
    });
    stores
        .areas
        .update(vcx, |a, cx| a.set_wanted(&[Area::Notes], cx));
    vcx.run_until_parked();
    let _ = area;
    let (root, nodes) = tree(vcx);
    let all = under(&nodes, &root);
    let (id, _) = nodes
        .as_object()
        .unwrap()
        .iter()
        .find(|(_, n)| role(n) == "ListBox" && label(n) == "All Notes")
        .expect("no notes list");
    let inside: Vec<String> = under(&nodes, id)
        .into_iter()
        .map(|n| format!("{} {}", role(n), label(n)))
        .collect();
    assert!(
        inside
            .iter()
            .any(|n| n.starts_with("ListBoxOption Trail log")),
        "{inside:?}"
    );
    assert!(
        inside
            .iter()
            .all(|n| n.starts_with("ListBoxOption") || n.starts_with("Heading")),
        "{inside:?}"
    );
    assert!(
        all.iter()
            .any(|n| role(n) == "TextInput" && label(n) == "Search Notes"),
        "the search field is gone"
    );
}

/// How many times "No Notes Found" has been announced.
fn heard_none_found(vcx: &mut VisualTestContext) -> usize {
    vcx.update(|window, _| window.refresh());
    vcx.run_until_parked();
    vcx.update(|_, cx| conduit_components::announce::AnnouncementLog::texts(cx))
        .iter()
        .filter(|t| t.starts_with("No Notes Found"))
        .count()
}

/// "No Notes Found" is said once per search that answers with nothing,
/// when its answer comes: a second such search in a row is heard too,
/// nothing is said while one is still out (typing), a search that finds
/// notes says nothing, and neither does clearing the field.
#[gpui_kit::test]
fn each_search_that_finds_nothing_is_heard_once_when_it_answers(cx: &mut gpui_kit::TestAppContext) {
    let (daemon, stores, area, vcx) = bench::open(cx);
    daemon.on::<methods::NotesList>(|p| {
        let found = p["query"].as_str().is_some_and(|q| q.contains("trail"));
        Ok(serde_json::to_value(NoteList {
            notes: if found {
                vec![summary("n1", "Trail log")]
            } else {
                vec![]
            },
        })
        .unwrap())
    });
    vcx.update(|_, cx| conduit_components::announce::AnnouncementLog::install(cx));
    stores
        .areas
        .update(vcx, |a, cx| a.set_wanted(&[Area::Notes], cx));
    vcx.run_until_parked();
    let list = area.read_with(vcx, |a, _| a.list.clone());
    let search = |q: &str, vcx: &mut VisualTestContext| {
        list.update(vcx, |l, cx| l.set_query(q.into(), cx));
    };
    let answer = |vcx: &mut VisualTestContext| {
        vcx.executor()
            .advance_clock(std::time::Duration::from_millis(200));
        vcx.run_until_parked();
    };

    search("zz", vcx);
    assert_eq!(heard_none_found(vcx), 0, "said before the search answered");
    answer(vcx);
    assert_eq!(heard_none_found(vcx), 1);
    // Typed on: nothing while it is out, then the second answer is heard.
    search("zzq", vcx);
    assert_eq!(heard_none_found(vcx), 1, "said while typing");
    answer(vcx);
    assert_eq!(
        heard_none_found(vcx),
        2,
        "a second search with no match went unheard"
    );
    // Typed on again with no frame between the key and the answer (the
    // list itself need not redraw while a search is out).
    search("zzqq", vcx);
    answer(vcx);
    assert_eq!(
        heard_none_found(vcx),
        3,
        "a third search with no match went unheard"
    );
    // A key, a frame, then Backspace to the text already answered, before
    // either answer: quiet until the search now out answers, then once.
    search("zzqqx", vcx);
    assert_eq!(heard_none_found(vcx), 3, "said while typing");
    search("zzqq", vcx);
    assert_eq!(
        heard_none_found(vcx),
        3,
        "said again after Backspace, before the answer"
    );
    answer(vcx);
    assert_eq!(
        heard_none_found(vcx),
        4,
        "the answer after Backspace went unheard or was said twice"
    );
    // The notes read again (a sync) while the search shows nothing: the
    // same answer again is not news.
    stores.areas.update(vcx, |a, cx| a.refresh(Area::Notes, cx));
    answer(vcx);
    assert_eq!(
        heard_none_found(vcx),
        4,
        "said again when the notes were re-read"
    );
    // A search that finds a note, then clearing the field: quiet.
    search("trail", vcx);
    answer(vcx);
    search("", vcx);
    answer(vcx);
    assert_eq!(heard_none_found(vcx), 4);
}
