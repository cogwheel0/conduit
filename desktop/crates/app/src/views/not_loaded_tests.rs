//! What couldn't be read says so, and Try Again reads it.

use conduit_daemon::RpcError;
use conduit_protocol::{
    AppSettingsDto, ChatTree, DirectConnectionList, DirectOptions, HermesContextReportDto,
    HermesWork, ServerFileList, VoiceModel, VoiceModels, VoiceSettings, VoiceVoices,
    WebSearchSettings, WorkspaceFiles, WorkspaceKind, WorkspacePromptHistory, methods,
};
use gpui_kit::{
    AppContext as _, Context, Modifiers, Render, TestAppContext, VisualTestContext, WeakEntity,
    Window, px, size,
};
use serde_json::json;

use crate::stores::Stores;
use crate::stores::rpc::fake::FakeDaemon;
use crate::stores::settings::SettingsStore;
use crate::views::settings::{SettingsView, Tab};
use crate::views::sheet::bench::bench;
use crate::views::workspace::editor::bench as editor;

fn away<T>() -> Result<T, RpcError> {
    Err(conduit_daemon::protocol::error(
        "net.connectionFailed",
        "away",
    ))
}

fn shown<V: Render>(
    cx: &mut TestAppContext,
    build: impl FnOnce(&mut Window, &mut Context<V>) -> V,
) -> &mut VisualTestContext {
    let (_, vcx) = cx.add_window_view(build);
    vcx.simulate_resize(size(px(1000.), px(3000.)));
    vcx
}

fn offers(vcx: &mut VisualTestContext, id: &'static str) -> bool {
    vcx.run_until_parked();
    vcx.update(|window, cx| window.draw(cx).clear(cx));
    vcx.debug_bounds(id).is_some()
}

/// Presses Try Again, which is there, and is gone once the read answers.
fn try_again(vcx: &mut VisualTestContext, id: &'static str) {
    assert!(offers(vcx, id), "{id}: nothing says it couldn't be read");
    let button = vcx.debug_bounds(id).unwrap().center();
    vcx.simulate_click(button, Modifiers::none());
    assert!(!offers(vcx, id), "{id}: still there once it was read");
}

#[gpui_kit::test]
fn context_and_usage(cx: &mut TestAppContext) {
    let (daemon, _, vcx) = bench(cx);
    daemon.once::<methods::HermesContextGet>(away());
    daemon.returns::<methods::HermesContextGet>(HermesContextReportDto::default());
    let rpc = daemon.rpc();
    let vcx = shown(vcx, |window, cx| {
        super::hermes_context_sheet::ContextSheet::new(rpc, "local:hermes_a".into(), window, cx)
    });
    try_again(vcx, "hermes-context-retry");
}

#[gpui_kit::test]
fn a_chats_branches(cx: &mut TestAppContext) {
    let (daemon, stores, vcx) = bench(cx);
    daemon.once::<methods::ChatsTree>(away());
    daemon.returns::<methods::ChatsTree>(ChatTree {
        chat_id: "chat-a".into(),
        nodes: vec![],
        current_id: None,
    });
    let rpc = daemon.rpc();
    let subscribe = std::rc::Rc::new(|_: Option<&str>, _: &mut gpui_kit::App| {});
    let chat =
        vcx.new(|cx| crate::stores::chat::ChatStore::new(rpc, subscribe, "chat-a".into(), cx));
    let store = chat.downgrade();
    let vcx = shown(vcx, |window, cx| {
        super::chat::branches::BranchesSheet::new(
            store,
            stores.chat_list.clone(),
            Default::default(),
            window,
            cx,
        )
    });
    try_again(vcx, "branches-retry");
}

#[gpui_kit::test]
fn a_prompts_version_history(cx: &mut TestAppContext) {
    let (daemon, stores, vcx) = bench(cx);
    daemon.returns::<methods::WorkspaceGet>(editor::detail(
        WorkspaceKind::Prompts,
        json!({"id": "p1", "command": "trail", "name": "Trail", "content": "Plan a hike",
               "tags": [], "active": true, "production": true}),
    ));
    daemon.once::<methods::WorkspacePromptHistory>(away());
    daemon.returns::<methods::WorkspacePromptHistory>(WorkspacePromptHistory {
        prompt_id: "p1".into(),
        versions: vec![],
    });
    let vcx = shown(vcx, |window, cx| {
        super::workspace::prompt::PromptEditor::new(
            stores,
            WeakEntity::new_invalid(),
            Some("p1".into()),
            editor::manage(),
            window,
            cx,
        )
    });
    try_again(vcx, "prompt-history-retry");
}

#[gpui_kit::test]
fn a_knowledge_bases_files(cx: &mut TestAppContext) {
    let (daemon, stores, vcx) = bench(cx);
    daemon.returns::<methods::WorkspaceGet>(editor::detail(
        WorkspaceKind::Knowledge,
        json!({"id": "k1", "name": "Trails", "description": ""}),
    ));
    let files = |directory: &str| WorkspaceFiles {
        directory_id: directory.into(),
        ..serde_json::from_value(json!({"knowledgeId": "k1"})).unwrap()
    };
    daemon.once::<methods::WorkspaceFiles>(away());
    daemon.returns::<methods::WorkspaceFiles>(files(""));
    let (view, vcx) = vcx.add_window_view(|window, cx| {
        super::workspace::knowledge::KnowledgeEditor::new(
            stores,
            WeakEntity::new_invalid(),
            Some("k1".into()),
            editor::manage(),
            window,
            cx,
        )
    });
    vcx.simulate_resize(size(px(1000.), px(3000.)));
    try_again(vcx, "knowledge-files-retry");

    // A folder that can't be opened, with the last one's files still there.
    daemon.once::<methods::WorkspaceFiles>(away());
    daemon.returns::<methods::WorkspaceFiles>(files("d1"));
    view.update(vcx, |v, cx| v.open_directory("d1".into(), cx));
    try_again(vcx, "knowledge-files-retry");
    let asked = daemon.calls::<methods::WorkspaceFiles>();
    assert_eq!(asked.last().unwrap()["directoryId"], "d1");
}

#[gpui_kit::test]
fn the_servers_files(cx: &mut TestAppContext) {
    let (daemon, _, vcx) = bench(cx);
    daemon.once::<methods::FilesList>(away());
    daemon.returns::<methods::FilesList>(ServerFileList { items: vec![] });
    let rpc = daemon.rpc();
    let vcx = shown(vcx, |window, cx| {
        super::server_files::ServerFilesPicker::new(rpc, window, cx)
    });
    try_again(vcx, "server-files-retry");
}

#[gpui_kit::test]
fn a_subagents_output(cx: &mut TestAppContext) {
    let (daemon, _, vcx) = bench(cx);
    let work = |failed: bool| -> HermesWork {
        serde_json::from_value(json!({
            "chatId": "local:hermes_a",
            "loaded": true,
            "subagents": [{"id": "sa-1", "goal": "Tidy notes", "running": false}],
            "output": {"subagentId": "sa-1", "loaded": true, "failed": failed},
        }))
        .unwrap()
    };
    daemon.returns::<methods::HermesWorkWatch>(work(true));
    let rpc = daemon.rpc();
    let hermes =
        vcx.new(|_| crate::stores::hermes_work::HermesWorkStore::new(rpc, "local:hermes_a".into()));
    hermes.update(vcx, |h, cx| h.watch(cx));
    let (view, vcx) = vcx.add_window_view(|window, cx| {
        super::hermes_work_sheet::BackgroundWorkSheet::new(hermes, window, cx)
    });
    vcx.simulate_resize(size(px(1000.), px(3000.)));
    view.update_in(vcx, |v, window, cx| {
        v.show_subagent(Some("sa-1".into()), window, cx)
    });
    vcx.run_until_parked();
    daemon.returns::<methods::HermesWorkWatch>(work(false));
    try_again(vcx, "subagent-output-retry");
}

#[gpui_kit::test]
fn direct_connections_attachments_and_web_search(cx: &mut TestAppContext) {
    let (daemon, stores, vcx) = bench(cx);
    daemon.returns::<methods::DirectReload>(DirectConnectionList::default());
    daemon.once::<methods::DirectOptions>(away());
    daemon.returns::<methods::DirectOptions>(DirectOptions::default());
    daemon.once::<methods::WebSearchGet>(away());
    daemon.returns::<methods::WebSearchGet>(WebSearchSettings::default());
    let vcx = shown(vcx, |window, cx| {
        super::direct::pane::DirectPane::new(stores, window, cx)
    });
    try_again(vcx, "direct-options-retry");
    try_again(vcx, "direct-search-retry");
}

fn voice<'a>(
    daemon: &FakeDaemon,
    stores: &Stores,
    settings: AppSettingsDto,
    engine: &str,
    cx: &'a mut VisualTestContext,
) -> &'a mut VisualTestContext {
    daemon.returns::<methods::VoiceSettings>(VoiceSettings {
        server_tts: true,
        stt_engine: engine.into(),
        ..Default::default()
    });
    stores
        .app_settings
        .update(cx, |s, cx| s.adopt(settings, cx));
    let prefs = crate::temp_dir_kept_for_test().join("prefs.json");
    let window_settings = cx.new(|_| SettingsStore::load(prefs, false, vec!["en".into()]));
    let stores = stores.clone();
    shown(cx, move |window, cx| {
        SettingsView::new(window_settings, stores, Tab::Audio, window, cx)
    })
}

#[gpui_kit::test]
fn the_servers_voices(cx: &mut TestAppContext) {
    let (daemon, stores, vcx) = bench(cx);
    // Out of reach, the server can't say either that it speaks.
    daemon.once::<methods::VoiceSettings>(Ok(VoiceSettings {
        stt_engine: "server".into(),
        ..Default::default()
    }));
    daemon.once::<methods::VoiceVoices>(away());
    daemon.returns::<methods::VoiceVoices>(VoiceVoices::default());
    let settings = AppSettingsDto {
        tts_engine: "server".into(),
        ..crate::stores::app_settings::desktop_defaults()
    };
    let vcx = voice(&daemon, &stores, settings, "server", vcx);
    try_again(vcx, "voice-voices-retry");
}

/// The speech models, and a Delete that didn't go through.
#[gpui_kit::test]
fn the_speech_models(cx: &mut TestAppContext) {
    let (daemon, stores, vcx) = bench(cx);
    daemon.once::<methods::VoiceModels>(away());
    daemon.returns::<methods::VoiceModels>(VoiceModels {
        models: vec![VoiceModel {
            id: "tiny".into(),
            name: "Tiny".into(),
            size_bytes: 77_704_715,
            english_only: false,
            downloaded: true,
            received_bytes: None,
        }],
        ..Default::default()
    });
    let settings = AppSettingsDto {
        stt_preference: "serverOnly".into(),
        ..crate::stores::app_settings::desktop_defaults()
    };
    let vcx = voice(&daemon, &stores, settings, "local", vcx);
    try_again(vcx, "voice-models-retry");
}
