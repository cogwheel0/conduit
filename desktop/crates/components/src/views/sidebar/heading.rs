//! The list's headings.

use super::*;

/// A list heading (SPEC "Section Heading", drawn by R1's
/// [`heading_face`]): Pinned, Folders, a date, an area, Hermes's groups.
/// `open` for one that closes (its leading chevron turned `turn`, 0 … 1;
/// a click and ← → close and open it), `None` for one that never does (no
/// chevron); `count` after the label; `state` for a heading the keyboard
/// stops on, drawn as its selection while it stands there. VoiceOver hears
/// a level-2 heading, open or closed. Trailing actions are the caller's
/// children.
pub fn heading_row(
    id: &str,
    label: &SharedString,
    open: Option<bool>,
    turn: f32,
    count: Option<SharedString>,
    state: Option<RowState>,
    t: &ConduitTheme,
) -> Stateful<Div> {
    let face = heading_face(label.clone(), open.map(|_| turn), count, t);
    heading_row_of(face, id, label, open, state, t)
}

/// [`heading_row`] around a `face` of the caller's; `label` is what VoiceOver hears.
pub fn heading_row_of(
    face: Div,
    id: &str,
    label: &SharedString,
    open: Option<bool>,
    state: Option<RowState>,
    t: &ConduitTheme,
) -> Stateful<Div> {
    let r = t.roles;
    let selected = state.is_some_and(|s| s.selected);
    let key = state.is_some_and(|s| s.selected && s.keyboard);
    face.id(ElementId::Name(format!("section-{id}").into()))
        .role(Role::Heading)
        .aria_level(2)
        .aria_label(label.clone())
        .when_some(state, |d, s| {
            d.aria_selected(spoken_selection(s.selected, s.keyboard))
        })
        .when_some(open, |d, o| {
            d.aria_expanded(o)
                .cursor_pointer()
                .when(!selected, |d| d.hover(|s| s.bg(r.hover)))
                .active(|s| s.bg(r.pressed))
        })
        .sidebar_selection(selected, key, t)
}
