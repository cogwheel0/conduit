//! No dictation goes on once the window is closed, nor the recording of a note, also
//! where that only hides it.

use gpui_kit::Context;

use super::MainWindow;

impl MainWindow {
    /// Not for a window that is hidden or minimized, or behind another app: people
    /// dictate there while they look something up.
    pub(super) fn window_gone(&mut self, cx: &mut Context<Self>) {
        let composer = self.chat_pane.read(cx).composer.clone();
        composer.update(cx, |c, cx| c.window_gone(cx));
        let note = self.area_pane.read(cx).notes.read(cx).note.clone();
        if let Some(note) = note {
            note.update(cx, |n, cx| n.window_gone(cx));
        }
    }
}

#[cfg(test)]
mod tests;
