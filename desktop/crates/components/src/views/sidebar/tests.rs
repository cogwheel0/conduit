//! The sidebar's own rules (moved from `sidebar.rs`).

use super::title_suffix;
use crate::chrome::layout::{CHROME_EDGE, GNOME_CONTROL_STEP, gnome_title_fits};

#[test]
fn a_trailing_count_is_kept_apart_from_the_title() {
    assert_eq!(
        title_suffix("Why tides lag the moon (2)"),
        Some(("Why tides lag the moon", " (2)"))
    );
    assert_eq!(title_suffix("Draft (12)"), Some(("Draft", " (12)")));
    // Not a count: words, no space, nothing before it, or no digits.
    assert_eq!(title_suffix("Notes (draft)"), None);
    assert_eq!(title_suffix("Version(2)"), None);
    assert_eq!(title_suffix(" (2)"), None);
    assert_eq!(title_suffix("Empty ()"), None);
    assert_eq!(title_suffix("Plain title"), None);
}

/// GNOME's sidebar header draws the app's name whole or not at all: at the
/// default width with no controls at the start it fits; with three there
/// it does not (it was cut to "Co…", #1642).
#[test]
fn gnomes_header_draws_its_title_whole_or_not_at_all() {
    let (width, search, title) = (280., 32., 62.);
    assert!(gnome_title_fits(width, 0., search, title));
    let three = CHROME_EDGE + 3. * GNOME_CONTROL_STEP;
    assert!(!gnome_title_fits(width, three, search, title));
}

/// A room that waits and works says what its row draws: that it waits.
#[test]
fn a_waiting_rooms_name_leaves_out_its_work() {
    use super::{FaceLine, RowState, face_row_label};
    let mut line = FaceLine {
        id: "r1".into(),
        title: "Tide watch".into(),
        trailing: None,
        description: Some("Needs your answer".into()),
        unread: false,
        waiting: true,
        working: true,
        reduce_motion: false,
        unread_spoken: None,
        working_spoken: Some("Working".into()),
    };
    let name = |line: &FaceLine| face_row_label(line, RowState::default());
    assert_eq!(name(&line), "Tide watch, Needs your answer");
    line.waiting = false;
    line.description = None;
    assert_eq!(name(&line), "Tide watch, Working");
}

/// A chat row's name says what the row shows: the title, its time or date,
/// and "Pinned" when pinned, before an Unread mark (VoiceOver with hints
/// off reads the name only).
#[test]
fn a_chat_rows_name_says_its_date_and_pin() {
    use super::{RowState, chat_row_label};
    use crate::views::model::ChatRow;
    let mut row = ChatRow::new("c1", "Seed order", "Yesterday").pinned();
    row.pinned_spoken = Some("Pinned".into());
    assert_eq!(
        chat_row_label(&row, RowState::default()),
        "Seed order, Yesterday, Pinned"
    );
    let mut row = ChatRow::new("c2", "Tide tables", "4:40 PM");
    row.unread = true;
    row.unread_spoken = Some("Unread".into());
    assert_eq!(
        chat_row_label(&row, RowState::default()),
        "Tide tables, 4:40 PM, Unread"
    );
    row.streaming = true;
    row.waiting = true;
    row.waiting_spoken = Some("Needs your answer".into());
    assert_eq!(
        chat_row_label(&row, RowState::default()),
        "Tide tables, 4:40 PM, Needs your answer"
    );
}
