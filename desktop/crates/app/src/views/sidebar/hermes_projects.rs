//! Hermes's conversations by project: each project's heading, what opens and
//! closes it, and the line for a Hermes that is too old for it.

use conduit_components::views::primitives::heading_face_led;
use conduit_components::views::sidebar::heading_row_of;
use gpui_kit::{AnyElement, ElementId, Role};

use super::*;
use crate::stores::sections::project_key;
use crate::views::calendar::format::parse_color;
use crate::views::sidebar_model::HermesProjectHead;

impl SidebarView {
    /// Group by Project, where the gateway's list can be grouped.
    pub(super) fn hermes_projects_filter(&self, cx: &App) -> Option<(HermesFilter, bool)> {
        let hermes = self.stores.areas.read(cx).hermes.as_ref()?;
        let settings = self.stores.app_settings.read(cx).settings();
        hermes
            .can_group_by_project
            .then_some((HermesFilter::Projects, settings.hermes_group_by_project))
    }

    /// Opens or closes project `id` (`None`: No Project), for the connection in use.
    pub fn toggle_hermes_project(&mut self, id: Option<&str>, cx: &mut Context<Self>) {
        let Some(connection) = self.hermes_connection_id(cx) else {
            return;
        };
        self.stores.sections.update(cx, |s, cx| {
            let closed = s
                .closed_projects(&connection)
                .is_some_and(|c| c.contains(&project_key(id)));
            s.set_project_closed(&connection, id, !closed, cx)
        });
    }

    /// Opens the project that holds `session`, where that is known already
    /// (else [`Self::follow_hermes_place`] does). `false` where the list isn't by project.
    pub(super) fn open_hermes_project_of(&mut self, session: &str, cx: &mut Context<Self>) -> bool {
        let navigation = self.stores.navigation.read(cx);
        let is_open = matches!(
            navigation.selected_item(),
            Some(AreaItem::HermesSession(id)) if id == session
        );
        // Opened again, it is looked for again, where its place isn't known just now.
        // Another's row can be wanted over it, to be renamed.
        if is_open {
            self.hermes_opened_for = None;
        }
        let areas = self.stores.areas.read(cx);
        let Some(projects) = areas.hermes.as_ref().and_then(|h| h.projects.as_ref()) else {
            return false;
        };
        let holds = projects
            .iter()
            .find(|p| p.session_ids.iter().any(|id| id == session))
            .map(|p| p.id.clone());
        if let (Some(id), Some(connection)) = (holds, self.hermes_connection_id(cx)) {
            self.stores.sections.update(cx, |s, cx| {
                s.set_project_closed(&connection, id.as_deref(), false, cx)
            });
            if is_open {
                self.hermes_opened_for = Some((session.to_string(), id));
            }
        }
        true
    }

    /// The open session's project opens as Hermes says where it is, or moves it: once,
    /// so that it can be closed over it. A pinned or archived one has its row elsewhere.
    pub(super) fn follow_hermes_place(&mut self, cx: &mut Context<Self>) {
        let navigation = self.stores.navigation.read(cx);
        let Some(AreaItem::HermesSession(id)) = navigation.selected_item().cloned() else {
            return;
        };
        let areas = self.stores.areas.read(cx);
        let listed = areas
            .hermes_session(&id)
            .is_some_and(|s| !s.pinned && !s.archived);
        let place = areas
            .hermes
            .iter()
            .flat_map(|h| h.projects.iter().flatten())
            .find(|p| p.session_ids.contains(&id))
            .map(|p| (id.clone(), p.id.clone()));
        if listed && place.is_some() && place != self.hermes_opened_for {
            self.open_hermes_project_of(&id, cx);
        }
    }

    /// Whether a conversation of project `id` has its unread dot.
    pub(super) fn hermes_project_unread(&self, id: Option<&str>, cx: &App) -> bool {
        let Some(hermes) = &self.stores.areas.read(cx).hermes else {
            return false;
        };
        let projects = hermes.projects.iter().flatten();
        let ids: Vec<&String> = projects
            .filter(|p| p.id.as_deref() == id)
            .flat_map(|p| &p.session_ids)
            .collect();
        hermes
            .sessions
            .iter()
            .any(|s| ids.contains(&&s.id) && self.hermes_shows_unread(s, cx))
    }

    /// A project's heading: its colour, its name and how many conversations it
    /// has; closed, a dot while one of them is unread.
    pub(super) fn hermes_project(
        &mut self,
        project: &HermesProjectHead,
        t: &ConduitTheme,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> AnyElement {
        let l = cx.l10n().clone();
        let name: SharedString = match &project.id {
            Some(_) => project.name.clone().into(),
            None => l.hermes_no_project().into(),
        };
        let unread = !project.expanded && self.hermes_project_unread(project.id.as_deref(), cx);
        let spoken: SharedString = if unread {
            format!("{name}, {}", l.desktop_unread()).into()
        } else {
            name.clone()
        };
        let id = format!("hermes-project-{}", project_key(project.id.as_deref()));
        let turn = heading_turn(
            &ElementId::Name(format!("turn-{id}").into()),
            project.expanded,
            window,
            cx,
        );
        // With a colour on one of them, every name leaves room for the dot.
        let hermes = self.stores.areas.read(cx).hermes.as_ref();
        let dots = hermes.and_then(|h| h.projects.as_ref()).is_some_and(|all| {
            all.iter()
                .any(|p| parse_color(p.color.as_deref()).is_some())
        });
        let color = parse_color(project.color.as_deref());
        let dot = dots.then(|| {
            div()
                .flex_none()
                .size(px(8.))
                .rounded_full()
                .when_some(color, |d, color| d.bg(color))
                .into_any_element()
        });
        let count = SharedString::from(project.count.to_string());
        let face = heading_face_led(dot, name, Some(turn), Some(count), t);
        let row = KeyRow::HermesProject(project.id.clone());
        let state = Some(self.row_state(&row, ""));
        heading_row_of(face, &id, &spoken, Some(project.expanded), state, t)
            .when(unread, |d| {
                d.child(
                    div()
                        .flex_none()
                        .size(px(7.))
                        .rounded_full()
                        .bg(t.roles.primary),
                )
            })
            .when(self.is_cursor(&row), |d| d.aria_active_descendant())
            .on_click(cx.listener(move |this, _: &ClickEvent, _, cx| {
                this.cursor = Some(row.clone());
                if let KeyRow::HermesProject(id) = &row {
                    this.toggle_hermes_project(id.as_deref(), cx);
                }
            }))
            .into_any_element()
    }
}

/// That Hermes has to be updated to group by project, over two lines.
pub(super) fn too_old_row(l: &L10n, t: &ConduitTheme) -> AnyElement {
    let text = l.hermes_projects_too_old();
    div()
        .id("hermes-projects-too-old")
        .role(Role::Status)
        .aria_label(SharedString::from(text.clone()))
        .h(px(t.metrics.row_height * 2. + 1.))
        .pl(px(ROW_CONTENT_INSET + ROW_STATUS_GUTTER))
        .pr(px(ROW_CONTENT_INSET))
        .flex()
        .items_center()
        .text_size(px(t.metrics.small))
        .text_color(t.roles.sidebar_text_subtle)
        .child(div().flex_1().min_w_0().line_clamp(2).child(text))
        .into_any_element()
}
