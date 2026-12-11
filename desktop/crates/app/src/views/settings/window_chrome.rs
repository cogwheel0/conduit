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
