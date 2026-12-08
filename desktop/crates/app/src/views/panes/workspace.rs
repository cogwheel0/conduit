//! A workspace section's pane: the section's list and an editor beside it
//! ([`crate::views::workspace::WorkspacePane`]), made once and kept, so a
//! section's search, selection and unsaved edits survive a visit to a
//! chat. The sidebar has one Workspace row: the toolbar's switcher goes
//! between the sections, as Open WebUI's workspace tabs do.

use std::rc::Rc;

use conduit_components::views::kit::{Segment, Segmented};
use gpui_kit::{AnyElement, App, AppContext as _, Context, Entity, IntoElement as _, Window};

use crate::l10n::ActiveL10n as _;
use crate::stores::Stores;
use crate::stores::areas::workspace_sections;
use crate::stores::navigation::{AreaItem, WorkspaceSection};
use crate::views::sidebar::workspace_label;
use crate::views::workspace::WorkspacePane;

/// The toolbar's section switcher: the sections the account may manage,
/// `section` chosen. None with one section (its title says it).
pub fn switcher(stores: &Stores, section: WorkspaceSection, cx: &App) -> Option<AnyElement> {
    let sections = workspace_sections(&stores.session.read(cx).capabilities());
    if sections.len() < 2 {
        return None;
    }
    let l = cx.l10n();
    let chosen = sections.iter().position(|s| *s == section).unwrap_or(0);
    let segments = sections
        .iter()
        .map(|s| Segment::new(workspace_label(*s, l)))
        .collect();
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
