//! The footer's notice about a file goes with that file's chip alone.

use super::*;

/// Review (4880887179): another file leaving keeps the notice about this
/// one, which goes when this one does.
#[gpui_kit::test]
fn a_files_notice_goes_with_its_own_chip_only(cx: &mut TestAppContext) {
    let (_daemon, _stores, view, vcx, _temp) = bench(cx);
    let store = view.read_with(vcx, |v, _| v.composer_store.clone());
    store.update(vcx, |_, cx| {
        cx.emit(ComposerEvent::DirectFileRefused {
            id: 2,
            name: "scan.png".into(),
            reason: "imagesTooLarge".into(),
            limit: None,
        })
    });
    let shown = |vcx: &mut VisualTestContext| view.read_with(vcx, |v, _| v.notice.clone());
    assert!(shown(vcx).is_some());
    store.update(vcx, |_, cx| cx.emit(ComposerEvent::FileGone { id: 1 }));
    assert!(shown(vcx).is_some(), "gone with another file");
    store.update(vcx, |_, cx| cx.emit(ComposerEvent::FileGone { id: 2 }));
    assert_eq!(shown(vcx), None, "stayed after its file went");
}
