//! What the account may use, by its capabilities.

use conduit_protocol::Capabilities;

use crate::stores::navigation::{Area, WorkspaceSection};

/// The areas `capabilities` lets the account use, in the sidebar's order.
pub fn visible_areas(capabilities: &Capabilities) -> Vec<Area> {
    Area::ALL
        .into_iter()
        .filter(|area| match area {
            Area::Chats => !capabilities.hermes_only,
            Area::Hermes => capabilities.hermes,
            Area::Notes => capabilities.notes,
            Area::Artifacts => capabilities.artifacts,
            Area::Terminal => capabilities.terminal,
            Area::Channels => capabilities.channels,
            Area::Workspace => capabilities.workspace,
            Area::Calendar => capabilities.calendar,
            // As the phone offers them: with Settings' Advanced on.
            Area::Automations => capabilities.scheduled_tasks,
        })
        .collect()
}

/// `areas` in the Go menu's order, by which ⌘1… go: the sidebar's of 0.2.0,
/// and after those the areas that came later, so that no number moves.
pub fn go_order(mut areas: Vec<Area>) -> Vec<Area> {
    areas.sort_by_key(|area| *area == Area::Artifacts);
    areas
}

/// The workspace sections the account may manage, in the workspace's order.
pub fn workspace_sections(capabilities: &Capabilities) -> Vec<WorkspaceSection> {
    WorkspaceSection::ALL
        .into_iter()
        .filter(|section| match section {
            WorkspaceSection::Models => capabilities.workspace_models,
            WorkspaceSection::Knowledge => capabilities.workspace_knowledge,
            WorkspaceSection::Prompts => capabilities.workspace_prompts,
            WorkspaceSection::Tools => capabilities.workspace_tools,
            WorkspaceSection::Skills => capabilities.workspace_skills,
        })
        .collect()
}
