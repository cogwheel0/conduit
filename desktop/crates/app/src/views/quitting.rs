//! Quit, as the menu, its key and the palette ask for it.

use std::rc::Rc;

use gpui_kit::App;

use super::{sheet, workspace};

/// Asks once about all that was typed and isn't saved: in a sheet, the workspace, a message
/// being edited, Settings and the Admin Panel. Settings' sheets and the saves before a quit
/// come next, then the Admin Panel by its rule. Once the panel has closed, Quit starts over,
/// so what changed meanwhile (a sheet opened, a note typed) is asked about and saved too; it
/// can't come back to the panel, which is gone. A No to any later question keeps the app,
/// without the panel.
pub fn quit(cx: &mut App) {
    quit_to(false, Rc::new(|cx: &mut App| cx.quit()), cx);
}

/// [`quit`], with `done` for the app's own quit. `told` to discard what isn't saved, it asks
/// nothing more about that.
pub(crate) fn quit_to(told: bool, done: Rc<dyn Fn(&mut App)>, cx: &mut App) {
    if crate::admin_asking(cx) {
        crate::shell::sheet::beep(cx);
        return;
    }
    // A sheet that can't go now says so itself, and asks where nothing else is lost.
    if !told && !sheet::holds_still(cx) && workspace::kept::beside_a_sheet(None, cx) {
        return workspace::kept::quit_with(cx, move |cx| quit_to(true, done, cx));
    }
    let then = Rc::new(move |cx: &mut App| {
        let again = done.clone();
        let panel = crate::close_admin(
            told,
            move |cx| cx.defer(move |cx| quit_to(told, again, cx)),
            cx,
        );
        let done = done.clone();
        match (panel, told) {
            (true, _) => {}
            (false, true) => done(cx),
            (false, false) => workspace::kept::quit_with(cx, move |cx| done(cx)),
        }
    });
    if told {
        sheet::quit_discarding(cx, then);
    } else {
        sheet::quit_with(cx, then);
    }
}

#[cfg(test)]
mod tests;
