//! Notes in two columns (v3-notes-light): All Notes' list beside the note
//! open, while the area right of the sidebar holds both; below that, one or
//! the other, as before.

/// The list column's width beside a note.
pub const LIST_COLUMN: f32 = 280.;
/// The narrowest a note gets beside the list.
pub const NOTE_MIN: f32 = 480.;

/// What the Notes area shows.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Shown {
    /// All Notes' list, the whole width.
    List,
    /// The note alone, with a way back to the list.
    Note,
    /// The list column, and the note beside it.
    Both,
}

/// What the area `width` wide shows, a note open or not.
pub fn shown(width: f32, note_open: bool) -> Shown {
    match (note_open, width >= LIST_COLUMN + NOTE_MIN) {
        (false, _) => Shown::List,
        (true, true) => Shown::Both,
        (true, false) => Shown::Note,
    }
}
