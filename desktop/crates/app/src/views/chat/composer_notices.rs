//! What the composer says about a file or the next message's files, and
//! what each notice is about, so a newer one replaces it.

use crate::stores::composer::{ComposerEvent, ComposerStore, HttpsOnly, NoModel};
use crate::views::chat::composer::approval_mode_label;
use crate::views::chat::error_words::refusal_text;
use crate::views::chat_pane::send_refusal::{attached_file_refusal_text, or_by_code};

/// What a composer notice is about: one file's chip (its id in the
/// composer `store`), else the notice's kind. A newer notice about the same
/// replaces the last, and one about a file goes with its chip
/// ([`ComposerEvent::FileGone`]).
pub(crate) fn composer_notice_about(store: gpui_kit::EntityId, event: &ComposerEvent) -> String {
    let kind = match event {
        ComposerEvent::AttachmentFailed { id: Some(id), .. }
        | ComposerEvent::LeftOutForAnotherModel { id, .. }
        | ComposerEvent::DirectFileRefused { id, .. }
        | ComposerEvent::FileRefused { id, .. }
        | ComposerEvent::FileGone { id } => return format!("attachment:{store}:{id}"),
        ComposerEvent::AttachmentFailed { id: None, name, .. } => {
            return format!("server-file:{store}:{name}");
        }
        ComposerEvent::ToolSignInFailed(_)
        | ComposerEvent::ToolSignInServersUnread
        | ComposerEvent::ToolSignInBlocked(_)
        | ComposerEvent::ToolSignInBegun => "tool-sign-in",
        ComposerEvent::VerdictUnavailable => "verdict",
        ComposerEvent::HermesFilesRefused => "hermes-files",
        ComposerEvent::HermesFilesOnlyInHermesChats => "hermes-chats",
        ComposerEvent::FilesRefusedForMessage
        | ComposerEvent::FilesRefusedForTemporaryChat
        | ComposerEvent::FilesNotAllowed => "refused-message",
        ComposerEvent::HeldFilesNotCompared | ComposerEvent::ComparisonOff { .. } => "not-compared",
        ComposerEvent::ContentTooLarge => "content-too-large",
        ComposerEvent::FolderModelsLeftOut => "folder-models",
        ComposerEvent::KeptForAnswer { .. } => "kept-for-answer",
        ComposerEvent::ContextLeftOut { .. } | ComposerEvent::ContextBack => "context-left-out",
        ComposerEvent::SkillsLeftOut { .. } | ComposerEvent::SkillsBack => "skills-left-out",
        ComposerEvent::ModelNotSelected(_)
        | ComposerEvent::ModelsNotRead(..)
        | ComposerEvent::NoModelChosen(_)
        | ComposerEvent::OwnModelGone
        | ComposerEvent::ModelChosen => "model",
        ComposerEvent::ControlNotSaved(_) => "control",
        ComposerEvent::PinNotSaved => "pin",
        ComposerEvent::ApprovalModeNotChanged { .. } | ComposerEvent::ApprovalModeChangeBegun => {
            "approval-mode"
        }
        ComposerEvent::DraftSwitched
        | ComposerEvent::DraftsReplaced
        | ComposerEvent::OutsideLeft
        | ComposerEvent::DraftLoaded { .. }
        | ComposerEvent::DraftReadEnded
        | ComposerEvent::DraftBack(..)
        | ComposerEvent::ItemRemoved => "draft",
    };
    format!("composer:{store}:{kind}")
}

/// The file `name` could not be attached, and why, where `said` has it.
pub(crate) fn attachment_failed_text(
    name: &str,
    said: Option<&conduit_protocol::RpcError>,
    l10n: &crate::l10n::L10n,
) -> String {
    let failed = l10n.desktop_attachment_failed(name);
    match said {
        Some(said) => refusal_text(failed, said, l10n),
        None => failed,
    }
}

/// The sentence a composer notice shows, or None for an event the
/// composer shows itself (its drafts).
pub(crate) fn composer_notice(l10n: &crate::l10n::L10n, event: &ComposerEvent) -> Option<String> {
    let count = |limit: &Option<u64>| limit.unwrap_or(0) as i64;
    Some(match event {
        ComposerEvent::AttachmentFailed {
            https_only: Some(whose),
            ..
        } => match whose {
            HttpsOnly::OpenWebUi => l10n.server_takes_files_https_only(),
            HttpsOnly::LibreChat => l10n.answer_error_libre_chat_https_only(),
        },
        ComposerEvent::AttachmentFailed { name, said, .. } => {
            attachment_failed_text(name, said.as_deref(), l10n)
        }
        ComposerEvent::LeftOutForAnotherModel { name, .. } => {
            l10n.desktop_attachment_left_out(name)
        }
        ComposerEvent::ToolSignInServersUnread => l10n.desktop_embed_servers_unread(),
        ComposerEvent::ToolSignInBlocked(host) => l10n.desktop_sign_in_page_blocked(host),
        ComposerEvent::ToolSignInFailed(error) => {
            crate::stores::composer::tool_sign_in::failure_text(l10n, error.as_ref())
        }
        ComposerEvent::VerdictUnavailable => l10n.desktop_files_verdict_unavailable(),
        ComposerEvent::HermesFilesRefused => l10n.desktop_hermes_files_unavailable(),
        ComposerEvent::HermesFilesOnlyInHermesChats => {
            l10n.desktop_hermes_files_only_in_hermes_chats()
        }
        ComposerEvent::FilesRefusedForMessage => l10n.desktop_files_refused_for_message(),
        ComposerEvent::FilesRefusedForTemporaryChat => l10n.temporary_chat_not_allowed(),
        ComposerEvent::FilesNotAllowed => l10n.file_refusal_uploads_not_allowed(),
        ComposerEvent::HeldFilesNotCompared => l10n.desktop_held_files_not_compared(),
        ComposerEvent::ComparisonOff { answers } => l10n.desktop_comparison_off(answers),
        ComposerEvent::ContentTooLarge => l10n.direct_mcp_content_composer_too_large(),
        ComposerEvent::FolderModelsLeftOut => l10n.folder_project_comparison_fallback_notice(),
        ComposerEvent::KeptForAnswer { waits: true } => l10n.chat_branch_wait_for_send(),
        ComposerEvent::KeptForAnswer { waits: false } => l10n.chat_data_controls_response_running(),
        ComposerEvent::ContextLeftOut { names } => l10n.desktop_context_left_out(&names.join(", ")),
        ComposerEvent::SkillsLeftOut { names } => l10n.composer_skills_left_out(&names.join(", ")),
        // The core's reason (`DirectAttachmentRefusal`) and the limit it met.
        ComposerEvent::DirectFileRefused {
            name,
            reason,
            limit,
            ..
        } => match reason.as_str() {
            "unsupportedDocument" => l10n.desktop_direct_file_unsupported(name),
            "tooManyDocuments" => l10n.desktop_direct_file_too_many_documents(count(limit)),
            "documentTooLarge" => l10n.desktop_direct_file_document_too_large(name),
            "pdfsTooLarge" => l10n.desktop_direct_file_pdfs_too_large(),
            "uploadsNotAllowed" => l10n.file_refusal_uploads_not_allowed(),
            "noImages" => l10n.file_refusal_model_reads_no_images(),
            "tooManyImages" => l10n.desktop_direct_file_too_many_images(count(limit)),
            "imagesTooLarge" => l10n.desktop_direct_file_images_too_large(),
            // The limit is whole megabytes, as the core's words have it.
            "fileTooLarge" => l10n.file_refusal_file_too_large(name, count(limit) / (1024 * 1024)),
            _ => l10n.desktop_attachment_failed(name),
        },
        ComposerEvent::FileRefused {
            name,
            reason,
            limit,
            ..
        } => attached_file_refusal_text(reason, name, *limit, l10n),
        ComposerEvent::ModelNotSelected(_) => l10n.desktop_model_not_selected(),
        ComposerEvent::ModelsNotRead(code, reason) => {
            let plain = l10n.desktop_action_failed();
            match or_by_code(plain.clone(), Some(code), reason.as_deref(), l10n) {
                why if why != plain => format!("{} {why}", l10n.unable_to_load_models()),
                _ => l10n.voice_call_models_unread(),
            }
        }
        ComposerEvent::NoModelChosen(NoModel::NotChosen) => l10n.no_model_selected(),
        ComposerEvent::NoModelChosen(NoModel::Unread) => l10n.voice_call_models_unread(),
        ComposerEvent::NoModelChosen(NoModel::NoneOffered) => l10n.no_models_available(),
        ComposerEvent::OwnModelGone => l10n.chat_backend_model_unavailable(),
        ComposerEvent::ControlNotSaved(_) => l10n.desktop_model_control_not_saved(),
        ComposerEvent::PinNotSaved => l10n.failed_to_update_pin(),
        ComposerEvent::ApprovalModeNotChanged { kept: Some(mode) } => {
            l10n.desktop_hermes_approval_mode_kept(&approval_mode_label(mode, l10n))
        }
        ComposerEvent::ApprovalModeNotChanged { kept: None } => {
            l10n.desktop_hermes_setting_outcome_unverified()
        }
        ComposerEvent::DraftSwitched
        | ComposerEvent::DraftsReplaced
        | ComposerEvent::OutsideLeft
        | ComposerEvent::DraftLoaded { .. }
        | ComposerEvent::DraftReadEnded
        | ComposerEvent::DraftBack(..)
        | ComposerEvent::ItemRemoved
        | ComposerEvent::FileGone { .. }
        | ComposerEvent::ToolSignInBegun
        | ComposerEvent::ModelChosen
        | ComposerEvent::ApprovalModeChangeBegun
        | ComposerEvent::ContextBack
        | ComposerEvent::SkillsBack => return None,
    })
}

/// Why Send waits though there is something to send
/// ([`ComposerStore::send_blocked`]): a file shown failed, else context the
/// message's model takes none of.
pub(crate) fn send_blocked_why(l10n: &crate::l10n::L10n, store: &ComposerStore) -> String {
    if blocked_by_context(store) {
        l10n.desktop_send_blocked_by_context()
    } else {
        l10n.desktop_send_blocked_by_failed_attachment()
    }
}

/// What [`send_blocked_why`] is about when the context is why: it goes as
/// [`ComposerEvent::ContextBack`] takes the context's notice away.
pub(crate) fn send_blocked_about(id: gpui_kit::EntityId, store: &ComposerStore) -> Option<String> {
    blocked_by_context(store).then(|| composer_notice_about(id, &ComposerEvent::ContextBack))
}

fn blocked_by_context(store: &ComposerStore) -> bool {
    store.context_left_out() && !store.attachments.iter().any(|a| a.failed())
}
