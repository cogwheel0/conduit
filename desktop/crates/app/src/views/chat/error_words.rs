//! What an answer's error says: the app's words for why it failed, else the
//! server's own; and what any other refusal says. Plain text everywhere it goes: a server's words are never
//! markdown or a link.

use conduit_protocol::{MessageBlockDto, RpcError};

use crate::l10n::L10n;
use crate::views::chat_pane::send_refusal::block_file_refusal_text;
use crate::views::words::{apple_error_text, refused_block};

/// What an error block says: the app's sentence for its type, with what the
/// server said on a second line, else the stored words, or a plain sentence.
pub fn error_text(block: &MessageBlockDto, l10n: &L10n) -> String {
    let typed = match block.r#type.as_deref() {
        Some("directToolsUnsupported") => Some(l10n.direct_model_tools_unsupported()),
        Some("directTooManyImages") => Some(l10n.direct_model_too_many_images()),
        Some("directToolLoopNoAnswer") => Some(l10n.direct_tool_loop_no_answer()),
        Some("replyStillRunning") => Some(l10n.chat_data_controls_response_running()),
        // A polling-only server may still be writing it (the core's English
        // stays out of the window).
        Some("heldReplyStillRunning") => Some(l10n.held_reply_still_running()),
        // A message the send refused while preparing it: nothing went out,
        // and the question stays in the chat for Try Again.
        Some("messageNotSent") => Some(l10n.desktop_channel_send_failed()),
        Some("settingsUnread") => Some(l10n.settings_unread()),
        // A relay to one of the user's Tether devices that failed.
        Some("tetherInterrupted") => Some(l10n.tether_relay_interrupted()),
        Some("tetherUnavailable") => Some(l10n.tether_relay_unavailable()),
        Some("tetherBusy") => Some(l10n.tether_relay_busy()),
        Some(t) => match t.strip_prefix("failure.") {
            Some(code) => failure_text(code, block, l10n),
            None => refused_block(t, l10n)
                .or_else(|| apple_error_text(t, l10n))
                // A file the message's model did not take.
                .or_else(|| block_file_refusal_text(t, block, l10n)),
        },
        None => None,
    };
    typed.unwrap_or_else(|| {
        block
            .error
            .clone()
            .filter(|e| !e.trim().is_empty())
            .unwrap_or_else(|| l10n.desktop_something_went_wrong())
    })
}

/// The sentence for `code` (the core's `AnswerErrorCode`), naming the
/// connection. None for a code of a newer daemon.
fn failure_text(code: &str, block: &MessageBlockDto, l10n: &L10n) -> Option<String> {
    let name = &(block.error_name.clone()).unwrap_or_else(|| l10n.answer_error_provider());
    let sentence = match code {
        "unreachable" => l10n.answer_error_unreachable(name),
        "timedOut" => l10n.answer_error_timed_out(name),
        "cutOff" => l10n.answer_error_cut_off(),
        "keyRejected" => l10n.answer_error_key_rejected(name),
        "signedOut" => l10n.answer_error_signed_out(name),
        "noCredit" => l10n.answer_error_no_credit(),
        "tooManyRequests" => l10n.answer_error_too_many_requests(name),
        "dailyLimit" => l10n.answer_error_daily_limit(name),
        "serverProblem" => l10n.answer_error_server_problem(name),
        "refused" => l10n.answer_error_refused(name),
        "modelUnavailable" => l10n.answer_error_model_unavailable(name),
        "imageModelUnavailable" => l10n.answer_error_image_model_unavailable(name),
        "chatTooLong" => l10n.answer_error_chat_too_long(),
        "declined" => l10n.answer_error_declined(name),
        "unreadable" => l10n.answer_error_unreadable(name),
        "toolServer" => l10n.answer_error_tool_server(name),
        "tooManyTools" => l10n.answer_error_too_many_tools(),
        "optionsConflict" => l10n.answer_error_options_conflict(),
        "accountBlocked" => l10n.answer_error_account_blocked(name),
        "httpsOnly" => l10n.server_takes_https_only(),
        "hermesReadOnly" => l10n.answer_error_hermes_read_only(),
        "hermesChatGone" => l10n.answer_error_hermes_chat_gone(),
        "hermesUnsure" => l10n.answer_error_hermes_unsure(),
        "hermesTooOld" => l10n.answer_error_hermes_too_old(),
        "hermesSavedMessage" => l10n.answer_error_hermes_saved_message(),
        "unknown" => l10n.answer_error_unknown(),
        _ => return None,
    };
    Some(with_server_words(
        sentence,
        Some(name),
        block.server_words.as_deref(),
        l10n,
    ))
}

/// `sentence`, what did not work in the app's words, with what the server
/// called `name` said on a line of its own.
pub fn with_server_words(
    sentence: String,
    name: Option<&str>,
    words: Option<&str>,
    l10n: &L10n,
) -> String {
    let said = words.filter(|words| !words.trim().is_empty()).map(|words| {
        let name = name.map_or_else(|| l10n.answer_error_provider(), str::to_string);
        l10n.answer_error_server_says(&name, words)
    });
    std::iter::once(sentence)
        .chain(said)
        .map(|line| capitalized(&line))
        .collect::<Vec<_>>()
        .join("\n")
}

/// [`with_server_words`] for a call the server refused.
pub fn refusal_text(sentence: String, error: &RpcError, l10n: &L10n) -> String {
    let arg = |key: &str| error.args.get(key).map(String::as_str);
    with_server_words(sentence, arg("name"), arg("detail"), l10n)
}

/// `line` starting with a capital, as the core's English does: it may start
/// with a word ("the provider") in place of a name.
fn capitalized(line: &str) -> String {
    let mut chars = line.chars();
    chars.next().map_or_else(String::new, |first| {
        first.to_uppercase().chain(chars).collect()
    })
}
