//! What a menu over the message box says when it has no rows.

use conduit_components::announce::{Priority, live_text};
use conduit_components::theme::ConduitTheme;
use gpui_kit::prelude::*;
use gpui_kit::{AnyElement, Role, SharedString, div, px};

use crate::l10n::L10n;
use crate::stores::composer::{ComposerStore, Search, SearchState, TriggerKind};

/// The line `words`, heard as it comes and as it changes: the caret stays in
/// the field, and a role alone is silent.
pub(super) fn line(state: SearchState, words: String, t: &ConduitTheme) -> AnyElement {
    let words = SharedString::from(words);
    let priority = match state {
        SearchState::Failed => Priority::Medium,
        SearchState::Searching | SearchState::Answered => Priority::Low,
    };
    div()
        .id("composer-menu-empty")
        .relative()
        .role(Role::Status)
        .aria_label(words.clone())
        .px(px(8.))
        .py(px(6.))
        .text_size(px(t.metrics.control))
        .text_color(t.roles.text_subtle)
        .child(live_text("live", Some(words.clone()), priority))
        .child(words)
        .into_any_element()
}

/// Whether the menu of a Hermes command's words `text` shows without rows: to
/// say that it is loading or that it failed, not that nothing matches. Words
/// with nothing to complete are just words.
pub(super) fn says_of_args(state: SearchState, text: &str, store: &ComposerStore) -> bool {
    match state {
        SearchState::Failed => true,
        SearchState::Searching => store.may_complete_hermes_args(text),
        SearchState::Answered => false,
    }
}

/// The state of the search behind the menu `kind` (`paths`: an `@` that lists
/// a Hermes gateway's), and its words: that nothing matches only once the
/// server has said so.
pub(super) fn text(
    kind: TriggerKind,
    paths: bool,
    store: &ComposerStore,
    l10n: &L10n,
) -> (SearchState, String) {
    let state = match kind {
        TriggerKind::Prompt => store.prompts_state(),
        TriggerKind::HermesArgs => store.search_state(Search::HermesArgs),
        TriggerKind::Model if paths => store.search_state(Search::HermesPaths),
        TriggerKind::Model if store.options.mentions => store.search_state(Search::Mentions),
        TriggerKind::Model => SearchState::Answered,
        TriggerKind::Knowledge => store.search_state(Search::Context),
        TriggerKind::Skill => store.search_state(Search::Skills),
    };
    let words = match (state, kind) {
        (SearchState::Failed, _) => l10n.error_message(),
        (SearchState::Searching, _) => l10n.desktop_loading(),
        (_, TriggerKind::Prompt | TriggerKind::HermesArgs) if store.prompts_hermes => {
            l10n.desktop_no_commands_match()
        }
        (_, TriggerKind::Prompt | TriggerKind::HermesArgs) => l10n.desktop_no_prompts_match(),
        (_, TriggerKind::Model) if paths => l10n.desktop_no_files_match(),
        (_, TriggerKind::Model) => l10n.desktop_no_models_available(),
        (_, TriggerKind::Knowledge) => l10n.desktop_no_knowledge_match(),
        (_, TriggerKind::Skill) => l10n.desktop_no_skills_match(),
    };
    (state, words)
}

#[cfg(test)]
mod tests {
    use std::time::Duration;

    use conduit_daemon::RpcError;
    use conduit_protocol::{ContextSuggestions, ErrorCode, PromptList, SkillList, methods};
    use gpui_kit::TestAppContext;

    use super::*;
    use crate::stores::rpc::fake::FakeDaemon;

    fn away<T>() -> Result<T, RpcError> {
        Err(RpcError::new(ErrorCode::ConnectionFailed))
    }

    /// "Nothing matches" is the server's word: a search under way or one that
    /// failed says so instead, and typing on asks again.
    #[gpui_kit::test]
    fn nothing_matches_only_once_the_server_says_so(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let store = cx.new(|_| ComposerStore::new(daemon.rpc(), None));
        let l10n = L10n::new("en");
        let said = |kind, cx: &mut TestAppContext| {
            store.read_with(cx, |s, _| text(kind, false, s, &l10n).1)
        };
        let wait = |cx: &mut TestAppContext| {
            cx.executor().advance_clock(Duration::from_millis(200));
            cx.run_until_parked();
        };
        daemon.once::<methods::ContextSearch>(away());
        daemon.once::<methods::SkillsSearch>(away());
        store.update(cx, |s, cx| {
            s.search_context("t", cx);
            s.search_skills("t", cx);
        });
        assert_eq!(said(TriggerKind::Knowledge, cx), l10n.desktop_loading());
        wait(cx);
        assert_eq!(said(TriggerKind::Knowledge, cx), l10n.error_message());
        assert_eq!(said(TriggerKind::Skill, cx), l10n.error_message());
        // No other list's search is meant by it.
        let models = l10n.desktop_no_models_available();
        assert_eq!(said(TriggerKind::Model, cx), models);

        daemon.returns::<methods::ContextSearch>(ContextSuggestions::default());
        daemon.returns::<methods::SkillsSearch>(SkillList::default());
        store.update(cx, |s, cx| {
            s.search_context("ti", cx);
            s.search_skills("ti", cx);
        });
        wait(cx);
        let knowledge = l10n.desktop_no_knowledge_match();
        assert_eq!(said(TriggerKind::Knowledge, cx), knowledge);
        let skills = l10n.desktop_no_skills_match();
        assert_eq!(said(TriggerKind::Skill, cx), skills);
    }
    /// The prompts are read once, not searched: the same three words.
    #[gpui_kit::test]
    fn prompts_are_none_only_once_the_server_says_so(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let store = cx.new(|_| ComposerStore::new(daemon.rpc(), None));
        let l10n = L10n::new("en");
        let said = |cx: &mut TestAppContext| {
            store.read_with(cx, |s, _| text(TriggerKind::Prompt, false, s, &l10n).1)
        };
        daemon.once::<methods::PromptsList>(away());
        store.update(cx, |s, cx| s.load_prompts(None, cx));
        assert_eq!(said(cx), l10n.desktop_loading());
        cx.run_until_parked();
        assert_eq!(said(cx), l10n.error_message());

        daemon.returns::<methods::PromptsList>(PromptList::default());
        store.update(cx, |s, cx| s.load_prompts(None, cx));
        assert_eq!(said(cx), l10n.desktop_loading());
        cx.run_until_parked();
        assert_eq!(said(cx), l10n.desktop_no_prompts_match());
    }
}
