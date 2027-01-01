//! What a line of an answer's status timeline reads.

use conduit_protocol::{MessageStatusDto, StatusPhrase};

use crate::l10n::L10n;

/// What a status line reads: core's own lines in this language
/// ([`StatusPhrase`]), else the server's words as they came.
pub(super) fn status_text(status: &MessageStatusDto, l10n: &L10n) -> String {
    let query = status.query.as_deref().filter(|q| !q.trim().is_empty());
    match (status.phrase, query, status.count) {
        (Some(StatusPhrase::KnowledgeSearch), Some(q), _) => {
            l10n.chat_status_searching_knowledge(q)
        }
        (Some(StatusPhrase::Searching), _, _) => l10n.chat_status_searching(),
        (Some(StatusPhrase::Querying), _, _) => l10n.chat_status_querying(),
        (Some(StatusPhrase::SourcesRetrieved), _, Some(n)) => l10n.chat_status_sources(n),
        (Some(StatusPhrase::Processing), _, _) => l10n.chat_status_processing(),
        (Some(StatusPhrase::HermesSavedMessage), _, _) => l10n.answer_error_hermes_saved_message(),
        (Some(StatusPhrase::ToolLeftOut), _, _) if status.tool.is_some() => {
            l10n.tool_sign_in_message_sent_without(status.tool.as_deref().unwrap_or_default())
        }
        (Some(StatusPhrase::SentWithoutTool), _, _) if status.tool.is_some() => {
            l10n.tool_message_sent_without(status.tool.as_deref().unwrap_or_default())
        }
        // Its details aren't drawn here: the line ends with the error, too.
        (Some(StatusPhrase::HermesToolFailed), _, _) if status.tool.is_some() => {
            let tool = status.tool.as_deref().unwrap_or_default();
            let error = status.description.strip_prefix(&format!("Failed {tool}"));
            l10n.tool_call_failed(tool) + error.unwrap_or_default()
        }
        _ => status.description.clone(),
    }
}
