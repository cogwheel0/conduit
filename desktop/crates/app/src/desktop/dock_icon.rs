//! No Dock icon while "Close to the Menu Bar" keeps an item in the menu bar.
//!
//! macOS also opens the item's menu over another app's full-screen window
//! only for an app without one: for any other, the menu comes up on the
//! desktop behind that window. What goes with the icon: the app's menus at the
//! top (they stay installed, for what AppKit sends through them), and its
//! place in ⌘Tab.

use gpui_kit::{ActivationPolicy, App, Application, WindowingRequest};

use super::{Desktop, closes_to_menu_bar};
use crate::shell::macos;

/// Only with an item that is there: it is the way back in.
fn hidden(close_to_menu_bar: bool, item_installed: bool) -> bool {
    close_to_menu_bar && item_installed
}

/// Starts without the icon where the saved setting asks for it; the start then
/// makes the item, and [`sync`] brings the icon back if it could not.
pub fn starts(app: Application, close_to_menu_bar: bool) -> Application {
    if close_to_menu_bar {
        app.with_windowing(WindowingRequest::Headless)
    } else {
        app
    }
}

/// Follows the setting and the item. The window in front stays there: as the
/// icon goes, macOS brings another app forward within milliseconds, unless the
/// window is shown at once; and it shows the menus of an app whose icon is back
/// only once that app comes forward.
pub(super) fn sync(cx: &mut App) {
    let installed = cx
        .try_global::<Desktop>()
        .is_some_and(|d| d.platform.tray.is_some());
    let hide = hidden(closes_to_menu_bar(cx), installed);
    if macos::has_dock_icon().is_none_or(|has| has != hide) {
        return;
    }
    log::info!("dock icon: {}", if hide { "hidden" } else { "shown" });
    let front = macos::app_is_active().then(macos::key_window).flatten();
    cx.set_activation_policy(if hide {
        ActivationPolicy::Accessory
    } else {
        ActivationPolicy::Regular
    });
    let Some(front) = front else {
        return;
    };
    // After this update: AppKit calls back into GPUI.
    cx.spawn(async move |cx| {
        if !hide {
            macos::bring_dock_forward();
            cx.background_executor()
                .timer(std::time::Duration::from_millis(100))
                .await;
            // Else someone went to another app or window meanwhile.
            if !macos::dock_is_in_front() {
                return;
            }
        }
        macos::show(&front, true);
    })
    .detach();
}

#[cfg(test)]
mod tests {
    #[test]
    fn the_icon_goes_only_with_the_setting_and_an_item_that_is_there() {
        for (setting, item, hidden) in [
            (true, true, true),
            // The item could not be made: the icon is the way in.
            (true, false, false),
            // The item is a voice call's.
            (false, true, false),
            (false, false, false),
        ] {
            assert_eq!(super::hidden(setting, item), hidden, "{setting} {item}");
        }
    }
}
