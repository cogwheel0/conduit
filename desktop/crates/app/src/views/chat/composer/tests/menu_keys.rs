//! The composer's menus and their keys (moved whole from `composer.rs`).

use super::*;

#[test]
fn the_arrows_wrap_a_menu_from_its_last_row_to_its_first() {
    assert_eq!(menu_step("down", 0, 3), 1);
    assert_eq!(menu_step("down", 2, 3), 0, "↓ on the last wraps");
    assert_eq!(menu_step("up", 0, 3), 2, "↑ on the first wraps");
    assert_eq!(menu_step("up", 2, 3), 1);
    assert_eq!(menu_step("down", 0, 1), 0);
    assert_eq!(menu_step("down", 0, 0), 0, "nothing to move through");
    assert_eq!(menu_step("down", 7, 3), 0, "a list that shrank");
}
