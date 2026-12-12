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
