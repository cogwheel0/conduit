//! The messages of channels that are being edited, where the window goes: they are in their
//! channels again in the next one. ([`super::KeptWords`] has them while the window is there, and
//! the boxes are kept on the device.)

use std::collections::HashMap;

use gpui_kit::{App, Global};

use super::ChannelWords;
use crate::stores::channel::edits::WaitingEdit;
use crate::stores::unsaved::{Typist, goes_with, is_gone, is_of};
use crate::views::panes::AreaPane;

#[derive(Clone, Default)]
pub struct Edits {
    pub open: Option<(String, bool, Option<String>)>,
    pub waiting: Vec<WaitingEdit>,
}

impl Edits {
    fn has_words(&self) -> bool {
        !self.waiting.is_empty() || matches!(self.open, Some((_, _, Some(_))))
    }
}

/// By who typed them, and the channel.
#[derive(Default)]
struct KeptEdits(HashMap<(Typist, String), Edits>);

impl Global for KeptEdits {}

impl ChannelWords {
    /// It is known by now who types here: what was kept for them opens again.
    pub(super) fn take_edits(&mut self, cx: &mut App) {
        let Edits { open, waiting } = take(&self.place(self.boxes.channel_id()), cx);
        let open =
            open.and_then(|(id, in_thread, text)| Some(WaitingEdit::of(id, in_thread, text?)));
        let came = open.into_iter().chain(waiting);
        match self.shown.as_ref().and_then(|shown| shown.upgrade()) {
            Some(shown) => shown.update(cx, |s, cx| {
                let all: Vec<_> = s.waiting_edits().into_iter().chain(came).collect();
                if !all.is_empty() {
                    s.put_back_edits(all, cx);
                }
            }),
            None => self.waiting_edits.extend(came),
        }
    }
}

/// Who typed as `before` is known as `now`, or nobody can tell who that was.
pub fn moves(before: &Typist, now: Option<&Typist>, cx: &mut App) {
    let kept = &mut cx.default_global::<KeptEdits>().0;
    let theirs: Vec<_> = kept.extract_if(|(typist, _), _| typist == before).collect();
    if let Some(now) = now {
        kept.extend((theirs.into_iter()).map(|((_, id), edits)| ((now.clone(), id), edits)));
    }
}

/// Every channel's edits in the window of `pane`.
fn all_in(pane: &AreaPane, cx: &App) -> Vec<((Typist, String), Edits)> {
    let mut all: Vec<_> = (pane.channel_words.by_channel())
        .map(|(id, words)| {
            let w = words.read(cx);
            let edits = Edits {
                open: w.edit.clone(),
                waiting: w.waiting_edits.clone(),
            };
            (w.place(id), edits)
        })
        .collect();
    if let Some(shown) = &pane.channel {
        let shown = shown.read(cx);
        let store = shown.store.read(cx);
        let edits = Edits {
            open: store.edit().filter(|(id, _, text)| {
                let stored = store.message(id).map(|m| &m.content);
                text.as_ref().is_some_and(|text| Some(text) != stored)
            }),
            waiting: store.waiting_edits(),
        };
        all.push((shown.words.read(cx).place(&shown.channel_id), edits));
    }
    all.retain(|(_, edits)| edits.has_words());
    all
}

/// The window of `pane` goes.
pub fn window_goes(pane: &AreaPane, cx: &mut App) {
    let mut edits = all_in(pane, cx);
    edits.retain(|((typist, _), _)| !is_gone(typist, cx));
    cx.default_global::<KeptEdits>().0.extend(edits);
}

/// What was kept of `place`, which is shown again.
pub fn take(place: &(Typist, String), cx: &mut App) -> Edits {
    let kept = &mut cx.default_global::<KeptEdits>().0;
    kept.remove(place).unwrap_or_default()
}

/// `account` was signed out of, or every one.
pub fn forget(account: Option<&str>, cx: &mut App) {
    let kept = &mut cx.default_global::<KeptEdits>().0;
    kept.retain(|(typist, _), _| !goes_with(typist.scope.as_deref(), account));
}

/// Whether an edit in `pane`, or one kept, is of `scope` and not saved.
pub fn any(pane: Option<&AreaPane>, scope: Option<&str>, cx: &App) -> bool {
    let of = |(typist, _): &(Typist, String)| is_of(typist.scope.as_deref(), scope, cx);
    let kept = cx.try_global::<KeptEdits>();
    kept.is_some_and(|kept| kept.0.keys().any(of))
        || pane.is_some_and(|pane| all_in(pane, cx).iter().any(|(place, _)| of(place)))
}
