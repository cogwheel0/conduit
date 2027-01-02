//! What the window says when `turns.send` was refused, in the phone's words
//! (`comparisonAdmissionMessage` and `hermesFilesRefusedMessage`).

use std::collections::BTreeMap;

use conduit_protocol::{ErrorCode, MessageBlockDto, ModelList, QueueState};

use crate::l10n::L10n;
use crate::stores::chat::{ChatAction, EarlierMessages};
use crate::stores::composer::{find_model, model_label};
use crate::views::chat::error_words::{failure_lines, with_server_words};
use crate::views::words::tailscale_always_words;

/// The send's refusal `args`: a comparison the core refused names its
/// models (`models`, ids) as the picker does, from `models`; files held for
/// a Hermes agent say where they may go; a file not taken says why; anything
/// else is
/// [`super::failure_text`]'s.
pub fn send_failure_text(
    args: &BTreeMap<String, String>,
    models: Option<&ModelList>,
    l10n: &L10n,
) -> String {
    if let Some(text) = known_words(args, l10n) {
        return text;
    }
    let reason = args.get("reason").map(String::as_str);
    let named = || model_names(args.get("models").map(String::as_str), models, l10n);
    match reason {
        Some("sharedReplies") => l10n.read_only_shared_chat(),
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
        Some("fileRefused") => file_refusal_text(args, l10n)
            .unwrap_or_else(|| super::failure_text(ChatAction::Send, reason, l10n)),
        None if args.contains_key("model") => l10n.chat_backend_model_unavailable(),
        _ if let Some(text) = not_ready_text(reason, l10n) => text,
        _ => super::failure_text(ChatAction::Send, reason, l10n),
    }
}

/// Why what was asked for couldn't reach a model, whatever was asked: from the
/// refusal's `args` alone. A `detail` beside them is for the log, never shown.
fn known_words(args: &BTreeMap<String, String>, l10n: &L10n) -> Option<String> {
    let arg = |key: &str| args.get(key).map(String::as_str);
    match arg("reason") {
        Some("httpsOnly") => Some(l10n.server_takes_https_only()),
        Some("settingsUnread") => Some(l10n.settings_unread()),
        // Its file is held anew: nothing is wrong with that.
        Some("heldForAnother") => Some(l10n.desktop_channel_send_failed()),
        Some("answerFailure") => failure_lines(arg("failure")?, arg("name"), arg("words"), l10n)
            .map(|lines| lines.join(" ")),
        _ => tailscale_always_words(args, l10n),
    }
}

/// `said`, or where that is no more than that it failed, what the daemon's
/// `code` tells: the server wasn't reached, or the session there ended. That
/// code with the `reason` "account" is no ended session: another account was
/// signed in meanwhile, or was about to be.
pub fn or_by_code(
    said: String,
    code: Option<&ErrorCode>,
    reason: Option<&str>,
    l10n: &L10n,
) -> String {
    if said != l10n.desktop_action_failed() && said != l10n.desktop_chat_load_failed() {
        return said;
    }
    match code {
        Some(ErrorCode::ConnectionFailed | ErrorCode::Offline) => {
            l10n.desktop_couldnt_reach_server()
        }
        Some(ErrorCode::SessionExpired) if reason == Some("account") => {
            l10n.chat_data_controls_owner_changed()
        }
        Some(ErrorCode::Unauthenticated | ErrorCode::SessionExpired) => {
            l10n.desktop_sign_in_again_body()
        }
        _ => said,
    }
}

/// `said`, or where that is no more than that it failed, what did: a notice stands over
/// the whole chat. Not for what several actions share.
pub fn or_by_action(said: String, action: ChatAction, l10n: &L10n) -> String {
    if said != l10n.desktop_action_failed() {
        return said;
    }
    let pressed = match action {
        ChatAction::Edit => return l10n.desktop_channel_edit_failed(),
        ChatAction::Delete => return l10n.desktop_channel_delete_failed(),
        ChatAction::Prompt => return l10n.libre_chat_answer_failed(),
        // `desktop_channel_send_failed` says that the words are lost.
        ChatAction::Send => l10n.send(),
        ChatAction::Regenerate => l10n.regenerate(),
        ChatAction::Continue => l10n.desktop_continue_response(),
        ChatAction::Copy => l10n.copy(),
        ChatAction::Save => l10n.save_chat(),
        _ => return said,
    };
    l10n.named_action_failed(&pressed)
}

/// Why whatever was asked for in a chat has no model to run on, by the
/// refusal's `args` alone: a server that isn't reached, the chat's model gone,
/// its backend not ready. `None` for anything else.
pub fn no_model_text(args: &BTreeMap<String, String>, l10n: &L10n) -> Option<String> {
    let reason = args.get("reason").map(String::as_str);
    if reason.is_none() && args.contains_key("model") {
        return Some(l10n.chat_backend_model_unavailable());
    }
    tailscale_always_words(args, l10n).or_else(|| not_ready_text(reason, l10n))
}

/// Why the chat's backend cannot take a turn, in the phone's words
/// (`chatBackendNotReadyMessage`), by the core's `ChatBackendNotReady` name.
fn not_ready_text(reason: Option<&str>, l10n: &L10n) -> Option<String> {
    Some(match reason? {
        "openWebUiSignedOut" => l10n.chat_backend_sign_in_required("Open WebUI"),
        "libreChatSignedOut" => l10n.chat_backend_sign_in_required(&l10n.libre_chat_title()),
        "hermesAwaitsSignIn" => l10n.chat_backend_sign_in_required("Hermes"),
        "hermesNotConfigured" => l10n.chat_backend_hermes_not_set_up(),
        "hermesTurnedOff" => l10n.chat_backend_hermes_turned_off(),
        "directChatOtherModel" => l10n.chat_stays_on_device_needs_direct_model(),
        "modelCannotAnswer" => l10n.chat_model_cannot_answer(),
        "temporaryChatCannotGoOn" => l10n.temporary_chat_cannot_go_on(),
        "modelsUnread" => l10n.voice_call_models_unread(),
        _ => return None,
    })
}

/// What the window says when the chat's `action` failed: a send in the words
/// above, any other that a file stopped (Regenerate) by that file's reason,
/// or one that names a `model` and no reason (the chat's is gone), else
/// [`super::failure_text`]'s. Under a branch the server refused stands what it
/// said, with its `name`.
pub fn action_failure_text(
    action: ChatAction,
    reason: Option<&str>,
    args: &BTreeMap<String, String>,
    models: Option<&ModelList>,
    l10n: &L10n,
) -> String {
    match (action, reason) {
        (ChatAction::Send, _) => Some(send_failure_text(args, models, l10n)),
        (ChatAction::Queue, Some("fileRefused")) => queued_file_refusal_text(args, l10n),
        (_, Some("fileRefused")) => file_refusal_text(args, l10n),
        (_, None) if args.contains_key("model") => Some(l10n.chat_backend_model_unavailable()),
        _ => known_words(args, l10n).or_else(|| not_ready_text(reason, l10n)),
    }
    .unwrap_or_else(|| {
        let said = super::failure_text(action, reason, l10n);
        match args.get("name") {
            Some(name) if said == l10n.chat_fork_failed() => {
                let words = args.get("detail").map(String::as_str);
                with_server_words(said, Some(name), words, l10n)
            }
            _ => said,
        }
    })
}

/// Why a queue's batch was refused: in the app's words for a reason it knows
/// (`QueueState::refusal_args`), else the send's own.
pub fn queue_refusal_text(queue: &QueueState, l10n: &L10n) -> String {
    queue
        .refusal_args
        .as_ref()
        .and_then(|args| match args.get("reason").map(String::as_str) {
            Some("fileRefused") => queued_file_refusal_text(args, l10n),
            Some("earlierMessagesNotSent") => EarlierMessages::of(args).map(|e| e.goes_to(l10n)),
            None if args.contains_key("model") => Some(l10n.chat_backend_model_unavailable()),
            reason => known_words(args, l10n).or_else(|| not_ready_text(reason, l10n)),
        })
        .or_else(|| queue.refusal.clone())
        .unwrap_or_else(|| l10n.queued_drafts_send_failed())
}

/// Why a file was not taken, by the core's `FileRefusalReason`, with the
/// file and the number an answer's error block names.
pub fn block_file_refusal_text(
    reason: &str,
    block: &MessageBlockDto,
    l10n: &L10n,
) -> Option<String> {
    let mut args = BTreeMap::from([("refusal".to_string(), reason.to_string())]);
    args.extend(block.error_name.clone().map(|n| ("name".to_string(), n)));
    args.extend((block.error_limit).map(|l| ("limit".to_string(), l.to_string())));
    file_refusal_text(&args, l10n)
}

/// Why a file was not taken: `args.refusal` is the core's
/// `FileRefusalReason`, `name` the file's own and `limit` a count, or
/// megabytes. `None` for a reason this build does not know.
fn file_refusal_text(args: &BTreeMap<String, String>, l10n: &L10n) -> Option<String> {
    let name = args
        .get("name")
        .cloned()
        .unwrap_or_else(|| l10n.attachment_label());
    let limit = args
        .get("limit")
        .and_then(|l| l.parse::<i64>().ok())
        .unwrap_or_default();
    Some(match args.get("refusal")?.as_str() {
        "imagesNotTaken" => l10n.file_refusal_images_not_taken(),
        "modelReadsNoImages" => l10n.file_refusal_model_reads_no_images(),
        "imageModelTakesNoImages" => l10n.file_refusal_image_model_takes_no_images(),
        "pictureNeedsWords" => l10n.file_refusal_picture_needs_words(),
        "pdfNotTaken" => l10n.file_refusal_pdf_not_taken(),
        "tooManyImages" => l10n.file_refusal_too_many_images(limit),
        "tooManyFiles" => l10n.file_refusal_too_many_files(limit),
        "tooLargeTogether" => l10n.file_refusal_too_large_together(limit),
        "fileTooLarge" => l10n.file_refusal_file_too_large(&name, limit),
        "fileUnreadable" => l10n.file_refusal_file_unreadable(&name),
        "fileEmpty" => l10n.file_refusal_file_empty(&name),
        "fileUnsupported" => l10n.file_refusal_file_unsupported(&name),
        "tooManyPages" => l10n.file_refusal_too_many_pages(&name, limit),
        "unpacksTooLarge" => l10n.file_refusal_unpacks_too_large(&name, limit),
        "notUtf8" => l10n.file_refusal_not_utf8(&name),
        "fileLocked" => l10n.file_refusal_file_locked(&name),
        "tooMuchText" => l10n.file_refusal_too_much_text(),
        "tooMuchChatPdfText" => l10n.file_refusal_too_much_chat_pdf_text(),
        "attachedElsewhere" => l10n.file_refusal_attached_elsewhere(),
        "attachedForAnotherModel" => l10n.file_refusal_attached_for_another_model(&name),
        "notSentWithEdit" => l10n.file_refusal_not_sent_with_edit(&name),
        "uploadsNotAllowed" => l10n.file_refusal_uploads_not_allowed(),
        "notRegenerated" => l10n.file_refusal_not_regenerated(),
        _ => return None,
    })
}

/// [`file_refusal_text`] for a file of a queued message, to which nothing can be
/// attached again.
fn queued_file_refusal_text(args: &BTreeMap<String, String>, l10n: &L10n) -> Option<String> {
    if args.get("refusal").map(String::as_str) != Some("attachedForAnotherModel") {
        return file_refusal_text(args, l10n);
    }
    let name = (args.get("name").cloned()).unwrap_or_else(|| l10n.attachment_label());
    Some(l10n.queued_file_for_another_model(&name))
}

/// What is wrong with the attached file `name`, as its chip and its notice
/// say it; that it was not attached, for a reason this build does not know.
pub fn attached_file_refusal_text(
    reason: &str,
    name: &str,
    limit: Option<u64>,
    l10n: &L10n,
) -> String {
    let mut args = BTreeMap::from([
        ("refusal".to_string(), reason.to_string()),
        ("name".to_string(), name.to_string()),
    ]);
    args.extend(limit.map(|limit| ("limit".to_string(), limit.to_string())));
    file_refusal_text(&args, l10n).unwrap_or_else(|| l10n.desktop_attachment_failed(name))
}

/// `ids` (a JSON array) by their names in `models`, an unlisted one by
/// its id, as one phrase ("A, B and C"), and how many there are.
fn model_names(ids: Option<&str>, models: Option<&ModelList>, l10n: &L10n) -> (String, i64) {
    let ids: Vec<String> = ids
        .and_then(|ids| serde_json::from_str(ids).ok())
        .unwrap_or_default();
    names_of(&ids, models, l10n)
}

/// [`model_names`] of a list, as the list labels them: a connection's model can
/// be called as one of the server's own is.
pub(crate) fn names_of(ids: &[String], models: Option<&ModelList>, l10n: &L10n) -> (String, i64) {
    let mut names: Vec<String> = vec![];
    for id in ids {
        let name = models
            .and_then(|list| find_model(list, id))
            .map(|m| model_label(m).trim().to_string())
            .filter(|n| !n.is_empty())
            .unwrap_or_else(|| id.clone());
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

#[cfg(test)]
mod tests {
    use super::*;
    use crate::stores::chat::empty_queue;

    #[test]
    fn a_connections_model_is_told_from_the_servers_own_of_that_name() {
        let model = |id: &str, connection: Option<&str>| {
            serde_json::from_value(serde_json::json!({
                "id": id, "name": "Tide", "connection": connection,
            }))
            .unwrap()
        };
        let list = ModelList {
            models: vec![model("own", None), model("pier", Some("Pier"))],
            ..Default::default()
        };
        let named = |ids: &[&str]| {
            let ids: Vec<String> = ids.iter().map(|id| id.to_string()).collect();
            names_of(&ids, Some(&list), &L10n::new("en"))
        };
        assert_eq!(named(&["pier"]), ("Tide \u{b7} Pier".into(), 1));
        assert_eq!(named(&["own", "pier"]).1, 2);
    }

    /// Every code the core knows, in its shared cases.
    #[test]
    fn a_failed_request_says_the_cores_sentence_for_its_code() {
        use crate::l10n::key_index;
        use crate::shared_cases::file;
        for l10n in [L10n::new("en"), L10n::new("de")] {
            let of = |key: &str| l10n.message(key_index(key).unwrap()).to_string();
            for case in file("transcript/error_wording.json")["failures"]
                .as_array()
                .unwrap()
            {
                let at = |key: &str| case[key].as_str();
                let mut args = BTreeMap::from([
                    ("reason".to_string(), "answerFailure".to_string()),
                    ("failure".to_string(), at("code").unwrap().to_string()),
                    ("name".to_string(), "Home Ollama".to_string()),
                    ("detail".to_string(), "Bad state: synthetic".to_string()),
                ]);
                let mut want = of(at("key").unwrap());
                if let Some(words) = at("words") {
                    args.insert("words".into(), words.into());
                    want = format!("{want} {}", of("answerErrorServerSays"));
                    want = want.replace("{words}", words);
                }
                let want = want.replace("{name}", "Home Ollama");
                for action in [ChatAction::Send, ChatAction::Continue] {
                    let said =
                        action_failure_text(action, Some("answerFailure"), &args, None, &l10n);
                    assert_eq!(said, want, "{action:?} {}", at("code").unwrap());
                }
            }
        }
    }

    /// What each action says for what the daemon tells of its failure. The
    /// text for developers (`detail`) shows for none.
    #[test]
    fn an_action_says_why_it_failed_and_never_the_text_for_the_log() {
        let l10n = L10n::new("en");
        let general = l10n.desktop_action_failed();
        let https = l10n.server_takes_https_only();
        let refused = format!(
            "{} {}",
            l10n.answer_error_refused("Harbour"),
            l10n.answer_error_server_says("Harbour", "No tides today.")
        );
        let provider = l10n.answer_error_unreachable("The provider");
        let cases: &[(&[(&str, &str)], &str)] = &[
            (&[("reason", "httpsOnly")], &https),
            (
                &[("reason", "answerFailure"), ("failure", "httpsOnly")],
                &https,
            ),
            (
                &[
                    ("reason", "answerFailure"),
                    ("failure", "refused"),
                    ("name", "Harbour"),
                    ("words", "No tides today."),
                ],
                &refused,
            ),
            (
                &[("reason", "answerFailure"), ("failure", "unreachable")],
                &provider,
            ),
            (&[("reason", "settingsUnread")], &l10n.settings_unread()),
            (
                &[("reason", "openWebUiSignedOut")],
                &l10n.chat_backend_sign_in_required("Open WebUI"),
            ),
            (&[("model", "")], &l10n.chat_backend_model_unavailable()),
            // Nothing a person could use.
            (&[], &general),
            (&[("reason", "aLaterReason")], &general),
            (
                &[("reason", "answerFailure"), ("failure", "aLaterCode")],
                &general,
            ),
        ];
        // What comes for Compare Models is a send's.
        for action in [
            ChatAction::Send,
            ChatAction::Continue,
            ChatAction::Regenerate,
            ChatAction::Edit,
            ChatAction::Delete,
            ChatAction::Save,
            ChatAction::Queue,
            ChatAction::Queued,
        ] {
            for (args, want) in cases {
                let mut args: BTreeMap<String, String> = args
                    .iter()
                    .map(|(k, v)| (k.to_string(), v.to_string()))
                    .collect();
                args.insert("detail".into(), "Bad state: synthetic".into());
                let reason = args.get("reason").cloned();
                let said = action_failure_text(action, reason.as_deref(), &args, None, &l10n);
                assert_eq!(&said, want, "{action:?} {args:?}");
                // The code of a refusal that has words of its own adds none.
                if *want != general {
                    let code = ErrorCode::Offline;
                    assert_eq!(or_by_code(said, Some(&code), None, &l10n), **want);
                }
            }
        }
    }

    /// A branch the server refused says what it said; one the app has a sentence for
    /// says that alone.
    #[test]
    fn a_refused_branch_says_what_the_server_said() {
        let l10n = L10n::new("en");
        let said = |reason: &str| {
            let args = BTreeMap::from([
                ("reason".to_string(), reason.to_string()),
                ("name".to_string(), "Harbour".to_string()),
                ("detail".to_string(), "No tides today.".to_string()),
            ]);
            action_failure_text(ChatAction::Fork, Some(reason), &args, None, &l10n)
        };
        let words = l10n.answer_error_server_says("Harbour", "No tides today.");
        let failed = l10n.chat_fork_failed();
        assert_eq!(said("forkFailed"), format!("{failed}\n{words}"));
        assert_eq!(said("forkForbidden"), l10n.chat_fork_forbidden());
    }

    /// Continue Response refused for want of the account's settings says so;
    /// a reason this build does not know keeps the plain words.
    #[test]
    fn continue_says_why_it_was_not_asked_for() {
        let l10n = L10n::new("en");
        let said = |reason| {
            let args = BTreeMap::from([("reason".to_string(), String::from(reason))]);
            action_failure_text(ChatAction::Continue, Some(reason), &args, None, &l10n)
        };
        assert_eq!(said("settingsUnread"), l10n.settings_unread());
        assert_eq!(said("laterOn"), l10n.desktop_action_failed());
    }

    /// A failure with no reason of its own says what the code tells; words
    /// that say more than that it failed stay.
    #[test]
    fn a_plain_failure_says_what_its_code_tells() {
        let l10n = L10n::new("en");
        let plain = l10n.desktop_action_failed();
        let away = l10n.desktop_couldnt_reach_server();
        let changed = l10n.chat_data_controls_owner_changed();
        for (code, reason, want) in [
            (ErrorCode::ConnectionFailed, None, away.clone()),
            (ErrorCode::Offline, None, away.clone()),
            (
                ErrorCode::SessionExpired,
                None,
                l10n.desktop_sign_in_again_body(),
            ),
            (ErrorCode::SessionExpired, Some("account"), changed),
            (ErrorCode::ConnectionFailed, Some("account"), away),
            (ErrorCode::ServerError, None, plain.clone()),
        ] {
            let by_code = |said: String| or_by_code(said, Some(&code), reason, &l10n);
            assert_eq!(by_code(plain.clone()), want);
            let said = l10n.settings_unread();
            assert_eq!(by_code(said.clone()), said);
        }
        assert_eq!(or_by_code(plain.clone(), None, None, &l10n), plain);
    }

    /// A notice over the chat says what didn't work; a reason of its own stays.
    #[test]
    fn a_plain_failure_names_what_was_asked() {
        let l10n = L10n::new("en");
        let plain = l10n.desktop_action_failed();
        let said = |action| or_by_action(plain.clone(), action, &l10n);
        assert_eq!(said(ChatAction::Send), "“Send” didn't work. Try again.");
        assert_eq!(said(ChatAction::Delete), "The message wasn't deleted.");
        assert_eq!(
            said(ChatAction::Regenerate),
            "“Regenerate” didn't work. Try again."
        );
        assert_eq!(said(ChatAction::Queue), plain);
        let away = l10n.desktop_couldnt_reach_server();
        assert_eq!(or_by_action(away.clone(), ChatAction::Send, &l10n), away);
    }

    /// A chat kept on this computer, asked to go on with a server's model.
    #[test]
    fn a_chat_kept_here_says_which_models_it_takes() {
        let l10n = L10n::new("en");
        let reason = "directChatOtherModel";
        let args = BTreeMap::from([("reason".to_string(), reason.to_string())]);
        for action in [ChatAction::Send, ChatAction::Edit, ChatAction::Regenerate] {
            assert_eq!(
                action_failure_text(action, Some(reason), &args, None, &l10n),
                l10n.chat_stays_on_device_needs_direct_model(),
                "{action:?}"
            );
        }
    }

    /// The core's shared cases: the window has words for every reason.
    #[test]
    fn the_core_shared_backend_refusal_cases() {
        use crate::shared_cases::{cases, verdict};
        const FILE: &str = "transcript/backend_refusals.json";
        let l10n = L10n::new("en");
        let results = cases(FILE)
            .iter()
            .map(|case| {
                let args: BTreeMap<String, String> =
                    serde_json::from_value(case.take(&["args"])["args"].clone()).unwrap();
                let reason = args.get("reason").map(String::as_str);
                let said = if reason.is_some() {
                    tailscale_always_words(&args, &l10n).or_else(|| not_ready_text(reason, &l10n))
                } else {
                    let said = send_failure_text(&args, None, &l10n);
                    (said == l10n.chat_backend_model_unavailable()).then_some(said)
                };
                let said = said.map(|_| ()).ok_or_else(|| "has no words".to_string());
                (case.name.clone(), said)
            })
            .collect();
        verdict(FILE, results, &[]);
    }

    /// An answer that stopped retrying for the same reason says it in its
    /// banner, in place of the general words.
    #[test]
    fn a_queued_answer_says_why_it_stopped() {
        use crate::stores::chat::QueuedState;
        use crate::views::chat::rows::queued_words;
        let l10n = L10n::new("en");
        let line = |error_type: Option<&str>| {
            let queued = conduit_protocol::QueuedCompletionDto {
                failed: true,
                error_type: error_type.map(str::to_string),
                ..Default::default()
            };
            queued_words(
                QueuedState::of(&queued),
                &l10n,
                crate::views::proxy_sign_in_again::Way::Again,
            )
            .1
        };
        assert_eq!(line(Some("settingsUnread")), l10n.settings_unread());
        assert_eq!(line(Some("laterOn")), l10n.desktop_queued_failed_message());
        assert_eq!(line(None), l10n.desktop_queued_failed_message());
    }

    /// The core's shared cases, as the daemon carries a refusal.
    #[test]
    fn the_core_shared_file_refusal_cases() {
        use crate::shared_cases::{cases, same, str_at, verdict};
        const FILE: &str = "transcript/file_refusals.json";
        let l10n = L10n::new("en");
        let results = cases(FILE)
            .iter()
            .map(|case| {
                let f = case.take(&["reason", "file", "limit", "expected"]);
                let mut args = BTreeMap::from([
                    ("reason".to_string(), "fileRefused".to_string()),
                    (
                        "refusal".to_string(),
                        str_at(f, "reason").unwrap().to_string(),
                    ),
                ]);
                if let Some(name) = str_at(f, "file") {
                    args.insert("name".into(), name.into());
                }
                if let Some(limit) = f.get("limit") {
                    args.insert("limit".into(), limit.to_string());
                }
                (
                    case.name.clone(),
                    same(
                        send_failure_text(&args, None, &l10n),
                        str_at(f, "expected").unwrap().to_string(),
                    ),
                )
            })
            .collect();
        verdict(FILE, results, &[]);
    }

    #[test]
    fn a_queues_refused_file_is_said_here_and_an_unknown_reason_in_the_sends_words() {
        let l10n = L10n::new("pl");
        let said = |args: &[(&str, &str)]| {
            let mut queue = empty_queue("c1".into());
            queue.refusal = Some("Sent as text".into());
            queue.refusal_args = Some(
                args.iter()
                    .map(|(k, v)| (k.to_string(), v.to_string()))
                    .collect(),
            );
            queue_refusal_text(&queue, &l10n)
        };
        assert_eq!(
            said(&[
                ("reason", "fileRefused"),
                ("refusal", "fileTooLarge"),
                ("name", "tides.txt"),
                ("limit", "8"),
            ]),
            l10n.file_refusal_file_too_large("tides.txt", 8)
        );
        // Nothing can be attached to a queued message again.
        let other = [
            ("reason", "fileRefused"),
            ("refusal", "attachedForAnotherModel"),
            ("name", "tides.txt"),
        ];
        let choose = l10n.queued_file_for_another_model("tides.txt");
        assert_eq!(said(&other), choose);
        let args = BTreeMap::from(other.map(|(k, v)| (k.to_string(), v.to_string())));
        let send_now =
            action_failure_text(ChatAction::Queue, Some("fileRefused"), &args, None, &l10n);
        assert_eq!(send_now, choose);
        assert_eq!(
            said(&[("reason", "fileRefused"), ("refusal", "aLaterReason")]),
            "Sent as text"
        );
        assert_eq!(said(&[("reason", "aLaterKind")]), "Sent as text");
        assert_eq!(
            said(&[("reason", "directChatOtherModel")]),
            l10n.chat_stays_on_device_needs_direct_model()
        );
        assert_eq!(
            said(&[("reason", "modelsUnread")]),
            l10n.voice_call_models_unread()
        );
        assert_eq!(
            said(&[("reason", "temporaryChatCannotGoOn")]),
            l10n.temporary_chat_cannot_go_on()
        );
        assert_eq!(
            said(&[
                ("reason", "earlierMessagesNotSent"),
                ("agreement", "up-to-m4"),
                ("model", "Kestrel"),
                ("server", "Harbour"),
            ]),
            l10n.earlier_messages_message("Kestrel", "Harbour")
        );
        assert_eq!(
            said(&[("model", "")]),
            l10n.chat_backend_model_unavailable()
        );
    }
}
