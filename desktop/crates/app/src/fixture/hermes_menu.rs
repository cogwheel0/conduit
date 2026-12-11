//! The Hermes fixture's Conversations menu, open: with a session unread
//! (Mark All as Read offered) and with none (greyed). AppKit's own list of
//! the menu's items says which, so a greyed item is checked as it shows.

use std::path::Path;
use std::sync::mpsc;
use std::time::{Duration, Instant};

use gpui_kit::{AnyWindowHandle, AsyncApp};

use crate::capture::drive;
use crate::capture::grab::{self, Frame};
use crate::l10n::ActiveL10n as _;

/// Opens the menu, writes it to `out` (over the window), and answers with
/// its items as AppKit lists them (`(disabled)` on a greyed one); none
/// when it did not open.
pub(crate) async fn conversations_menu(
    handle: AnyWindowHandle,
    out: &Path,
    cx: &mut AsyncApp,
) -> Option<Vec<String>> {
    let window = crate::capture::window_rect(handle, cx)?;
    let (tx, rx) = mpsc::channel::<bool>();
    let file = out.to_path_buf();
    std::thread::spawn(move || {
        let deadline = Instant::now() + Duration::from_secs(4);
        while Instant::now() < deadline {
            std::thread::sleep(Duration::from_millis(100));
            if let Some(menu) = grab::open_menus().first().copied() {
                // Past the menu's fade-in.
                std::thread::sleep(Duration::from_millis(350));
                let menu = grab::open_menus().first().copied().unwrap_or(menu);
                let rect = grab::inset(grab::union(window, menu.bounds), 12.);
                let shot = Frame::of_rect(rect, true).is_some_and(|f| f.write_png(&file).is_ok());
                grab::request_menu_close();
                let _ = tx.send(shot);
                return;
            }
        }
        let _ = tx.send(false);
    });
    grab::install_menu_watch();
    grab::arm_menu_closer(Duration::from_secs(6));
    // The heading's own button, clicked as a pointer would: the menu drops
    // from where it is.
    drive::activate(handle, cx);
    let nodes = drive::nodes(handle, cx).await;
    let filter = cx.update(|cx| cx.l10n().desktop_hermes_list_filter());
    let at = drive::find(&nodes, "Button", |label| label == filter).and_then(|n| n.center())?;
    drive::click(handle, at, cx).await;
    for _ in 0..300 {
        if let Ok(shot) = rx.try_recv() {
            cx.background_executor()
                .timer(Duration::from_millis(400))
                .await;
            return shot.then(grab::take_menu_items);
        }
        cx.background_executor()
            .timer(Duration::from_millis(20))
            .await;
    }
    None
}

/// The Conversations heading's menu, light, with a session unread and
/// then with every one read: Mark All as Read offered, then greyed.
pub(crate) async fn hermes_menus(
    handle: gpui_kit::AnyWindowHandle,
    stores: &crate::stores::Stores,
    shots: &std::path::Path,
    side: &str,
    cx: &mut AsyncApp,
) -> bool {
    let mut passed = true;
    for unread in [true, false] {
        if !unread {
            stores.areas.update(cx, |a, cx| {
                let mut read = a.hermes.clone().unwrap_or_default();
                for s in read.sessions.iter_mut().chain(read.archived.iter_mut()) {
                    s.unread = Some(false);
                }
                a.adopt_hermes(read, cx);
            });
            cx.background_executor()
                .timer(Duration::from_millis(300))
                .await;
        }
        let which = if unread { "unread" } else { "read" };
        let out = shots.join(format!("fixture-hermes-{side}-menu-{which}-light.png"));
        let items = conversations_menu(handle, &out, cx).await;
        let offered = items.as_ref().and_then(|items| {
            items
                .iter()
                .find(|i| i.starts_with("Mark All as Read"))
                .map(|i| !i.contains("(disabled)"))
        });
        let ok = offered == Some(unread);
        println!(
            "FIXTURE {} hermes menu {which}: {items:?}",
            if ok { "ok" } else { "FAILED" }
        );
        passed &= ok;
    }
    passed
}
