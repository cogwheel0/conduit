//! What Hermes's filter menu offers, and what its items set.

use super::*;

impl SidebarView {
    /// What Hermes's filter menu offers and ticks, in its order. Show
    /// Archived is kept per connection: offered once the one in use is
    /// known.
    pub fn hermes_filters(&self, cx: &App) -> Vec<(HermesFilter, bool)> {
        let archived = self
            .hermes_connection_id(cx)
            .is_some()
            .then(|| (HermesFilter::Archived, self.hermes_archived(cx)));
        let runs = (
            HermesFilter::ScheduledRuns,
            self.stores
                .app_settings
                .read(cx)
                .settings()
                .hermes_show_scheduled_sessions,
        );
        let projects = self.hermes_projects_filter(cx);
        archived.into_iter().chain([runs]).chain(projects).collect()
    }

    /// A filter menu item: Show Archived for this connection's list; Show
    /// Scheduled Runs as Settings › Hermes Agent sets it.
    pub fn set_hermes_filter(&mut self, filter: HermesFilter, on: bool, cx: &mut Context<Self>) {
        match filter {
            HermesFilter::Archived => {
                if let Some(id) = self.hermes_connection_id(cx) {
                    self.stores
                        .sections
                        .update(cx, |s, cx| s.set_hermes_archived(&id, on, cx));
                }
            }
            HermesFilter::ScheduledRuns => {
                crate::views::settings::hermes::set_show_scheduled_runs(&self.stores, on, cx)
            }
            HermesFilter::Projects => {
                crate::views::settings::hermes::set_group_by_project(&self.stores, on, cx)
            }
        }
    }
}
