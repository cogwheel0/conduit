//! What the window says when `turns.send` was refused, in the phone's words
//! (`comparisonAdmissionMessage` and `hermesFilesRefusedMessage`).

use std::collections::BTreeMap;

use conduit_protocol::ModelList;

use crate::l10n::L10n;
use crate::stores::chat::ChatAction;
use crate::stores::composer::find_model;

/// The send's refusal `args`: a comparison the core refused names its
/// models (`models`, ids) as the picker does, from `models`; files held for
/// a Hermes agent say where they may go; anything else is
/// [`super::failure_text`]'s.
pub fn send_failure_text(
    args: &BTreeMap<String, String>,
    models: Option<&ModelList>,
    l10n: &L10n,
) -> String {
    let reason = args.get("reason").map(String::as_str);
    let named = || model_names(args.get("models").map(String::as_str), models, l10n);
    match reason {
        Some("unavailable" | "wrongModelCount") => l10n.chat_compare_error_unavailable(),
        Some("modelUnavailable") => {
            let (listed, count) = named();
            l10n.chat_compare_error_model_unavailable(&listed, count)
        }
        Some("visionUnsupported") => {
            let (listed, count) = named();
            l10n.chat_compare_error_vision(&listed, count)
        }
        Some("terminalConflict") => {
            let (listed, count) = named();
            l10n.chat_compare_error_terminal(&listed, count)
        }
        Some("interpreterUnsupported") => {
            let (listed, count) = named();
            l10n.chat_compare_error_interpreter(&listed, count)
        }
        // The chat's own saved effort names the models; the picker's
        // values, or no source said, name none (as the phone reads it).
        Some("settingsConflict") => match args.get("source").map(String::as_str) {
            Some("chatOverride") => {
                let (listed, count) = named();
                l10n.chat_compare_error_effort_override(&listed, count)
            }
            _ => l10n.chat_compare_error_effort_picker(),
        },
        Some("hermesFiles") => match args.get("refusal").map(String::as_str) {
            Some("notAHermesModel") => l10n.hermes_files_only_for_hermes_models(),
            _ => l10n.hermes_files_only_in_hermes_chats(),
        },
        _ => super::failure_text(ChatAction::Send, reason, l10n),
    }
}

/// `ids` (comma-separated) by their names in `models`, an unlisted one by
/// its id, as one phrase ("A, B and C"), and how many there are.
fn model_names(ids: Option<&str>, models: Option<&ModelList>, l10n: &L10n) -> (String, i64) {
    let mut names: Vec<String> = vec![];
    for id in ids.unwrap_or_default().split(',').map(str::trim) {
        if id.is_empty() {
            continue;
        }
        let name = models
            .and_then(|list| find_model(list, id))
            .map(|m| m.name.trim().to_string())
            .filter(|n| !n.is_empty())
            .unwrap_or_else(|| id.to_string());
        if !names.contains(&name) {
            names.push(name);
        }
    }
    if names.is_empty() {
        names.push(l10n.chat_comparison_unnamed_model());
    }
    let count = names.len() as i64;
    let listed = match names.split_last() {
        Some((last, [])) => last.clone(),
        Some((last, rest)) => l10n.chat_compare_model_pair(&rest.join(", "), last),
        None => String::new(),
    };
    (listed, count)
}
