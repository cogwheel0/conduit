use super::*;

/// An item deleted is gone at the press with its page, over a list read meanwhile too,
/// and back in its place, named in a notice, where that is refused.
#[gpui_kit::test]
fn an_item_deleted_is_gone_at_once(cx: &mut gpui_kit::TestAppContext) {
    use crate::views::sheet::bench::bench;
    const PROMPTS: WorkspaceSection = WorkspaceSection::Prompts;
    let (daemon, stores, vcx) = bench(cx);
    let list = |ids: &[&str]| {
        let items: Vec<_> = (ids.iter())
            .map(|id| serde_json::json!({"kind": "prompts", "id": id, "name": format!("The {id}")}))
            .collect();
        serde_json::json!({"kind": "prompts", "items": items, "total": ids.len()})
    };
    let both = list(&["tides", "winds"]);
    daemon.on::<methods::WorkspaceList>(move |_| Ok(both.clone()));
    daemon.once::<methods::WorkspaceDelete>(Err(conduit_daemon::RpcError::internal("no")));
    let pane = vcx.update(|window, cx| {
        let stores = stores.clone();
        cx.new(|cx| WorkspacePane::new(stores, PROMPTS, window, cx))
    });
    pane.update(vcx, |p, cx| p.load(PROMPTS, false, cx));
    vcx.run_until_parked();
    let shown = |vcx: &mut gpui_kit::VisualTestContext| {
        pane.update(vcx, |p, _| {
            let list = p.list(PROMPTS);
            let ids: Vec<_> = list.items.iter().map(|i| i.id.clone()).collect();
            (ids.join(" "), list.total)
        })
    };
    assert_eq!(shown(vcx), ("tides winds".into(), 2));

    let held = daemon.hold::<methods::WorkspaceDelete>();
    pane.update(vcx, |p, cx| {
        p.selected.insert(PROMPTS, "tides".into());
        p.delete(PROMPTS, "tides".into(), cx);
        p.delete(PROMPTS, "tides".into(), cx);
        assert!(p.selected.is_empty());
        p.load(PROMPTS, false, cx);
    });
    vcx.run_until_parked();
    assert_eq!(shown(vcx), ("winds".into(), 1));
    assert_eq!(daemon.calls::<methods::WorkspaceDelete>().len(), 1);
    drop(held);
    vcx.run_until_parked();
    assert_eq!(shown(vcx), ("tides winds".into(), 2), "refused");
    let said = stores
        .toasts
        .read_with(vcx, |t, _| t.toasts[0].message.clone());
    assert!(said.contains("The tides"), "{said}");

    // Another search meanwhile: that list is read again, and not added to.
    daemon.once::<methods::WorkspaceDelete>(Err(conduit_daemon::RpcError::internal("no")));
    let held = daemon.hold::<methods::WorkspaceDelete>();
    pane.update(vcx, |p, cx| p.delete(PROMPTS, "tides".into(), cx));
    let found = list(&["winds"]);
    daemon.on::<methods::WorkspaceList>(move |_| Ok(found.clone()));
    pane.update(vcx, |p, cx| {
        p.list(PROMPTS).query = "winds".into();
        p.load(PROMPTS, false, cx);
    });
    vcx.run_until_parked();
    let reads = daemon.calls::<methods::WorkspaceList>().len();
    drop(held);
    vcx.run_until_parked();
    assert_eq!(shown(vcx), ("winds".into(), 1));
    assert_eq!(daemon.calls::<methods::WorkspaceList>().len(), reads + 1);
}
