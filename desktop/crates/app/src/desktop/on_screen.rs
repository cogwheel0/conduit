//! What the user can see now: the one answer to whether a chat is seen, for
//! the core's decision on an alert and for the alerts a seen chat holds back.

use gpui_kit::App;

use super::Desktop;
use crate::AppState;
use crate::shell::notify::OnScreen;

/// What a test says is in front, as no test's window is for macOS.
#[cfg(test)]
#[derive(Clone, Copy, Default)]
pub(crate) struct Front {
    pub app_active: bool,
    pub main_key: bool,
    pub quick_ask_key: bool,
}

#[cfg(test)]
impl gpui_kit::Global for Front {}

pub fn on_screen(cx: &mut App) -> OnScreen {
    let mut out = OnScreen::default();
    let Some(state) = cx.try_global::<AppState>() else {
        return out;
    };
    if cx.try_global::<Desktop>().is_some_and(|d| d.e2e_background) {
        return out;
    }
    let navigation = state.stores.navigation.clone();
    // Not closed to the menu bar, minimized or covered: ordered out a moment
    // after its chat is left, the window can still be the key one.
    let main_shown = (state.main_view.as_ref())
        .is_some_and(|m| m.read(cx).chat_pane.read(cx).window_on_screen());
    // Quick Ask draws no banners.
    let setup = (state.setup_window.clone()).filter(|(w, _)| cx.windows().contains(w));
    let main = state.main_view.clone();
    out.banner_seen = main_shown || setup.is_some();
    #[cfg(all(target_os = "macos", not(test)))]
    {
        use crate::shell::macos::{app_is_active, is_key, ns_window};
        out.app_active = app_is_active();
        out.main_key = out.app_active
            && main_shown
            && super::main_ready(cx)
            && super::main_ns_window(cx).is_some_and(|w| is_key(&w));
        if let Some((handle, _)) = cx.try_global::<Desktop>().and_then(|d| d.quick_ask.clone()) {
            out.quick_ask_key = handle
                .update(cx, |_, window, _| {
                    ns_window(window).is_some_and(|w| is_key(&w))
                })
                .unwrap_or(false);
        }
    }
    #[cfg(test)]
    if let Some(front) = cx.try_global::<Front>().copied() {
        out.app_active = front.app_active;
        out.main_key = front.app_active && main_shown && front.main_key;
        out.quick_ask_key = front.app_active && front.quick_ask_key;
    }
    #[cfg(target_os = "macos")]
    if let Some((_, view)) = cx.try_global::<Desktop>().and_then(|d| d.quick_ask.clone()) {
        out.quick_ask_chat = view.read(cx).shown_chat_id(cx);
    }
    out.main_chat = main_chat(navigation.read(cx));
    out.main_channel = match navigation.read(cx).selected_item() {
        Some(crate::stores::navigation::AreaItem::Channel(id)) => Some(id.clone()),
        _ => None,
    };
    out.card_chat = match (setup, main) {
        // Its banners would be beside the card, whichever window is the key one.
        (Some((_, setup)), _) if out.app_active => setup.read(cx).card_chat(cx),
        (None, Some(main)) if out.main_key => main.read(cx).approvals.read(cx).card_chat(cx),
        _ => None,
    };
    out
}

/// The chat the main window's chat pane shows, for [`on_screen`]: a stored
/// chat, or a Hermes session's chat.
fn main_chat(navigation: &crate::stores::navigation::NavigationStore) -> Option<String> {
    navigation.selection().chat_id()
}

#[cfg(test)]
mod tests {
    use gpui_kit::{AppContext as _, TestAppContext};

    use super::*;
    use crate::stores::navigation::NavigationStore;

    /// A Hermes session's chat in the main window is in front of the user:
    /// its answers notify no more than a stored chat's do.
    #[gpui_kit::test]
    fn a_hermes_chat_in_the_main_window_counts_as_on_screen(cx: &mut TestAppContext) {
        let navigation = cx.new(|_| NavigationStore::new());
        navigation.update(cx, |n, cx| n.open("local:hermes_s1", cx));
        let screen = OnScreen {
            main_key: true,
            main_chat: navigation.read_with(cx, |n, _| main_chat(n)),
            ..OnScreen::default()
        };
        assert!(screen.shows("local:hermes_s1"));
        navigation.update(cx, |n, cx| n.open("c1", cx));
        let screen = OnScreen {
            main_key: true,
            main_chat: navigation.read_with(cx, |n, _| main_chat(n)),
            ..OnScreen::default()
        };
        assert!(screen.shows("c1") && !screen.shows("local:hermes_s1"));
    }
}
