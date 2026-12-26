//! The line over the message field that says which of the compared models alone
//! search the web, or make pictures.

use conduit_components::theme::ConduitTheme;
use gpui_kit::prelude::*;
use gpui_kit::{AnyElement, Role, SharedString, div, px};

use crate::l10n::L10n;
use crate::stores::composer::ComposerStore;
use crate::views::chat_pane::send_refusal::names_of;

/// What there is to say, a sentence for each switch.
pub(super) fn words(store: &ComposerStore, l10n: &L10n) -> Vec<String> {
    let (searches, draws) = store.compared_alone();
    let named = |ids: &[String]| names_of(ids, store.models.as_ref(), l10n);
    let mut words = vec![];
    if !searches.is_empty() {
        let (names, count) = named(searches);
        words.push(l10n.desktop_compare_only_searches(&names, count));
    }
    if !draws.is_empty() {
        let (names, count) = named(draws);
        words.push(l10n.desktop_compare_only_draws(&names, count));
    }
    words
}

pub(super) fn line(words: Vec<String>, t: &ConduitTheme) -> Option<AnyElement> {
    if words.is_empty() {
        return None;
    }
    let words = SharedString::from(words.join(" "));
    Some(
        div()
            .id("composer-comparison")
            .debug_selector(|| "composer-comparison".into())
            .role(Role::Status)
            .aria_label(words.clone())
            .px(px(10.))
            .pt(px(2.))
            .text_size(px(t.metrics.small))
            .text_color(t.roles.text_subtle)
            .child(words)
            .into_any_element(),
    )
}
