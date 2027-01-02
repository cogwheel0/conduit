//! The keyboard never stays nowhere.

use gpui_kit::base::Root;
use gpui_kit::component::WindowExt as _;
use gpui_kit::component::input::Paste;
use gpui_kit::{App, Context, FocusHandle, Subscription, Window};

use super::{MainWindow, Page};
use crate::stores::navigation::Selection;
use crate::views::notes::list::SelectNext;

/// What had the keyboard is gone, as a field that closed: with it nowhere, what is typed
/// goes nowhere. One that is only scrolled off the page keeps it, and its keys and the
/// menus start at the window's root ([`Window::set_undrawn_focus_home`]). Whoever else watches for that goes first.
pub(super) fn settles_when_lost(window: &mut Window, cx: &mut Context<MainWindow>) -> Subscription {
    cx.on_focus_lost(window, |_, window, cx| {
        let Some(had) = window.focused(cx).map(|had| had.downgrade()) else {
            return;
        };
        cx.defer_in(window, move |_, window, cx| {
            if window.focused(cx).is_none_or(|now| now != had) {
                return;
            }
            // The component library holds on to the field typed in last, until it is asked
            // while that has no keyboard.
            window.blur(cx);
            if window.root::<Root>().flatten().is_some() {
                let _ = window.focused_input(cx);
            }
            cx.defer_in(window, move |this, window, cx| {
                if window.focused(cx).is_some() {
                    return;
                }
                if let Some(still) = had.upgrade() {
                    window.focus(&still, cx);
                } else if let Some((page, selection)) = &this.page {
                    this.keyboard_settles(page, selection)(window, cx);
                }
            });
        });
    })
}

/// Runs `settle` with the next frame. What asked for the keyboard since this one, as a note
/// just made, is drawn only with that frame: then it is looked at with the one after.
fn settles_once_still(
    settle: impl FnOnce(&mut Window, &mut App) + 'static,
    root: FocusHandle,
    window: &Window,
    cx: &App,
) {
    let had = window.focused(cx).map(|had| had.downgrade());
    window.on_next_frame(move |window, cx| {
        let asked = window
            .focused(cx)
            .is_some_and(|now| now != root && had.is_none_or(|had| now != had));
        if asked {
            settles_once_still(settle, root, window, cx);
        } else {
            settle(window, cx);
        }
    });
}

impl MainWindow {
    /// Whether Space is free to talk: the keyboard is nowhere that takes text or a press.
    /// Words that can only be selected are no such place, as an answer's, nor is what
    /// merely holds other things.
    pub(super) fn space_talks(&self, window: &Window, cx: &App) -> bool {
        // What is scrolled off the page keeps the keyboard, and its Space.
        if !self.focus.contains_focused(window, cx) {
            return false;
        }
        // Fields, buttons, lists and the terminal.
        let control = window.focused(cx).is_some_and(|on| on.tab_stop);
        // A note's text, and the list of notes, aren't always Tab stops.
        let text = window.is_action_available(&Paste, cx);
        let list = window.is_action_available(&SelectNext, cx);
        !(control || text || list)
    }

    /// [`Self::keyboard_settles`], once the page is drawn.
    pub(super) fn keyboard_settles_next_frame(
        &self,
        page: &Page,
        selection: &Selection,
        window: &Window,
        cx: &App,
    ) {
        let settle = self.keyboard_settles(page, selection);
        settles_once_still(settle, self.focus.clone(), window, cx);
    }

    /// Takes the keyboard back from the window itself, or from nothing drawn: to the chat's
    /// message box where the page is a chat that has one, else to the window. Focus somewhere
    /// on the page stays where it is.
    pub(super) fn keyboard_settles(
        &self,
        page: &Page,
        selection: &Selection,
    ) -> impl FnOnce(&mut Window, &mut App) + use<> {
        let root = self.focus.clone();
        let chat = (*page == Page::Main && selection.is_chat()).then(|| self.chat_pane.downgrade());
        move |window, cx| {
            if root.contains_focused(window, cx) && !root.is_focused(window) {
                return;
            }
            match chat
                .and_then(|pane| pane.upgrade())
                .filter(|pane| pane.read(cx).composer_drawn(cx))
            {
                Some(pane) => pane.update(cx, |p, cx| p.focus_composer(window, cx)),
                None => window.focus(&root, cx),
            }
        }
    }
}
