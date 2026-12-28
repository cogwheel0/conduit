//! What a refused call about scheduled tasks says.

use conduit_protocol::{AutomationDraftState, RpcError, ServerSaidDto};

use crate::l10n::L10n;
use crate::views::chat::error_words::{refusal_text, with_server_words};

/// What a refusal says: a reason the app words, or `fallback` with what the
/// server said.
pub fn failure_text(
    failure: &str,
    said: Option<&ServerSaidDto>,
    fallback: String,
    l: &L10n,
) -> String {
    match failure {
        "accountChanged" => l.scheduled_tasks_account_changed(),
        "unavailable" => l.scheduled_tasks_unavailable(),
        "notFound" => l.scheduled_tasks_not_found(),
        _ => with_server_words(
            fallback,
            said.map(|s| s.name.as_str()),
            said.map(|s| s.words.as_str()),
            l,
        ),
    }
}

/// [`failure_text`] for an RPC error.
pub fn error_text(e: &RpcError, fallback: String, l: &L10n) -> String {
    match e.args.get("reason").map(String::as_str) {
        None | Some("failed") => refusal_text(fallback, e, l),
        Some(reason) => failure_text(reason, None, fallback, l),
    }
}

/// What a save the server refused says; none for one that went through.
pub fn save_refused(state: &AutomationDraftState, l: &L10n) -> Option<String> {
    let failure = state.failure.as_deref()?;
    let fallback = l.scheduled_task_save_failed();
    Some(failure_text(failure, state.said.as_ref(), fallback, l))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn refusals_read_in_the_apps_words_with_the_servers_under_them() {
        let l = L10n::new("en");
        assert_eq!(
            failure_text("accountChanged", None, "x".into(), &l),
            l.scheduled_tasks_account_changed()
        );
        let said = ServerSaidDto {
            name: "Harbour".into(),
            words: "Schedule too frequent.".into(),
        };
        for (said, line) in [
            (None, "Not saved."),
            (
                Some(&said),
                "Not saved.\nHarbour says: \"Schedule too frequent.\"",
            ),
        ] {
            assert_eq!(failure_text("failed", said, "Not saved.".into(), &l), line);
        }
    }
}
