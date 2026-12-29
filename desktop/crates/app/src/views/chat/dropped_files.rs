//! A page someone else wrote is handed no file that is dropped on it, as it
//! gets no file picker ([`super::web_guard`]). The app takes the drop, and
//! nothing comes of it, as anywhere else over an answer. What the page itself
//! has dragged about, and text, stay the page's.

use std::cell::Cell;

use wry::DragDropEvent;

/// `builder` for a view that hands its page no dropped file.
pub fn keep_from_page(builder: wry::WebViewBuilder<'_>) -> wry::WebViewBuilder<'_> {
    let drops = Drops::default();
    builder.with_drag_drop_handler(move |event| drops.takes(&event, dragging_files))
}

/// Whether the drag over a view is one the app takes.
#[derive(Default)]
struct Drops {
    taken: Cell<bool>,
}

impl Drops {
    /// Whether the app takes `event`, so that the view doesn't hear of it.
    /// `files` says whether what is dragged now holds a file.
    fn takes(&self, event: &DragDropEvent, files: impl Fn() -> bool) -> bool {
        match event {
            DragDropEvent::Enter { paths, .. } => {
                self.taken.set(!paths.is_empty() || files());
                self.taken.get()
            }
            DragDropEvent::Over { .. } => self.taken.get(),
            // Asked again: it is the drop that hands a file over.
            DragDropEvent::Drop { paths, .. } => {
                self.taken.replace(false) || !paths.is_empty() || files()
            }
            _ => self.taken.replace(false),
        }
    }
}

/// Whether a pasteboard with `types` holds a file, or the promise of one, as
/// Photos and Mail drag them. A web view is told of a drag of files only for
/// their names or for AppKit's promise, whose other types never come alone.
#[cfg_attr(not(target_os = "macos"), allow(dead_code))]
fn holds_files(types: impl IntoIterator<Item = String>) -> bool {
    types.into_iter().any(|kind| {
        matches!(
            kind.as_str(),
            "public.file-url"
                | "NSFilenamesPboardType"
                | "Apple files promise pasteboard type"
                | "com.apple.pasteboard.promised-file-url"
                | "com.apple.pasteboard.promised-file-content-type"
                | "com.apple.NSFilePromiseItemMetaData"
        )
    })
}

#[cfg(target_os = "macos")]
fn dragging_files() -> bool {
    use objc2_app_kit::{NSPasteboard, NSPasteboardNameDrag};
    // SAFETY: AppKit's own name for the pasteboard of drags.
    let board = NSPasteboard::pasteboardWithName(unsafe { NSPasteboardNameDrag });
    board
        .types()
        .is_some_and(|types| holds_files(types.iter().map(|kind| kind.to_string())))
}

#[cfg(not(target_os = "macos"))]
fn dragging_files() -> bool {
    false
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_dropped_file_is_the_apps_and_anything_else_the_pages() {
        let at = (0, 0);
        let file = || vec![std::path::PathBuf::from("/tmp/invented.txt")];
        for (what, paths, promised, taken) in [
            ("a file", file(), false, true),
            ("a promised file", vec![], true, true),
            ("a card of the page's own", vec![], false, false),
        ] {
            let drops = Drops::default();
            let takes = |event: DragDropEvent| drops.takes(&event, || promised);
            let enter = || DragDropEvent::Enter {
                paths: paths.clone(),
                position: at,
            };
            let over = || DragDropEvent::Over { position: at };
            assert_eq!(takes(enter()), taken, "{what} comes");
            assert_eq!(takes(over()), taken, "{what} moves");
            assert_eq!(takes(DragDropEvent::Leave), taken, "{what} leaves");
            assert!(!takes(over()), "{what} is gone");
            takes(enter());
            let drop = DragDropEvent::Drop {
                paths: paths.clone(),
                position: at,
            };
            assert_eq!(takes(drop), taken, "{what} is dropped");
            assert!(!takes(over()), "{what} was dropped");
        }
    }

    #[test]
    fn a_file_is_known_by_the_types_of_the_drag() {
        let holds = |types: &[&str]| holds_files(types.iter().map(|t| t.to_string()));
        assert!(holds(&["public.utf8-plain-text", "public.file-url"]));
        assert!(holds(&["com.apple.pasteboard.promised-file-url"]));
        assert!(!holds(&["public.utf8-plain-text", "public.url"]));
        assert!(!holds(&[]));
    }
}
