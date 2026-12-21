//! A footer row's ring in a key list (moved whole from `sidebar.rs`).

use super::*;

struct Footer {
    key: bool,
}

impl Render for Footer {
    fn render(&mut self, _: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        let t = cx.conduit().clone();
        div().size_full().child(footer_button(
            "footer-under-test",
            "Archived".into(),
            Some(false),
            Some("3".into()),
            true,
            self.key,
            &t,
        ))
    }
}

/// A footer row ("Load more", "Archived") the arrows stand on rings
/// while the list has the keyboard, as every other row: the wash alone
/// no longer tells a key list from one without focus.
#[gpui_kit::test]
fn a_selected_footer_row_rings_in_a_key_list(cx: &mut TestAppContext) {
    cx.update(|cx| {
        cx.set_global(ConduitTheme::new(
            "conduit",
            false,
            conduit_components::theme::DesignPrefs::default(),
            gpui_kit::blue(),
        ))
    });
    for key in [true, false] {
        let (_, vcx) = cx.add_window_view(move |_, _| Footer { key });
        vcx.run_until_parked();
        assert_eq!(
            vcx.debug_bounds("key-selection").is_some(),
            key,
            "key {key}"
        );
    }
}
