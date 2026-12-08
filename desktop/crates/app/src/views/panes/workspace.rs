//! A workspace section's pane: the section's list and an editor beside it
//! ([`crate::views::workspace::WorkspacePane`]), made once and kept, so a
//! section's search, selection and unsaved edits survive a visit to a
//! chat. The sidebar has one Workspace row: the toolbar's switcher goes
//! between the sections, as Open WebUI's workspace tabs do.

use std::rc::Rc;

use conduit_components::ActiveConduitTheme as _;
use conduit_components::views::kit::{Segment, Segmented};
use conduit_components::window::TRAFFIC_LIGHTS_WIDTH;
use gpui_kit::component::native_menu::NativeMenu;
use gpui_kit::{
    AnyElement, App, AppContext as _, Context, Entity, FontWeight, IntoElement as _, TextRun,
    Window, px,
};

use crate::l10n::ActiveL10n as _;
use crate::stores::Stores;
use crate::stores::areas::workspace_sections;
use crate::stores::navigation::{AreaItem, WorkspaceSection};
use crate::views::sidebar::workspace_label;
use crate::views::workspace::WorkspacePane;

/// The switcher's pop-up menu: shows section `0`.
#[derive(Clone, Debug, PartialEq, gpui_kit::Action)]
#[action(namespace = conduit_workspace, no_json)]
pub struct ShowWorkspaceSection(pub WorkspaceSection);

/// The pop-up's choice, handled app-wide: a native menu sends it from
/// wherever focus is, often nowhere in the main window (the sidebar's rows
/// take none), where the window's own handlers are never reached.
pub fn register(cx: &mut App) {
    cx.on_action(|a: &ShowWorkspaceSection, cx| {
        let Some(navigation) = cx
            .try_global::<crate::AppState>()
            .map(|s| s.stores.navigation.clone())
        else {
            return;
        };
        let item = AreaItem::Workspace(a.0);
        navigation.update(cx, |n, cx| n.open_item(item, cx));
    });
}

/// How far the toolbar's centred title keeps from each end of the
/// toolbar: past the leading controls (the traffic lights and the sidebar
/// toggle while the sidebar hides; on GNOME, `leading_end`, where its
/// toggle ends after window buttons on the leading side), and past the
/// window buttons at the trailing end (`trailing_room`: Windows' and
/// GNOME's).
pub fn centre_inset(leading_end: f32, trailing_room: f32) -> f32 {
    (TRAFFIC_LIGHTS_WIDTH + 48.)
        .max(leading_end + 10.)
        .max(trailing_room + 10.)
}

/// Whether segments with labels `widths` wide fit in `room`: the segmented
/// control's 12-pt sides per segment, its 2-pt gaps and 2-pt inset.
pub fn segments_fit(room: f32, widths: &[f32]) -> bool {
    let n = widths.len() as f32;
    let needed = widths.iter().sum::<f32>() + n * 24. + (n - 1.).max(0.) * 2. + 4.;
    needed <= room
}

/// A label's width as the segmented control draws it (its chosen
/// segment's medium weight, the widest).
fn label_width(text: &str, window: &Window, cx: &App) -> f32 {
    let mut font = window.text_style().font();
    font.weight = FontWeight::MEDIUM;
    let run = TextRun {
        len: text.len(),
        font,
        color: gpui_kit::black(),
        background_color: None,
        underline: None,
        strikethrough: None,
    };
    let size = px(cx.conduit().metrics.control - 0.5);
    f32::from(
        window
            .text_system()
            .shape_line(text.to_string().into(), size, &[run], None)
            .width,
    )
}

/// The toolbar's section switcher: the sections the account may manage,
/// `section` chosen; a segmented control when they all fit in `room`, else
/// the same choice as a pop-up button. None with one section (its title
/// says it).
pub fn switcher(
    stores: &Stores,
    section: WorkspaceSection,
    room: f32,
    window: &mut Window,
    cx: &mut App,
) -> Option<AnyElement> {
    let sections = workspace_sections(&stores.session.read(cx).capabilities());
    if sections.len() < 2 {
        return None;
    }
    let l = cx.l10n().clone();
    let labels: Vec<String> = sections.iter().map(|s| workspace_label(*s, &l)).collect();
    let widths: Vec<f32> = labels.iter().map(|t| label_width(t, window, cx)).collect();
    if !segments_fit(room, &widths) {
        let shown = workspace_label(section, &l);
        let build = Rc::new(move || {
            sections.iter().fold(NativeMenu::new(), |menu, s| {
                menu.menu_with_check(
                    workspace_label(*s, &l),
                    *s == section,
                    Box::new(ShowWorkspaceSection(*s)),
                )
            })
        });
        let title = cx.l10n().workspace_title();
        return Some(
            crate::views::settings::controls::popup_menu(
                "workspace-sections",
                &title,
                &shown,
                false,
                build,
                window,
                cx,
            )
            .into_any_element(),
        );
    }
    let chosen = sections.iter().position(|s| *s == section).unwrap_or(0);
    let segments = labels.into_iter().map(Segment::new).collect();
    let navigation = stores.navigation.clone();
    let pick = Rc::new(move |i: usize, _: &mut Window, cx: &mut App| {
        if let Some(s) = sections.get(i).copied() {
            navigation.update(cx, |n, cx| n.open_item(AreaItem::Workspace(s), cx));
        }
    });
    Some(
        Segmented::new("workspace-sections", l.workspace_title(), segments, chosen)
            .on_select(pick)
            .into_any_element(),
    )
}

/// The workspace pane, showing `section` (made the first time).
pub fn pane<V: 'static>(
    slot: &mut Option<Entity<WorkspacePane>>,
    stores: &Stores,
    section: WorkspaceSection,
    window: &mut Window,
    cx: &mut Context<V>,
) -> Entity<WorkspacePane> {
    match slot {
        Some(pane) => {
            pane.update(cx, |p, cx| p.show(section, window, cx));
            pane.clone()
        }
        None => {
            let stores = stores.clone();
            let pane = cx.new(|cx| WorkspacePane::new(stores, section, window, cx));
            *slot = Some(pane.clone());
            pane
        }
    }
}

#[cfg(test)]
mod tests {
    use conduit_components::chrome::layout::{
        ButtonLayout, CAPTION_BUTTON_WIDTH, CHROME_EDGE, GNOME_CONTROL_STEP,
    };
    use conduit_components::chrome::{ChromeStyle, Rooms};

    use super::*;

    /// The switcher at the main window's minimum width (720 pt) with the
    /// sidebar shown (260 pt), and in a roomy window, on each OS: the
    /// window buttons' room comes off the centre. Labels about as wide as
    /// English's.
    #[test]
    fn the_segments_show_only_where_they_fit_beside_the_window_buttons() {
        let mac = 0.;
        let windows = Rooms::of(ChromeStyle::Windows, &ButtonLayout::windows(), true, true).end;
        let gnome = Rooms::of(ChromeStyle::Gnome, &ButtonLayout::gnome(), true, true).end;
        assert_eq!(windows, 3. * CAPTION_BUTTON_WIDTH);
        assert!(gnome >= CHROME_EDGE + GNOME_CONTROL_STEP);
        let two = [44., 52.];
        let five = [44., 66., 52., 36., 36.];
        let room = |content: f32, trailing: f32| content - 2. * centre_inset(0., trailing);
        let narrow = 720. - 260.;
        for (os, trailing) in [("mac", mac), ("windows", windows), ("gnome", gnome)] {
            assert!(
                !segments_fit(room(narrow, trailing), &five),
                "{os}: five segments at the minimum width"
            );
            assert!(
                segments_fit(room(1280. - 260., trailing), &five),
                "{os}: five segments in a roomy window"
            );
        }
        // Two fit at the minimum on each OS.
        for trailing in [mac, windows, gnome] {
            assert!(segments_fit(room(narrow, trailing), &two));
        }
        // GNOME with the sidebar hidden and three window buttons leading:
        // the toggle (in its 34-pt capsule) ends past the lights' inset,
        // and the centre keeps clear of it.
        let leading = ButtonLayout::parse("close,minimize,maximize:");
        let rooms = Rooms::of(ChromeStyle::Gnome, &leading, false, true);
        let toggle_end = rooms.start + 8. + 34.;
        assert!(toggle_end + 10. > TRAFFIC_LIGHTS_WIDTH + 48.);
        assert_eq!(centre_inset(toggle_end, rooms.end), toggle_end + 10.);
        // The title keeps clear of Windows' buttons, not only the lights.
        assert_eq!(centre_inset(0., mac), TRAFFIC_LIGHTS_WIDTH + 48.);
        assert_eq!(centre_inset(0., windows), windows + 10.);
    }
}
