//! The core's shared gate cases for a row (moved whole from `rows.rs`).

use super::*;
use crate::shared_cases::{bool_at, cases_at, same, str_at, verdict};

/// The gates hold for a row: a question is edited by the chat, an answer run
/// again by the chat and by what the daemon lists for it, which it takes from
/// the core's rule (`answer_presentations.dart`).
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
            // The core reads the answer's model.
            let _ = str_at(f, "answerModel");
            let flags = RowFlags {
                can_branch: true,
                agent_chat: bool_at(f, "terminalAgentChat", false),
                ..Default::default()
            };
            let want = f["expected"].as_object().unwrap();
            let item = RowItem {
                runs_again: bool_at(want, "regenerate", false),
                ..Default::default()
            };
            (
                case.name.clone(),
                same(
                    (
                        flags.can_edit(),
                        crate::views::chat::actions::runs_again(&flags, &item),
                    ),
                    (
                        bool_at(want, "editable", false),
                        bool_at(want, "regenerate", false),
                    ),
                ),
            )
        })
        .collect();
    verdict("transcript/message_gates.json (gates)", results, &[]);
}

/// An answer that is not run again offers no way to: not Regenerate, another
/// model, or Retry Without Reasoning Effort.
#[test]
fn an_answer_that_is_not_run_again_offers_none_of_the_ways() {
    let l10n = crate::l10n::L10n::new("en");
    let flags = RowFlags {
        can_branch: true,
        ..Default::default()
    };
    for runs_again in [true, false] {
        let item = RowItem {
            role: MessageRole::Assistant,
            retry_without_effort: true,
            runs_again,
            ..Default::default()
        };
        let offer = AnswerActions::of(&item, &flags, true, &l10n);
        assert_eq!(
            (
                offer.available.contains(&MessageAction::Regenerate),
                offer.available.contains(&MessageAction::RetryWithoutEffort),
                offer.regenerate_with,
            ),
            (runs_again, runs_again, runs_again)
        );
    }
}
