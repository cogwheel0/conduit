use conduit_protocol::{MessageStatusDto, StatusPhrase};

use super::*;
use crate::stores::chat::empty_block;
use crate::views::words::apple_error_text;

/// A finished answer whose paced text is still being released has no
/// Run: the drain crosses the chunk threshold, after which the same
/// block is in another stretch. Once released, every stretch has Run.
#[gpui_kit::test]
fn a_finished_answer_still_releasing_its_text_offers_no_run(cx: &mut gpui_kit::TestAppContext) {
    use super::super::markdown::CHUNK_MIN;
    cx.update(crate::views::test_globals);
    let daemon = crate::stores::rpc::fake::FakeDaemon::new();
    let store = cx.new(|cx| {
        crate::stores::chat::ChatStore::new(
            daemon.rpc(),
            std::rc::Rc::new(|_, _| {}),
            "c1".into(),
            cx,
        )
    });
    let host = super::super::rows::RowHost {
        store: store.downgrade(),
        pane: super::super::rows::RowSink::None,
        server_id: None,
        composer: None,
    };
    let filler = "A plain sentence about the kiln log.\n\n".repeat(CHUNK_MIN / 30);
    let md = format!("```python\nprint(1)\n```\n\n{filler}{filler}");
    let item = crate::stores::chat::RowItem {
        key: "a1".into(),
        role: crate::stores::chat::Role::Assistant,
        stored: true,
        ..Default::default()
    };
    let vcx = cx.add_empty_window();
    let row = vcx.update(|_, cx| {
        cx.new(|_| super::super::rows::AssistantRow::new(host, item, Default::default()))
    });
    let t0 = std::time::Instant::now();
    let id = store.entity_id();
    row.update(vcx, |r, _| {
        // Finished, with a pace begun while it streamed.
        r.paces.insert(0, super::super::pace::Pace::new(&md, 1, t0));
        let (shown, paced, pending) = r.shown_text(0, &md, true, t0, false);
        assert!(paced && pending);
        assert_eq!(stable_chunks(shown).len(), 1);
        assert_eq!(run_part_for(false, pending, id, "text0".into()), None);

        let later = t0 + std::time::Duration::from_secs(600);
        let (shown, _, pending) = r.shown_text(0, &md, true, later, false);
        assert!(!pending);
        assert!(stable_chunks(shown).len() > 1);
        assert!(run_part_for(false, pending, id, "text0.0".into()).is_some());
    });
}

/// A paced answer that is still streaming keeps its open diagram fence
/// as code; only a finished message's diagram is drawn as final.
#[test]
fn pacing_never_makes_a_streaming_answers_diagram_final() {
    // Still streaming, paced: nothing held back, but still live.
    assert_eq!(text_mode(true, true), (false, true));
    // Still streaming, not paced: held back, live.
    assert_eq!(text_mode(true, false), (true, true));
    // Finished: final.
    assert_eq!(text_mode(false, false), (false, false));
    assert_eq!(text_mode(false, true), (false, false));
}

#[test]
fn a_held_reply_on_a_polling_only_server_is_worded_here() {
    let l10n = L10n::new("en");
    let mut block = empty_block(MessageBlockKind::Error);
    block.error = Some("The server is still working on it (core's own English).".into());
    block.r#type = Some("heldReplyStillRunning".into());
    assert_eq!(error_text(&block, &l10n), l10n.held_reply_still_running());
}

/// The core's shared cases for an error's words, in German, so that stored
/// English shows. The services name most of them by a type
/// (`MessageBlockDto.type`); the block here has that type.
#[test]
fn the_core_shared_error_wording_cases() {
    use crate::shared_cases::{cases, same, str_at, verdict};
    const FILE: &str = "transcript/error_wording.json";
    let l10n = L10n::new("de");
    let english = L10n::new("en");
    let results = cases(FILE)
        .iter()
        .map(|case| {
            let f = case.take(&["error", "expected"]);
            let content = f["error"].as_object().and_then(|e| str_at(e, "content"));
            let (kind, words) = match str_at(f, "expected").unwrap() {
                "directModelToolsUnsupported" => (
                    Some("directToolsUnsupported"),
                    l10n.direct_model_tools_unsupported(),
                ),
                "heldReplyStillRunning" => (
                    Some("heldReplyStillRunning"),
                    l10n.held_reply_still_running(),
                ),
                "channelSendError" => (Some("messageNotSent"), l10n.desktop_channel_send_failed()),
                "settingsUnread" => (Some("settingsUnread"), l10n.settings_unread()),
                "tetherRelayInterrupted" => {
                    (Some("tetherInterrupted"), l10n.tether_relay_interrupted())
                }
                "tetherRelayUnavailable" => {
                    (Some("tetherUnavailable"), l10n.tether_relay_unavailable())
                }
                "tetherRelayBusy" => (Some("tetherBusy"), l10n.tether_relay_busy()),
                "tailscaleAlwaysNotConnected" => (
                    Some("tailscaleAlwaysNotConnected"),
                    l10n.tailscale_always_not_connected(),
                ),
                "tailscaleAlwaysNotInBuild" => (
                    Some("tailscaleAlwaysNotInBuild"),
                    l10n.tailscale_always_not_in_build(),
                ),
                "tailscaleAlwaysNoRoute" => (
                    Some("tailscaleAlwaysNoRoute"),
                    l10n.tailscale_always_no_route(),
                ),
                "tailscaleNotAllowed" => {
                    (Some("tailscaleNotAllowed"), l10n.tailscale_not_allowed())
                }
                "savedServersUnread" => (Some("savedServersUnread"), l10n.saved_servers_unread()),
                // Read back by its English sentence, so that is held here too.
                "fileRefused" => [
                    (
                        "attachedElsewhere",
                        english.file_refusal_attached_elsewhere(),
                        l10n.file_refusal_attached_elsewhere(),
                    ),
                    (
                        "notRegenerated",
                        english.file_refusal_not_regenerated(),
                        l10n.file_refusal_not_regenerated(),
                    ),
                    (
                        "tooManyImages",
                        english.file_refusal_too_many_images(4),
                        l10n.file_refusal_too_many_images(4),
                    ),
                    (
                        "fileTooLarge",
                        english.file_refusal_file_too_large("tides.pdf", 8),
                        l10n.file_refusal_file_too_large("tides.pdf", 8),
                    ),
                ]
                .into_iter()
                .find(|(_, stored, _)| content == Some(stored))
                .map(|(kind, _, words)| (Some(kind), words))
                .unwrap_or_else(|| panic!("{} is new: give its reason", case.name)),
                "directModelTooManyImages" => (
                    Some("directTooManyImages"),
                    l10n.direct_model_too_many_images(),
                ),
                "directToolLoopNoAnswer" => (
                    Some("directToolLoopNoAnswer"),
                    l10n.direct_tool_loop_no_answer(),
                ),
                "chatDataControlsResponseRunning" => (
                    Some("replyStillRunning"),
                    l10n.chat_data_controls_response_running(),
                ),
                "serverText" => (None, content.unwrap().to_string()),
                "generic" => (None, l10n.desktop_something_went_wrong()),
                other => panic!("{other} is new: say what the Mac shows for it"),
            };
            let mut block = empty_block(MessageBlockKind::Error);
            block.error = content.map(str::to_string);
            block.r#type = kind.map(str::to_string);
            match kind {
                Some("tooManyImages") => block.error_limit = Some(4),
                Some("fileTooLarge") => {
                    block.error_name = Some("tides.pdf".into());
                    block.error_limit = Some(8);
                }
                _ => {}
            }
            (case.name.clone(), same(error_text(&block, &l10n), words))
        })
        .collect();
    verdict(FILE, results, ERROR_WORDING_DIFFERENCES);
}

/// Cases on which the desktop differs from the core, on purpose.
const ERROR_WORDING_DIFFERENCES: &[(&str, &str)] = &[(
    "kept odd case: whitespace content is shown as it is, not as the generic sentence",
    "the desktop says the plain sentence for an error of spaces alone",
)];

/// The core's sentence for each code an answer's error stores, from the
/// German strings, with what the server said on a line of its own; the stored
/// words for a code this window does not know.
#[test]
fn the_core_shared_failure_cases() {
    use crate::shared_cases::{file, same, str_at, verdict};
    const FILE: &str = "transcript/error_wording.json";
    const NAME: &str = "home Ollama";
    let l10n = L10n::new("de");
    let strings: serde_json::Value = serde_json::from_str(
        &std::fs::read_to_string(
            std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../../../lib/l10n/app_de.arb"),
        )
        .unwrap(),
    )
    .unwrap();
    let said = |key: &str, words: &str| {
        let line = strings[key].as_str().unwrap();
        let named = line.replace("{words}", words).replace("{name}", NAME);
        named.replacen(
            "home",
            if named.starts_with("home") {
                "Home"
            } else {
                "home"
            },
            1,
        )
    };
    let cases = file(FILE);
    let results = cases["failures"]
        .as_array()
        .unwrap()
        .iter()
        .map(|case| {
            let case = case.as_object().unwrap();
            let code = str_at(case, "code").unwrap();
            let mut block = empty_block(MessageBlockKind::Error);
            block.error = Some("The stored English.".into());
            block.r#type = Some(format!("failure.{code}"));
            block.error_name = Some(NAME.into());
            block.server_words = str_at(case, "words").map(str::to_string);
            let mut want = said(str_at(case, "key").unwrap(), "");
            if let Some(words) = str_at(case, "words") {
                want = format!("{want}\n{}", said("answerErrorServerSays", words));
            }
            (code.to_string(), same(error_text(&block, &l10n), want))
        })
        .collect();
    verdict(FILE, results, &[]);
    // A provider of no known kind, without a name.
    let mut unnamed = empty_block(MessageBlockKind::Error);
    unnamed.r#type = Some("failure.unreachable".into());
    for (language, start) in [("en", "The provider "), ("de", "„Anbieter“ ")] {
        let said = error_text(&unnamed, &L10n::new(language));
        assert!(said.starts_with(start), "{said}");
    }
    let newer = cases["unknownFailure"].as_object().unwrap();
    let mut block = empty_block(MessageBlockKind::Error);
    block.error = str_at(newer, "content").map(str::to_string);
    block.r#type = Some(format!("failure.{}", str_at(newer, "code").unwrap()));
    assert_eq!(Some(error_text(&block, &l10n)), block.error);
}

#[test]
fn a_file_an_answer_was_refused_for_is_worded_here() {
    let l10n = L10n::new("pl");
    let mut block = empty_block(MessageBlockKind::Error);
    block.error = Some("As stored".into());
    block.r#type = Some("tooMuchText".into());
    assert_eq!(error_text(&block, &l10n), l10n.file_refusal_too_much_text());
    block.r#type = Some("tooMuchChatPdfText".into());
    assert_eq!(
        error_text(&block, &l10n),
        l10n.file_refusal_too_much_chat_pdf_text()
    );
    block.r#type = Some("aLaterReason".into());
    assert_eq!(error_text(&block, &l10n), "As stored");
}

#[test]
fn a_failed_relay_to_a_users_device_is_worded_here() {
    let l10n = L10n::new("en");
    for (kind, words) in [
        ("tetherInterrupted", l10n.tether_relay_interrupted()),
        ("tetherUnavailable", l10n.tether_relay_unavailable()),
        ("tetherBusy", l10n.tether_relay_busy()),
    ] {
        let mut block = empty_block(MessageBlockKind::Error);
        block.error = Some("Tether's own English, from the server.".into());
        block.r#type = Some(kind.into());
        assert_eq!(error_text(&block, &l10n), words);
    }
}

#[test]
fn inline_images_keep_their_proportions_and_never_grow() {
    // The showcase chart: 960 × 480 fits the width.
    assert_eq!(fit_image(960., 480.), (480., 240.));
    // A tall screenshot fits the height.
    assert_eq!(fit_image(400., 1600.), (100., 400.));
    // A small image keeps its size.
    assert_eq!(fit_image(120., 80.), (120., 80.));
    assert_eq!(fit_image(0., 80.), (0., 0.));
}

#[test]
fn images_are_named_in_words_not_by_their_file_name() {
    assert_eq!(image_label("high-water.png").as_deref(), Some("High water"));
    assert_eq!(
        image_label("tide_chart 2026.jpeg").as_deref(),
        Some("Tide chart 2026")
    );
    // A name that is no words keeps the generic label.
    assert_eq!(image_label("3f9a2c7e4b1d.png"), None);
    assert_eq!(image_label("0042.png"), None);
    assert_eq!(
        image_label("c3d1e8a0-77aa-4f2b-9d1e-2b7c0f5e9a11.webp"),
        None
    );
}

/// A label the server stored heads a call as written; a sub-agent's task
/// keeps the model's own casing; core's "Sub-agent" is said in the
/// user's language; a tool id is still read as words.
#[test]
fn a_tool_call_goes_by_its_label_else_its_name() {
    let de = L10n::new("de");
    let call = |name: &str, label: Option<&str>, name_is_title: bool| {
        tool_title(
            &ToolCallDto {
                name: name.into(),
                result: "{}".into(),
                done: true,
                label: label.map(Into::into),
                name_is_title,
                ..Default::default()
            },
            &de,
        )
    };
    let used = |name: &str, label: Option<&str>| call(name, label, false);
    // A sub-agent's title is the model's own: never recased, even when
    // it looks like a tool's id.
    for title in ["iOS", "read_logs", "Count harbour markers"] {
        assert_eq!(call(title, None, true), de.desktop_tool_used(title));
    }
    assert_eq!(
        call(SUB_AGENT_TOOL_NAME, None, true),
        de.desktop_tool_used(&de.desktop_sub_agent())
    );
    // A name not marked as a title is read as a tool's id.
    assert_eq!(
        used("delegate_task", None),
        de.desktop_tool_used("Delegate Task")
    );
    assert_eq!(
        used("get_current_timestamp", Some("Checked the clock")),
        "Checked the clock"
    );
    assert_eq!(
        used("Count harbour markers", None),
        de.desktop_tool_used("Count harbour markers")
    );
    assert_eq!(
        used("get_current_timestamp", None),
        de.desktop_tool_used("Get Current Timestamp")
    );
    assert_eq!(
        used("get_current_timestamp", Some("  ")),
        de.desktop_tool_used("Get Current Timestamp")
    );
}

/// An interpreter run read from the server's output says it failed as
/// an execution does; one whose output was not read never does.
#[test]
fn an_interpreter_run_that_failed_says_so() {
    let l10n = L10n::new("en");
    let mut b = empty_block(MessageBlockKind::CodeInterpreter);
    assert_eq!(code_title(&b, &l10n), l10n.desktop_ran_code());
    b.is_error = Some(true);
    assert_eq!(code_title(&b, &l10n), l10n.desktop_code_failed());
    b.is_error = Some(false);
    b.pending = Some(true);
    assert_eq!(code_title(&b, &l10n), l10n.desktop_running_code());
}

/// A message's `data:` pictures are decoded once, in its files' order,
/// for both the viewer and the tile; nothing else is decoded.
#[test]
fn data_pictures_are_decoded_once_each() {
    let picture = |data_url: Option<&str>, image: bool| ChatFileDto {
        id: None,
        name: "chart".into(),
        image,
        content_type: None,
        data_url: data_url.map(Into::into),
        in_chat: None,
        library_kind: None,
        terminal: None,
    };
    let decoded = super::pictures::decoded_pictures(&[
        picture(Some("data:image/png;base64,AAAA"), true),
        picture(Some("data:image/png;base64,AAAA"), false),
        picture(None, true),
        picture(Some("data:text/plain;base64,AAAA"), true),
    ]);
    assert_eq!(
        decoded.iter().map(Option::is_some).collect::<Vec<_>>(),
        [true, false, false, false]
    );
}

/// A picture that the chat holds is read from it, for that chat alone, and any
/// other file from the account's server.
#[test]
fn a_file_is_read_from_whoever_holds_it() {
    let file = |id: Option<&str>, picture: Option<&str>| ChatFileDto {
        id: id.map(Into::into),
        name: "heron.png".into(),
        image: true,
        content_type: None,
        data_url: None,
        in_chat: picture.map(|name| conduit_protocol::ChatPictureDto {
            name: name.into(),
            size: 9,
        }),
        library_kind: None,
        terminal: None,
    };
    let of = FilesOf {
        server: Some("harbour"),
        chat: Some("pier"),
        store: None,
    };
    let held = of.file(&file(None, Some("9-0a"))).unwrap();
    assert_eq!(held, FileRef::in_chat("pier", "9-0a"));
    assert_eq!(held.chat(), Some("pier"));
    let on_server = of.file(&file(Some("f1"), None)).unwrap();
    assert_eq!(on_server.chat(), None);
    assert_eq!(on_server.server_id, "harbour");
    let nowhere = FilesOf::default();
    assert_eq!(nowhere.file(&file(None, Some("9-0a"))), None);
    assert_eq!(nowhere.file(&file(Some("f1"), None)), None);
}

/// A compaction inside an answer reads by where it stands, as its
/// header and its spoken label.
#[test]
fn a_compaction_reads_by_where_it_stands() {
    use super::super::compaction::Stage;
    let l10n = L10n::new("en");
    let t = conduit_components::theme::ConduitTheme::new(
        "conduit",
        false,
        conduit_components::theme::DesignPrefs::default(),
        gpui_kit::black(),
    );
    let mut b = empty_block(MessageBlockKind::Compaction);
    b.done = Some(true);
    assert_eq!(compaction_stage(&b), Stage::Done);
    assert_eq!(
        block_header(&b, &l10n, &t),
        Some(l10n.desktop_context_compacted())
    );
    b.pending = Some(true);
    assert_eq!(compaction_stage(&b), Stage::Running);
    assert_eq!(
        block_header(&b, &l10n, &t),
        Some(l10n.desktop_compacting_context())
    );
    b.pending = Some(false);
    b.is_error = Some(true);
    assert_eq!(compaction_stage(&b), Stage::Failed);
    assert_eq!(
        block_header(&b, &l10n, &t),
        Some(l10n.desktop_context_compaction_failed())
    );
}

#[test]
fn reasoning_headers_follow_the_title_kind() {
    let l10n = L10n::new("en");
    let mut b = empty_block(MessageBlockKind::Reasoning);
    b.title = Some(ReasoningTitle::ThoughtFor);
    b.duration_seconds = Some(8);
    assert_eq!(reasoning_title(&b, &l10n), "Thought for 8 seconds");
    b.duration_seconds = Some(0);
    assert_eq!(reasoning_title(&b, &l10n), "Thought for less than a second");
    b.duration_seconds = Some(150);
    assert_eq!(reasoning_title(&b, &l10n), "Thought for 3 minutes");
    b.title = Some(ReasoningTitle::Thinking);
    assert_eq!(reasoning_title(&b, &l10n), "Thinking…");
    b.title = Some(ReasoningTitle::Summary);
    b.summary = Some("Checked the units".into());
    assert_eq!(reasoning_title(&b, &l10n), "Checked the units");
    let de = L10n::new("de");
    b.title = Some(ReasoningTitle::ThoughtFor);
    b.duration_seconds = Some(1);
    assert_eq!(reasoning_title(&b, &de), "Gedacht für 1 Sekunde");
}

/// What core hands out as a code is worded in every language: the
/// status lines, Apple's failures, the call refusals and the Hermes
/// cadences.
#[test]
fn core_words_read_in_every_language() {
    use conduit_protocol::{CallRefusal, HermesCadenceDto, HermesCadenceKind};

    use crate::views::chat::call::refusal_text;
    use crate::views::panes::hermes_jobs::cadence_text;

    let status = |phrase, count: Option<i64>, query: Option<&str>| MessageStatusDto {
        description: "server words".into(),
        phrase: Some(phrase),
        tool: Some("write_file".into()),
        count,
        query: query.map(String::from),
        action: None,
        done: true,
        queries: vec![],
        links: vec![],
        details: vec![],
    };
    let statuses = [
        status(StatusPhrase::KnowledgeSearch, None, Some("tide tables")),
        status(StatusPhrase::Searching, None, None),
        status(StatusPhrase::Querying, None, None),
        status(StatusPhrase::SourcesRetrieved, Some(0), None),
        status(StatusPhrase::SourcesRetrieved, Some(1), None),
        status(StatusPhrase::SourcesRetrieved, Some(4), None),
        status(StatusPhrase::Processing, None, None),
        status(StatusPhrase::HermesToolFailed, None, None),
    ];
    let apple = [
        "appleUnavailable.systemTooOld",
        "appleUnavailable.deviceNotEligible",
        "appleUnavailable.appleIntelligenceNotEnabled",
        "appleUnavailable.modelNotReady",
        "appleUnavailable.notOffered",
        "appleUnavailable.other",
        "appleFailure.contextExceeded",
        "appleFailure.notReady",
        "appleFailure.guardrail",
        "appleFailure.refusal",
        "appleFailure.unsupported",
        "appleFailure.decoding",
        "appleFailure.busy",
        "appleFailure.timedOut",
        "appleFailure.invalidRequest",
        "appleFailure.invalidSchema",
        "appleFailure.invalidToolSchema",
        "appleFailure.invalidStream",
        "appleFailure.failed",
    ];
    let refusals = [
        CallRefusal::ModelRequired,
        CallRefusal::HermesLoading,
        CallRefusal::HermesUnavailable,
        CallRefusal::DirectUnavailable,
        CallRefusal::SignInRequired,
        CallRefusal::BackendUnsupported,
    ];
    let cadence = |kind, every: Option<i64>, minute: Option<i64>, weekday, day| HermesCadenceDto {
        kind,
        every,
        hour: Some(17),
        minute,
        weekday,
        day,
    };
    let cadences = [
        cadence(HermesCadenceKind::None, None, None, None, None),
        cadence(HermesCadenceKind::EveryMinute, None, None, None, None),
        cadence(HermesCadenceKind::EveryMinutes, Some(15), None, None, None),
        cadence(HermesCadenceKind::EveryHour, None, Some(0), None, None),
        cadence(HermesCadenceKind::EveryHour, None, Some(5), None, None),
        cadence(HermesCadenceKind::EveryHours, Some(6), Some(0), None, None),
        cadence(HermesCadenceKind::EveryHours, Some(6), Some(30), None, None),
        cadence(HermesCadenceKind::Daily, None, Some(45), None, None),
        cadence(HermesCadenceKind::Weekdays, None, Some(45), None, None),
        cadence(HermesCadenceKind::Weekends, None, Some(45), None, None),
        cadence(HermesCadenceKind::Weekly, None, Some(45), Some(4), None),
        cadence(HermesCadenceKind::Monthly, None, Some(45), None, Some(22)),
    ];
    let said = |l: &L10n| -> Vec<String> {
        let mut out: Vec<String> = statuses.iter().map(|s| status_text(s, l)).collect();
        out.extend(apple.iter().map(|k| apple_error_text(k, l).expect(k)));
        out.extend(refusals.iter().map(|r| refusal_text(*r, l).expect("known")));
        out.extend(cadences.iter().map(|c| cadence_text(c, l).expect("known")));
        out
    };
    let en = said(&L10n::new("en"));
    // The phone's (core's) English, word for word.
    for (got, want) in en.iter().zip([
        "Searching Knowledge for “tide tables”",
        "Searching",
        "Querying",
        "No sources found",
        "Retrieved 1 source",
        "Retrieved 4 sources",
        "Processing",
        "Failed write_file",
    ]) {
        assert_eq!(got, want);
    }
    let english_cadences = &en[en.len() - cadences.len()..];
    assert_eq!(english_cadences[2], "Every 15 minutes");
    assert_eq!(english_cadences[4], "Every hour at :05");
    assert_eq!(english_cadences[6], "Every 6 hours at :30");
    assert!(english_cadences[10].starts_with("Every Thursday at "));
    assert!(english_cadences[11].starts_with("Monthly on the 22nd at "));
    for locale in crate::l10n::LOCALES.iter().filter(|l| **l != "en") {
        let words = said(&L10n::new(locale));
        for (i, (got, english)) in words.iter().zip(&en).enumerate() {
            assert!(!got.trim().is_empty(), "{locale} #{i}");
            assert!(!got.contains('{'), "{locale} #{i}: {got}");
            assert_ne!(got, english, "{locale} #{i} is still English");
        }
    }
    // No phrase, or one without what it needs, keeps the server's words.
    let no_query = status(StatusPhrase::KnowledgeSearch, None, None);
    assert_eq!(status_text(&no_query, &L10n::new("de")), "server words");
    let tool = MessageStatusDto {
        tool: Some("Ferry desk".into()),
        ..status(StatusPhrase::ToolLeftOut, None, None)
    };
    let without = L10n::new("de").tool_sign_in_message_sent_without("Ferry desk");
    assert_eq!(status_text(&tool, &L10n::new("de")), without);
    let signed_in = MessageStatusDto {
        phrase: Some(StatusPhrase::SentWithoutTool),
        ..tool
    };
    let without = L10n::new("de").tool_message_sent_without("Ferry desk");
    assert_eq!(status_text(&signed_in, &L10n::new("de")), without);
    let bare = MessageStatusDto {
        phrase: None,
        description: "Searched the web".into(),
        ..status(StatusPhrase::Searching, None, None)
    };
    assert_eq!(status_text(&bare, &L10n::new("de")), "Searched the web");
    // The window draws no details: the line of a failed tool ends with why.
    let failed = MessageStatusDto {
        description: "Failed write_file: No room".into(),
        ..status(StatusPhrase::HermesToolFailed, None, None)
    };
    assert_eq!(
        status_text(&failed, &L10n::new("de")),
        "write_file fehlgeschlagen: No room"
    );
    assert_eq!(apple_error_text("serverOverloaded", &L10n::new("de")), None);
}

#[test]
fn status_rows_read_the_last_line_or_the_tool_summary() {
    let l10n = L10n::new("en");
    let mut b = empty_block(MessageBlockKind::Status);
    b.statuses = Some(vec![
        conduit_protocol::MessageStatusDto {
            description: "Searching the web".into(),
            phrase: None,
            tool: None,
            count: None,
            query: None,
            action: None,
            done: true,
            queries: vec![],
            links: vec![],
            details: vec![],
        },
        conduit_protocol::MessageStatusDto {
            description: "Read 3 pages".into(),
            phrase: None,
            tool: None,
            count: None,
            query: None,
            action: None,
            done: true,
            queries: vec![],
            links: vec![],
            details: vec![],
        },
    ]);
    assert_eq!(status_line(&b, &l10n).as_deref(), Some("Read 3 pages"));
    b.summary = Some("terminal (2), search".into());
    b.pending = Some(true);
    assert_eq!(
        status_line(&b, &l10n).as_deref(),
        Some("Exploring terminal (2), search")
    );
    b.pending = Some(false);
    assert_eq!(
        status_line(&b, &l10n).as_deref(),
        Some("Explored terminal (2), search")
    );
}

#[test]
fn tools_are_named_in_words_by_cores_rule() {
    assert_eq!(tool_display_name("tide_table"), "Tide Table");
    assert_eq!(
        tool_display_name("get_current_timestamp"),
        "Get Current Timestamp"
    );
    assert_eq!(tool_display_name("web-search"), "Web Search");
    // Words already: kept, only the first letters raised.
    assert_eq!(tool_display_name("Station weather"), "Station Weather");
    // Nothing but separators and the case of word starts changes.
    assert_eq!(tool_display_name("getWeather"), "GetWeather");
    assert_eq!(tool_display_name("server.read_file"), "Server.Read File");
    assert_eq!(tool_display_name("  __x__y "), "X Y");
    assert_eq!(tool_display_name(""), "");
}

#[test]
fn approval_titles_that_are_tool_ids_are_told_apart_from_words() {
    assert!(is_tool_id("get_current_timestamp"));
    assert!(is_tool_id("search"));
    assert!(is_tool_id("files:read"));
    assert!(!is_tool_id("Run the clock tool"));
    assert!(!is_tool_id("Open WebUI"));
    assert!(!is_tool_id("  "));
}

#[test]
fn code_runs_are_summed_up_by_a_comment_or_their_first_line() {
    assert_eq!(
        code_summary("# Average daily lag\nlags = [46, 43]\nprint(lags)"),
        Some(("Average daily lag".into(), false))
    );
    // A comment after an import still names the run.
    assert_eq!(
        code_summary("import math\n\n// Sum the lags\nlet x = 1;"),
        Some(("Sum the lags".into(), false))
    );
    // No comment: the first line, as code.
    assert_eq!(
        code_summary("lags = [46, 43, 41]\nprint(round(sum(lags) / len(lags), 1))"),
        Some(("lags = [46, 43, 41]".into(), true))
    );
    // A shebang or an encoding line is skipped.
    assert_eq!(
        code_summary("#!/usr/bin/env python3\n# -*- coding: utf-8 -*-\nprint(1)"),
        Some(("print(1)".into(), true))
    );
    // `#include` and `--flag` are code, not comments.
    assert_eq!(
        code_summary("#include <stdio.h>\nint main(void);"),
        Some(("#include <stdio.h>".into(), true))
    );
    assert_eq!(
        code_summary("--verbose\n## Fetch the tides\nrun()"),
        Some(("Fetch the tides".into(), false))
    );
    assert_eq!(code_summary("\n  \n"), None);
}

#[test]
fn a_tool_line_names_its_first_string_argument() {
    assert_eq!(
        tool_argument("{\"station\":\"Port Wren\",\"days\":7}"),
        "Port Wren"
    );
    assert_eq!(tool_argument("{\"days\":7}"), "7");
    assert_eq!(tool_argument("not json"), "");
    assert_eq!(tool_argument(""), "");
}

#[test]
fn tool_text_is_pretty_printed_when_it_is_json() {
    assert_eq!(
        pretty("{\"q\":\"rust\",\"n\":2}"),
        "{\n  \"q\": \"rust\",\n  \"n\": 2\n}"
    );
    // A JSON string holding JSON is unwrapped once.
    assert_eq!(pretty("\"{\\\"ok\\\":true}\""), "{\n  \"ok\": true\n}");
    assert_eq!(pretty("\"plain\""), "plain");
    assert_eq!(pretty("not json"), "not json");
    let long = "x".repeat(MAX_TOOL_TEXT + 10);
    assert!(pretty(&long).ends_with('…'));
}

/// A search tool shows the globe however its name is written: the raw
/// `web_search`, its display name "Web Search", or an MCP tool's.
#[test]
fn a_search_tool_shows_the_globe() {
    assert_eq!(tool_glyph("web_search"), IconName::Globe);
    assert_eq!(tool_glyph("Web Search"), IconName::Globe);
    assert_eq!(tool_glyph("SearchDocs"), IconName::Globe);
    assert_eq!(tool_glyph("get_weather"), IconName::Wrench);
}

/// #1860: a reply refused for a server set to Always, in the Mac's words.
#[test]
fn a_reply_refused_for_a_server_set_to_always_is_worded_here() {
    let l10n = L10n::new("en");
    let mut block = empty_block(MessageBlockKind::Error);
    block.error = Some("The core's own English.".into());
    block.r#type = Some("tailscaleAlwaysNotConnected".into());
    assert_eq!(
        error_text(&block, &l10n),
        l10n.tailscale_always_not_connected()
    );
    block.r#type = Some("tailscaleAlwaysNotInBuild".into());
    assert_eq!(
        error_text(&block, &l10n),
        l10n.tailscale_always_not_in_build()
    );
}

/// A sent picture stays while its stored copy loads, and where that fails: the
/// failure is only shown where nothing stands in.
#[gpui_kit::test]
fn a_sent_picture_stays_where_its_stored_copy_fails(cx: &mut gpui_kit::TestAppContext) {
    use std::sync::Arc;

    use crate::stores::chat::ChatStore;
    use crate::stores::files::FileAccess;
    use crate::stores::held_pictures;
    use gpui_kit::{Entity, Render, WeakEntity};

    struct Tiles {
        file: FileRef,
        store: WeakEntity<ChatStore>,
        shows: Option<bool>,
    }
    impl Render for Tiles {
        fn render(&mut self, window: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
            let of = FilesOf {
                store: Some(&self.store),
                ..Default::default()
            };
            let shown = pictures::shown_picture(&self.file, of, window, cx);
            self.shows = shown.map(|tile| tile.is_ok());
            div()
        }
    }

    cx.update(crate::views::test_globals);
    let access = |http| FileAccess {
        http,
        port: Some(1),
        ..Default::default()
    };
    let mut png = std::io::Cursor::new(vec![]);
    image::DynamicImage::ImageRgb8(image::RgbImage::new(4, 4))
        .write_to(&mut png, image::ImageFormat::Png)
        .unwrap();
    let bytes = Arc::new(png.into_inner());
    let held = held_pictures::file(&held_pictures::named(&bytes).name).unwrap();
    let daemon = crate::stores::rpc::fake::FakeDaemon::new();
    let [sent, other] = [(), ()]
        .map(|()| cx.new(|cx| ChatStore::new(daemon.rpc(), Rc::new(|_, _| {}), "c1".into(), cx)));
    sent.update(cx, |s, _| s.stands_in("90-0a", held.clone()));
    // It was drawn as it was sent.
    let http = conduit_daemon::http::HttpClient::new(1, "token");
    cx.update(|cx| cx.set_global(access(Some(http))));
    let store = sent.downgrade();
    let (tiles, vcx) = cx.add_window_view(move |_, _| Tiles {
        file: held,
        store,
        shows: None,
    });
    let shows = |tiles: &Entity<Tiles>, vcx: &mut gpui_kit::VisualTestContext| {
        tiles.update(vcx, |_, cx| cx.notify());
        vcx.run_until_parked();
        tiles.read_with(vcx, |t, _| t.shows)
    };
    assert_eq!(shows(&tiles, vcx), Some(true));
    drop(bytes);
    vcx.update(|_, cx| cx.set_global(access(None)));
    for (store, stays) in [(&sent, true), (&other, false)] {
        tiles.update(vcx, |t, _| {
            t.file = FileRef::in_chat("c1", "90-0a");
            t.store = store.downgrade();
        });
        shows(&tiles, vcx);
        assert_eq!(shows(&tiles, vcx), Some(stays));
    }
}
