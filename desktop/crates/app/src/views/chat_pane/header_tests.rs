//! The chat header: what it shows and where.

use super::{
    HeaderItem, HeaderState, PairSecond, header_items, picker_left, title_block_label,
    transcript_top_inset,
};

/// The transcript's content clears what floats over it: the header
/// (less the first row's own 4 pt of room) with Find closed, the Find
/// bar's bottom (52 + 40 = 92 at Standard) with it open.
#[test]
fn the_transcript_clears_the_find_bars_bottom() {
    assert_eq!(transcript_top_inset(52., false), 48.);
    assert_eq!(transcript_top_inset(52., true), 92.);
    assert_eq!(transcript_top_inset(56., true), 96.);
}

/// The model picker hangs from the title block where the pane has room,
/// and moves in to stay inside it where it has not (a 420 pt pane
/// beside the side pane, the sidebar hidden).
#[test]
fn the_model_picker_stays_inside_the_chat_pane() {
    assert_eq!(picker_left(126., 1000., 320.), 126.);
    assert_eq!(picker_left(126., 420., 320.), 420. - 320. - 8.);
    // Narrower than the picker: from the pane's leading edge.
    assert_eq!(picker_left(54., 240., 320.), 8.);
    // Not laid out yet: as hung.
    assert_eq!(picker_left(54., 0., 320.), 54.);
}

/// At the narrowest pane (444) on each platform's chrome, both
/// densities: Computer, then the side pane, fold into More where the
/// header has no room for them; Live Updates and the pair never do;
/// what stays fits beside the title block at its least.
#[test]
fn a_narrow_chat_header_folds_computer_then_the_side_pane_into_more() {
    use conduit_components::chrome::{ButtonLayout, ChromeStyle, Rooms};
    use conduit_components::theme::{Density, Metrics};
    use conduit_components::views::shell::header;
    let busy = HeaderState {
        live_down: true,
        computer: true,
        side_pane: true,
        ..plain()
    };
    let rooms =
        |style: ChromeStyle, buttons: &ButtonLayout| Rooms::of(style, buttons, true, true).end;
    for (platform, end) in [
        ("Mac", header::EDGE),
        (
            "Windows",
            header::EDGE + rooms(ChromeStyle::Windows, &ButtonLayout::windows()),
        ),
        (
            "GNOME",
            header::EDGE + rooms(ChromeStyle::Gnome, &ButtonLayout::gnome()),
        ),
    ] {
        for density in [Density::Standard, Density::Comfortable] {
            let m = Metrics::for_density(density);
            let plan = super::fold_header(header_items(&busy), 444., header::EDGE, end, &m);
            let what = format!("{platform} {density:?}");
            // Fold order, and never the warning or the pair.
            let order = [HeaderItem::Computer, HeaderItem::SidePane];
            assert_eq!(plan.folded, order[..plan.folded.len()].to_vec(), "{what}");
            // More offers what folded, as the buttons read, in that order.
            let l10n = crate::l10n::L10n::new("en");
            let entries: Vec<String> = super::folded_entries(&plan.folded, false, &l10n)
                .into_iter()
                .map(|(label, _)| label)
                .collect();
            let labels = [l10n.computer_title(), l10n.desktop_menu_show_side_pane()];
            assert_eq!(entries, labels[..plan.folded.len()].to_vec(), "{what}");
            assert!(plan.shown.contains(&HeaderItem::LiveConnection), "{what}");
            assert!(
                plan.shown.contains(&HeaderItem::Pair(PairSecond::More)),
                "{what}"
            );
            assert!(!plan.add_more, "{what}: the pair has More");
            // What stays fits beside the title at its least.
            let room = 444.
                - header::EDGE
                - end
                - (m.glass_button + header::TITLE_GAP)
                - header::TITLE_MIN
                - header::TITLE_GAP;
            let widths: Vec<f32> = plan
                .shown
                .iter()
                .map(|i| match i {
                    HeaderItem::Pair(_) => 2. * m.glass_button - 4.,
                    _ => m.glass_button,
                })
                .collect();
            let used =
                widths.iter().sum::<f32>() + header::TRAILING_GAP * (widths.len() - 1) as f32;
            assert!(used <= room + 0.5, "{what}: {used} in {room}");
        }
    }
    // Windows' caption buttons leave no room: both fold there.
    let m = Metrics::for_density(Density::Standard);
    let windows = header::EDGE + rooms(ChromeStyle::Windows, &ButtonLayout::windows());
    let plan = super::fold_header(header_items(&busy), 444., header::EDGE, windows, &m);
    assert_eq!(
        plan.folded,
        vec![HeaderItem::Computer, HeaderItem::SidePane]
    );
    // The same header wide again: nothing stays folded.
    let plan = super::fold_header(header_items(&busy), 1000., header::EDGE, windows, &m);
    assert!(plan.folded.is_empty());
    // A temporary chat's header has no More: folding adds one.
    let temporary = HeaderState {
        temporary: true,
        ..busy
    };
    let plan = super::fold_header(header_items(&temporary), 444., header::EDGE, windows, &m);
    assert!(plan.add_more && !plan.folded.is_empty());
}

/// More's menu comes from the sidebar's row when the chat (or Hermes
/// session) has one; without one (opened by id before the list is read,
/// after a failed or reset read, another user's chat), the header shows
/// its own menu of its folded controls and the chat's commands, so no
/// action vanishes.
#[test]
fn more_falls_back_to_the_headers_own_menu_without_a_sidebar_row() {
    use super::{MoreMenu, more_menu_route};
    assert_eq!(more_menu_route(false, true), MoreMenu::Sidebar);
    assert_eq!(more_menu_route(true, true), MoreMenu::Hermes);
    assert_eq!(more_menu_route(false, false), MoreMenu::Own);
    assert_eq!(more_menu_route(true, false), MoreMenu::Own);
}

/// A read-only chat's title block says so, as its model line shows.
#[test]
fn the_title_block_names_a_read_only_chat_as_such() {
    assert_eq!(
        title_block_label("Trip plan", "Model: Kestrel 8B", Some("Read-only")),
        "Trip plan, Read-only, Model: Kestrel 8B"
    );
    assert_eq!(
        title_block_label("Trip plan", "Model: Kestrel 8B", None),
        "Trip plan, Model: Kestrel 8B"
    );
}

fn plain() -> HeaderState {
    HeaderState {
        chat_open: true,
        temporary: false,
        saves: true,
        read_only: false,
        exports: false,
        live_down: false,
        computer: false,
        side_pane: false,
        switch: true,
    }
}

/// The header's trailing edge (`v3-chat-light`): the glass pair, New
/// Chat and More, in every state but another user's chat (no menu to
/// offer: New Chat alone). Nothing the old toolbar had is lost: Save
/// Chat takes More's place in a temporary chat (as on the phone); a new
/// chat's More holds Temporary Chat; Live Updates, Computer and the side
/// pane come before the pair while they apply.
#[test]
fn every_chat_state_keeps_its_header_actions() {
    assert_eq!(
        header_items(&plain()),
        vec![HeaderItem::Pair(PairSecond::More)]
    );
    let temporary = HeaderState {
        temporary: true,
        ..plain()
    };
    assert_eq!(
        header_items(&temporary),
        vec![HeaderItem::Pair(PairSecond::SaveChat)]
    );
    let only_temporary = HeaderState {
        saves: false,
        ..temporary
    };
    assert_eq!(header_items(&only_temporary), vec![HeaderItem::NewChat]);
    let new_chat = HeaderState {
        chat_open: false,
        ..plain()
    };
    let no_switch = HeaderState {
        switch: false,
        ..new_chat
    };
    assert_eq!(header_items(&no_switch), vec![HeaderItem::NewChat]);
    let new_chat = HeaderState {
        switch: true,
        ..no_switch
    };
    assert_eq!(
        header_items(&new_chat),
        vec![HeaderItem::Pair(PairSecond::NewChatMenu)]
    );
    // Another user's chat with nothing to export: New Chat alone.
    let shared = HeaderState {
        read_only: true,
        ..plain()
    };
    assert_eq!(header_items(&shared), vec![HeaderItem::NewChat]);
    // Another user's chat the core lets this account export: More, for
    // Export alone (never its Computer).
    let exportable = HeaderState {
        read_only: true,
        exports: true,
        computer: true,
        ..plain()
    };
    assert_eq!(
        header_items(&exportable),
        vec![HeaderItem::Pair(PairSecond::More)]
    );
    let busy = HeaderState {
        live_down: true,
        computer: true,
        side_pane: true,
        ..plain()
    };
    assert_eq!(
        header_items(&busy),
        vec![
            HeaderItem::LiveConnection,
            HeaderItem::Computer,
            HeaderItem::SidePane,
            HeaderItem::Pair(PairSecond::More),
        ]
    );
    // Computer is an open chat's own: never in a new or shared one.
    for state in [
        HeaderState {
            computer: true,
            ..new_chat
        },
        HeaderState {
            computer: true,
            ..shared
        },
    ] {
        assert!(!header_items(&state).contains(&HeaderItem::Computer));
    }
}
