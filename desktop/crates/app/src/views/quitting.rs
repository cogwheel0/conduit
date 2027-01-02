//! Quit, as the menu, its key and the palette ask for it.

use std::collections::HashSet;
use std::rc::Rc;

use gpui_kit::{App, Task};

use super::{sheet, workspace};
use crate::stores::unsaved;

/// Asks once about all that was typed and isn't saved: in a sheet, the workspace, a message
/// being edited, Settings and the Admin Panel. Settings' sheets and the saves before a quit
/// come next, then the Admin Panel by its rule. Once the panel has closed, Quit starts over,
/// so what changed meanwhile (a sheet opened, a note typed) is asked about and saved too; it
/// can't come back to the panel, which is gone. A No to any later question keeps the app,
/// without the panel.
pub fn quit(cx: &mut App) {
    quit_to(Rc::new(|cx: &mut App| cx.quit()), cx);
}

/// [`quit`], with `done` for the app's own quit.
fn quit_to(done: Rc<dyn Fn(&mut App)>, cx: &mut App) {
    goes_on(None, done, cx);
}

/// What is unsaved now, for telling whether there is more since.
type Unsaved = HashSet<Vec<String>>;

fn unsaved(cx: &App) -> Unsaved {
    let mut all = unsaved::all(cx);
    if workspace::kept::in_workspace(None, cx) {
        all.insert(vec!["workspace".into()]);
    }
    if sheet::has_unsaved(cx) {
        all.insert(vec!["sheet".into()]);
    }
    all
}

/// `told` to discard that, it asks nothing more about it: only once something else is
/// unsaved, as what was typed while a question stood.
fn goes_on(told: Option<Unsaved>, done: Rc<dyn Fn(&mut App)>, cx: &mut App) {
    if crate::admin_asking(cx) {
        crate::shell::sheet::beep(cx);
        return;
    }
    let told = told.filter(|told| unsaved(cx).is_subset(told));
    // A sheet that can't go now says so itself, and asks where nothing else is lost.
    if told.is_none() && !sheet::holds_still(cx) && workspace::kept::beside_a_sheet(None, cx) {
        let told = unsaved(cx);
        return workspace::kept::quit_with(cx, move |cx| goes_on(Some(told), done, cx));
    }
    let is_told = told.is_some();
    let then = Rc::new(move |cx: &mut App| {
        let (again, told) = (done.clone(), told.clone());
        let panel = crate::close_admin(
            is_told,
            move |cx| cx.defer(move |cx| goes_on(told, again, cx)),
            cx,
        );
        let done = done.clone();
        match (panel, is_told) {
            (true, _) => {}
            (false, true) => done(cx),
            (false, false) => workspace::kept::quit_with(cx, move |cx| done(cx)),
        }
    });
    if is_told {
        sheet::quit_discarding(cx, then);
    } else {
        sheet::quit_with(cx, then);
    }
}

/// Whether the app may end now, as the Mac asks for the Dock's Quit, a logout and a shutdown:
/// it saves and asks as [`quit`] does, but closes nothing. None: at once.
pub fn may_end(cx: &mut App) -> Option<Task<bool>> {
    let holds = sheet::holds_still(cx);
    let mut saves = (!holds).then(|| sheet::saves(cx)).flatten();
    if !holds && saves.is_none() && !workspace::has_edits(None, cx) {
        return None;
    }
    Some(cx.spawn(async move |cx| {
        let mut told: Option<(Unsaved, _)> = None;
        loop {
            if let Some(saves) = saves.take() {
                saves.await;
            }
            // Again where there is more than that was asked about: typed while the question
            // stood, or a change that was refused since and shows its sheet again.
            let asks = cx.update(|cx| {
                let (now, down) = (unsaved(cx), sheet::current_window(cx));
                let is_told = (told.as_ref()).is_some_and(|(all, was)| {
                    now.is_subset(all) && (down.is_none() || down == *was)
                });
                let may = (!is_told).then(|| workspace::kept::asks(cx)).flatten()?;
                Some((may, (now, down)))
            });
            let Some((may, now)) = asks else {
                return true;
            };
            if !may.await {
                return false;
            }
            told = Some(now);
            saves = cx.update(sheet::saves);
        }
    }))
}

#[cfg(test)]
mod tests;
