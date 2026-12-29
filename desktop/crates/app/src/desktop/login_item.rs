//! Open at Login: what macOS says of the app's login item, asked and changed
//! beside the main thread.

use gpui_kit::App;

#[cfg(target_os = "macos")]
use super::{Desktop, shell};
use crate::AppState;
#[cfg(target_os = "macos")]
use crate::stores::shell::LoginState;

/// Asks `status` off the main thread: macOS answers one app at a time, and
/// can take most of a minute.
#[cfg(target_os = "macos")]
pub(super) fn check_login_item(
    status: impl FnOnce() -> crate::shell::login_item::LoginItemStatus + Send + 'static,
    cx: &mut App,
) {
    // A change on its way says how it ends.
    if shell(cx).is_none_or(|s| s.read(cx).login_wanted.is_some()) {
        return;
    }
    let answer = cx.background_executor().spawn(async move { status() });
    let check = cx.spawn(async move |cx| {
        let login = login_state(answer.await);
        cx.update(|cx| {
            let Some(shell) = shell(cx) else {
                return;
            };
            let error = shell.read(cx).login_error.clone();
            shell.update(cx, |s, cx| s.set_login(login, error, cx));
        });
    });
    cx.global_mut::<Desktop>().platform.login_check = Some(check);
}

#[cfg(target_os = "macos")]
fn login_state(status: crate::shell::login_item::LoginItemStatus) -> LoginState {
    use crate::shell::login_item::LoginItemStatus as L;
    match status {
        L::Enabled => LoginState::On,
        L::RequiresApproval => LoginState::NeedsApproval,
        L::NotFound => LoginState::NotFound,
        L::NotRegistered => LoginState::Off,
    }
}

/// Open at login on or off: `SMAppService.mainApp`, then what the system
/// says. The choice is kept in the prefs too.
pub fn set_launch_at_login(enabled: bool, cx: &mut App) {
    if let Some(state) = cx.try_global::<AppState>() {
        let settings = state.settings.clone();
        settings.update(cx, |s, cx| {
            s.set_desktop(|d| d.launch_at_login = enabled, cx)
        });
    }
    #[cfg(target_os = "macos")]
    {
        use crate::shell::login_item;
        log::info!(
            "login item: {} ({})",
            if enabled { "register" } else { "unregister" },
            login_item::describe()
        );
        change_login_item(enabled, login_item::change, cx);
    }
}

/// Has `change` made off the main thread, as [`check_login_item`] asks. One at
/// a time: switched again meanwhile, the last position is what it ends with.
#[cfg(target_os = "macos")]
fn change_login_item(
    enabled: bool,
    change: impl Fn(bool) -> (crate::shell::login_item::LoginItemStatus, Option<String>)
    + Send
    + Sync
    + 'static,
    cx: &mut App,
) {
    let Some(shell) = shell(cx) else {
        return;
    };
    // An answer from before the change says nothing about it.
    cx.global_mut::<Desktop>().platform.login_check = None;
    let under_way = shell.read(cx).login_wanted.is_some();
    shell.update(cx, |s, cx| s.set_login_wanted(Some(enabled), cx));
    if under_way {
        return;
    }
    let change = std::sync::Arc::new(change);
    cx.spawn(async move |cx| {
        let mut asked = enabled;
        loop {
            let change = change.clone();
            let answer = cx
                .background_executor()
                .spawn(async move { change(asked) })
                .await;
            let wanted = shell.update(cx, |s, cx| {
                let wanted = s.login_wanted.filter(|wanted| *wanted != asked);
                if wanted.is_none() {
                    s.set_login_wanted(None, cx);
                    s.set_login(login_state(answer.0), answer.1, cx);
                }
                wanted
            });
            match wanted {
                Some(wanted) => asked = wanted,
                None => break,
            }
        }
    })
    .detach();
}

/// System Settings › General › Login Items.
pub fn open_login_items_settings() {
    #[cfg(target_os = "macos")]
    crate::shell::login_item::open_settings();
}

#[cfg(all(test, target_os = "macos"))]
mod tests;
