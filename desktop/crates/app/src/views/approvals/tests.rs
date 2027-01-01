//! What a tool's card asks (moved whole from `approvals.rs`).

use super::*;

#[test]
fn tool_approvals_ask_a_question_in_words() {
    let l10n = L10n::new("en");
    assert_eq!(
        tool_question("get_current_timestamp", &l10n),
        "Allow Get Current Timestamp?"
    );
    assert_eq!(tool_question("search", &l10n), "Allow Search?");
    // The server's own words stay as written.
    assert_eq!(
        tool_question("Run the clock tool", &l10n),
        "Run the clock tool"
    );
    // No name (core says "Tool"): the generic title.
    assert_eq!(tool_question("Tool", &l10n), "Tool Approval");
    assert_eq!(tool_question(" ", &l10n), "Tool Approval");
    let de = L10n::new("de");
    assert!(tool_question("tide_table", &de).contains("Tide Table"));
}
