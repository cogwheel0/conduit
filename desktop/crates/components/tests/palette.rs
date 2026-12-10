//! The ⌘K palette at SPEC's sizes ("Palette (⌘K)"): 560 wide, a 48 pt
//! input with its Esc key-cap, rows 34 tall, a command's shortcut as
//! key-caps, and no hint bar.

use conduit_components::assets::IconName;
use conduit_components::theme::{ConduitTheme, Density, DesignPrefs, install};
use conduit_components::views::focus::KeyboardAccess;
use conduit_components::views::palette::{CommandPalette, PaletteItem, PaletteSection};
use gpui_kit::TestAppContext;

fn setup(cx: &mut TestAppContext, density: Density) {
    cx.update(|cx| {
        gpui_kit::init(cx);
        let prefs = DesignPrefs {
            density,
            ..DesignPrefs::default()
        };
        install(
            ConduitTheme::new("conduit", false, prefs, gpui_kit::black()),
            cx,
        );
        cx.set_global(conduit_components::Strings::default());
        cx.set_global(KeyboardAccess { all_controls: true });
    });
}

#[gpui_kit::test]
fn the_palette_is_specs_size(cx: &mut TestAppContext) {
    for density in [Density::Standard, Density::Comfortable] {
        setup(cx, density);
        let sections = vec![
            PaletteSection {
                label: "Chats".into(),
                items: vec![
                    PaletteItem::new("chat-1", IconName::MessageSquare, "Why tides lag the moon")
                        .trailing("Pinned"),
                ],
            },
            PaletteSection {
                label: "Commands".into(),
                items: vec![
                    PaletteItem::new("cmd-new", IconName::SquarePen, "New Chat").keys("⌘N"),
                ],
            },
        ];
        let (_view, vcx) =
            cx.add_window_view(move |window, cx| CommandPalette::new("tide", sections, window, cx));
        vcx.run_until_parked();
        let size = |vcx: &mut gpui_kit::VisualTestContext, s: &'static str| {
            vcx.debug_bounds(s)
                .unwrap_or_else(|| panic!("{s} was not drawn"))
                .size
        };
        assert_eq!(
            f32::from(size(vcx, "command-palette").width),
            560.,
            "{density:?} width"
        );
        assert_eq!(
            f32::from(size(vcx, "palette-input").height),
            48.,
            "{density:?} input"
        );
        assert_eq!(
            f32::from(size(vcx, "palette-cmd-new").height),
            34.,
            "{density:?} row"
        );
        assert!(vcx.debug_bounds("palette-footer").is_none(), "no hint bar");
        assert!(
            vcx.debug_bounds("palette-esc").is_some(),
            "Esc's key-cap in the field"
        );
        assert!(
            vcx.debug_bounds("palette-keys-cmd-new").is_some(),
            "the command's shortcut as key-caps"
        );
    }
}
