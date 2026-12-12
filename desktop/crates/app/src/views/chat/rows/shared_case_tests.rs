//! The core's shared gate cases for a row (moved whole from `rows.rs`).

use super::*;
use crate::shared_cases::{bool_at, cases_at, same, str_at, verdict};

/// Cases on which the desktop differs from the core, each with its row in
/// docs/parity/desktop.md.
const GATE_DIFFERENCES: &[(&str, &str)] = &[(
    "Open WebUI: a coding agent's answer in another chat is not regenerated",
    "the desktop decides Regenerate by the chat (ComposerOptions.agentChat) \
     only, so a coding agent's answer in an ordinary chat can be regenerated; \
     the core also refuses an answer whose model is an agent:… id. Its row is in docs/parity/desktop.md",
)];

#[test]
fn the_core_shared_gate_cases() {
    let results = cases_at("transcript/message_gates.json", "gates")
        .iter()
        .map(|case| {
            let f = case.take(&[
                "libreChatChat",
                "terminalAgentChat",
                "answerModel",
                "expected",
            ]);
            // The answer's model has no part in the desktop's rule.
            let _ = str_at(f, "answerModel");
            let flags = RowFlags {
                can_branch: true,
                agent_chat: bool_at(f, "terminalAgentChat", false),
                ..Default::default()
            };
            let want = f["expected"].as_object().unwrap();
            (
                case.name.clone(),
                same(
                    (flags.can_edit(), flags.can_regenerate()),
                    (
                        bool_at(want, "editable", false),
                        bool_at(want, "regenerate", false),
                    ),
                ),
            )
        })
        .collect();
    verdict(
        "transcript/message_gates.json (gates)",
        results,
        GATE_DIFFERENCES,
    );
}
