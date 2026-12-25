use crate::l10n::L10n;
use crate::stores::navigation::Area;
use crate::views::sidebar_model::AreaHint;

/// What an area says instead of rows.
pub(super) fn area_hint_text(area: Area, hint: AreaHint, l: &L10n) -> String {
    match (area, hint) {
        (_, AreaHint::Loading) => l.loading_short(),
        (Area::Notes, AreaHint::Empty) => l.no_notes_yet(),
        (Area::Channels, AreaHint::Empty) => l.channel_empty_state(),
        (Area::Hermes, AreaHint::Empty) => l.hermes_no_conversations_message(),
        (_, AreaHint::Empty) => l.terminal_no_servers_configured(),
        (Area::Notes, AreaHint::Failed) => l.failed_to_load_notes(),
        (Area::Channels, AreaHint::Failed) => l.channel_load_error(),
        (Area::Hermes, AreaHint::Failed) => l.desktop_hermes_sessions_failed(),
        (_, AreaHint::Failed) => l.desktop_action_failed(),
        (_, AreaHint::ArchivedFailed) => l.hermes_archived_load_error(),
        (_, AreaHint::BotsFailed) => l.hermes_bots_load_error(),
        (_, AreaHint::RoomsFailed) => l.hermes_rooms_load_error(),
    }
}
