//! The Settings window's own controls off the Mac (SPEC "Settings window"):
//! Windows' caption buttons at the page header's end, GNOME's window
//! controls where the desktop's layout puts them, in place of the OS's
//! title bar. The Mac keeps its traffic lights.

use std::rc::Rc;

use conduit_components::chrome::{
    ButtonLayout, ChromeStyle, ClientFrame, Rooms, WindowButton, WindowControls,
};
use conduit_components::views::settings::WindowChrome;
use gpui_kit::{AnyElement, App, Decorations, IntoElement, Window};

use crate::l10n::ActiveL10n as _;

/// The Settings window's options: off the Mac it draws its own controls in
/// its headers, as the main window does (no OS title bar; GNOME's frame is
/// the app's).
pub fn options(title: &str, bounds: gpui_kit::Bounds<gpui_kit::Pixels>) -> gpui_kit::WindowOptions {
    let mut options = conduit_components::window::window_options(title, bounds, true, true);
    if ChromeStyle::native() == Some(ChromeStyle::Gnome) {
        options.window_decorations = Some(gpui_kit::WindowDecorations::Client);
    }
    options
}

/// The window's controls and the rooms its headers leave them; none on the
/// Mac.
pub fn of(window: &Window, cx: &App) -> Option<WindowChrome> {
    let style = ChromeStyle::native()?;
    let offered = window.window_controls();
    let buttons = match style {
        ChromeStyle::Windows => ButtonLayout::windows(),
        ChromeStyle::Gnome => cx
            .button_layout()
            .map(|l| ButtonLayout::from_gpui(l, offered.minimize, offered.maximize))
            .unwrap_or_else(ButtonLayout::gnome),
    };
    let decorated = style == ChromeStyle::Windows
        || matches!(window.window_decorations(), Decorations::Client { .. });
    let labels = crate::views::main_window::control_labels(style, cx.l10n());
    let maximized = window.is_maximized();
    let controls = |b: &[WindowButton]| {
        (decorated && !b.is_empty()).then(|| {
            WindowControls::new(style, b.to_vec(), maximized, labels.clone())
                // As ⌘W / Ctrl+W: the window's own close path.
                .on_close(Some(Rc::new(|_, window, cx| {
                    window.dispatch_action(Box::new(crate::actions::CloseWindow), cx)
                })))
                .into_any_element()
        })
    };
    Some(WindowChrome {
        style,
        start: controls(&buttons.start),
        end: controls(&buttons.end),
        rooms: Rooms::window(style, &buttons, decorated),
    })
}

/// Settings is closing (its close button, Ctrl+W / ⌘W or the OS's): a
/// shortcut being recorded ends, so keys go back to the app, and the view
/// held for the window is let go.
pub fn closing(cx: &mut App) {
    let settings = cx.global::<crate::AppState>().settings.clone();
    settings.update(cx, |s, cx| s.stop_recording(cx));
    cx.global_mut::<crate::AppState>().settings_window = None;
}

/// [`closing`] when `w` is the Settings window.
pub fn closing_window(w: gpui_kit::AnyWindowHandle, cx: &mut App) {
    let settings = cx
        .try_global::<crate::AppState>()
        .and_then(|s| s.settings_window.as_ref());
    if settings.is_some_and(|(h, _)| *h == w) {
        closing(cx);
    }
}

/// The window's frame off the Mac (GNOME's shadow, rounded corners and
/// resize edges under client-side decorations); the content alone on the
/// Mac.
pub fn framed(content: impl IntoElement, window: &Window) -> AnyElement {
    match ChromeStyle::native() {
        Some(style) => ClientFrame::new(
            style,
            window.window_decorations(),
            window.is_maximized(),
            window.is_window_active(),
            content,
        )
        .into_any_element(),
        None => content.into_any_element(),
    }
}

#[cfg(test)]
mod tests {
    use gpui_kit::TestAppContext;

    use crate::AppState;
    use crate::keymap::ShortcutAction;
    use crate::stores::Stores;
    use crate::stores::rpc::fake::FakeDaemon;

    /// Closing Settings by its own close button (or Ctrl+W, the same path)
    /// while a shortcut is being recorded ends the recording and lets the
    /// window go, as the OS's close does: keys aren't eaten after it.
    #[gpui_kit::test]
    fn closing_settings_stops_recording_and_lets_it_go(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        cx.update(|cx| {
            crate::views::test_globals(cx);
            let scratch = crate::temp_dir_kept_for_test();
            let stores = Stores::for_test(daemon.rpc(), &scratch, cx);
            crate::install_state_for_test(stores, cx);
            crate::open_settings(None, cx);
        });
        cx.run_until_parked();
        let (handle, settings) = cx.update(|cx| {
            let state = cx.global::<AppState>();
            let (handle, _) = state.settings_window.clone().expect("Settings opened");
            (handle, state.settings.clone())
        });
        settings.update(cx, |s, cx| s.record_for(Some(ShortcutAction::NewChat), cx));
        cx.update(|cx| crate::close_window(handle, cx));
        cx.run_until_parked();
        cx.update(|cx| {
            assert!(
                cx.global::<AppState>().settings_window.is_none(),
                "the closed Settings window is still held"
            );
            assert!(
                cx.global::<AppState>()
                    .settings
                    .read(cx)
                    .recording
                    .is_none(),
                "the shortcut recording outlived the window"
            );
        });
    }
}
