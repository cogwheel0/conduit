//! The side pane: a column right of the chat in the main window, resizable
//! by its leading edge, opened and closed by View › Show Side Pane (⌥⌘0)
//! and the chat toolbar's button. Whether it is open and its width are kept
//! with the window's layout (`window-state.json`).
//!
//! It shows the open chat's artifacts ([`artifacts`]): the pages Open
//! WebUI's rule makes of each answer (the daemon sends them with the
//! answer), stepped with the arrows in the order the chat shows them, or a
//! block Preview asked for that no artifact holds. The page is the Preview
//! window's own ([`crate::views::chat::preview::preview_document`]): no
//! network, model-written HTML in a sandboxed frame, the same policy. Open
//! in Window moves it to a Preview window.
//!
//! What it shows always belongs to the chat the window shows: another chat
//! in front empties it at once and takes its artifacts; the list is read
//! from the chat's store on every frame, so an edit, a deletion or another
//! version shown moves it on. The page reloads only when its document
//! changes (a block completed, another artifact chosen, the theme).
//!
//! A page the model made with Open WebUI's `manage_artifact` (`view/made.rs`) takes
//! the pane while it is open, until an arrow, a block's Preview, another chat
//! or another account takes its place.
//!
//! The web view lives while the pane is drawn: closing the pane, a narrow
//! window and another area's page all drop it (it stops, not hides). While
//! the palette is open, or the edge is dragged, the page gives way to the
//! pane's background, as a native view would cover GPUI drawn over it or
//! take the mouse.
//!
//! The pane is the Mac's only for now ([`OFFERED`]): Windows and Linux have
//! no web view inside a window yet.
//!
//! Tabs: it holds one kind of content today. Later kinds (file browser,
//! file preview, review) become [`Tab`]s beside [`Tab::Artifacts`].

pub mod artifacts;

/// Whether this build offers the side pane.
pub const OFFERED: bool = cfg!(target_os = "macos");

/// The pane's narrowest drawn width beside a chat column of at least
/// [`CHAT_MIN_WIDTH`]; narrower than both, the pane is not drawn.
pub const CHAT_MIN_WIDTH: f32 = 420.;

/// The pane's width in a window whose content is `available` wide, wanting
/// `wanted`: as wanted while the chat keeps [`CHAT_MIN_WIDTH`], narrower
/// down to its minimum, and `None` (not drawn) below that.
pub fn fitted_width(available: f32, wanted: f32) -> Option<f32> {
    let room = available - CHAT_MIN_WIDTH;
    let min = crate::prefs::SIDE_PANE_MIN_WIDTH;
    (room >= min).then(|| wanted.clamp(min, room))
}

/// What the pane holds.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Tab {
    Artifacts,
}

#[cfg(target_os = "macos")]
mod view;
#[cfg(all(target_os = "macos", feature = "harness"))]
pub use view::page_view;
#[cfg(target_os = "macos")]
pub use view::{OnScreen, SidePane};

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_pane_gives_way_to_the_chat_and_goes_when_neither_fits() {
        // Room for both: as wanted.
        assert_eq!(fitted_width(1200., 440.), Some(440.));
        // Narrower: the chat keeps its minimum, the pane shrinks.
        assert_eq!(fitted_width(800., 440.), Some(380.));
        // Never under its own minimum, never over the room.
        assert_eq!(fitted_width(1200., 100.), Some(300.));
        assert_eq!(fitted_width(1000., 900.), Some(580.));
        // Too narrow for both: not drawn.
        assert_eq!(fitted_width(700., 440.), None);
    }
}
