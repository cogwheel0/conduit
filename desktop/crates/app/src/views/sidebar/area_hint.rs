use std::rc::Rc;

use conduit_components::views::kit::Button;
use gpui_kit::{App, ElementId};

use crate::l10n::{ActiveL10n as _, L10n};
use crate::stores::Stores;
use crate::stores::navigation::Area;
use crate::views::hermes_sign_in;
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
        (_, AreaHint::SignedOut) => l.hermes_error_gateway_sign_in(),
        (_, AreaHint::Failed) => l.desktop_action_failed(),
        (_, AreaHint::ArchivedFailed) => l.hermes_archived_load_error(),
        (_, AreaHint::BotsFailed) => l.hermes_bots_load_error(),
        (_, AreaHint::RoomsFailed) => l.hermes_rooms_load_error(),
        (_, AreaHint::ProjectsTooOld) => l.hermes_projects_too_old(),
    }
}

/// What helps against `hint`: Try Again, as the phone's archived row has it, or
/// signing in again.
pub(super) fn area_hint_button(area: Area, hint: AreaHint, stores: &Stores, cx: &App) -> Button {
    let id = ElementId::Name(format!("retry-{}", area.id()).into());
    if hint == AreaHint::SignedOut {
        return hermes_sign_in::button(id, stores, cx).ghost();
    }
    let stores = stores.clone();
    Button::new(id, cx.l10n().desktop_try_again())
        .ghost()
        .on_click(Rc::new(move |_, _, cx| {
            stores.try_area_again(area, hint, cx)
        }))
}
