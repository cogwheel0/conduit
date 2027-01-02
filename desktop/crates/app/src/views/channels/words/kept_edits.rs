//! The messages of channels that are being edited, where the window goes: they are in their
//! channels again in the next one. ([`super::KeptWords`] has them while the window is there, and
//! the boxes are kept on the device.)

use std::collections::{HashMap, HashSet};

use gpui_kit::{AnyWindowHandle, App, Context, EntityId, Global, WeakEntity};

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
    /// These, and after them what `older` ones of the channel have beside them.
    fn over(mut self, older: Self) -> Self {
        let open = older.open;
        let open =
            open.and_then(|(id, in_thread, text)| Some(WaitingEdit::of(id, in_thread, text?)));
        for edit in open.into_iter().chain(older.waiting) {
            let is_open = (self.open.as_ref()).is_some_and(|(id, _, _)| id == edit.id());
            if !is_open && self.waiting.iter().all(|newer| newer.id() != edit.id()) {
                self.waiting.push(edit);
            }
        }
        self
    }

    fn has_words(&self) -> bool {
        !self.waiting.is_empty() || matches!(self.open, Some((_, _, Some(_))))
    }
}

/// By who typed them, and the channel.
#[derive(Default)]
struct KeptEdits {
    of: HashMap<(Typist, String), Edits>,
    /// The main window's page, or the one of the window before while there is no next.
    page: Option<(AnyWindowHandle, WeakEntity<AreaPane>)>,
    /// Pages whose edits went to the next window, and which are held still.
    handed_over: HashSet<EntityId>,
}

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
    let kept = &mut cx.default_global::<KeptEdits>().of;
    let theirs: Vec<_> = kept.extract_if(|(typist, _), _| typist == before).collect();
    if let Some(now) = now {
        let theirs = theirs.into_iter();
        put_over(
            kept,
            theirs.map(|((_, id), edits)| ((now.clone(), id), edits)),
        );
    }
}

/// `newer` take the place of `kept` ones of the same channels, with what those have beside them.
fn put_over(
    kept: &mut HashMap<(Typist, String), Edits>,
    newer: impl IntoIterator<Item = ((Typist, String), Edits)>,
) {
    for (place, newer) in newer {
        let both = match kept.remove(&place) {
            Some(older) => newer.over(older),
            None => newer,
        };
        kept.insert(place, both);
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
            open: store.typed_edit(),
            waiting: store.waiting_edits(),
        };
        all.push((shown.words.read(cx).place(&shown.channel_id), edits));
    }
    all.retain(|(_, edits)| edits.has_words());
    all
}

/// A page for `window` is made. The app holds the one before until this one is there, which
/// shows its channel by then: what is being edited in that goes over now.
pub fn page_opens(window: AnyWindowHandle, cx: &mut Context<AreaPane>) {
    let page = (window, cx.entity().downgrade());
    let Some((was, before)) = cx.default_global::<KeptEdits>().page.replace(page) else {
        return;
    };
    if was != window
        && was.update(cx, |_, _, _| ()).is_err()
        && let Some(before) = before.upgrade()
    {
        let edits = all_in(before.read(cx), cx);
        keep(edits, cx);
        let kept = cx.default_global::<KeptEdits>();
        kept.handed_over.insert(before.entity_id());
    }
}

/// Page `id` goes, with its window or after it.
pub fn page_goes(id: EntityId, pane: &AreaPane, cx: &mut App) {
    if !cx.default_global::<KeptEdits>().handed_over.remove(&id) {
        keep(all_in(pane, cx), cx);
    }
}

fn keep(mut edits: Vec<((Typist, String), Edits)>, cx: &mut App) {
    edits.retain(|((typist, _), _)| !is_gone(typist, cx));
    put_over(&mut cx.default_global::<KeptEdits>().of, edits);
}

/// What was kept of `place`, which is shown again.
pub fn take(place: &(Typist, String), cx: &mut App) -> Edits {
    let kept = &mut cx.default_global::<KeptEdits>().of;
    kept.remove(place).unwrap_or_default()
}

/// Channel `id` of `account` was left or deleted.
pub fn forget_channel(account: Option<&str>, id: &str, cx: &mut App) {
    let kept = &mut cx.default_global::<KeptEdits>().of;
    kept.retain(|(typist, channel), _| channel != id || typist.scope.as_deref() != account);
}

/// `account` was signed out of, or every one.
pub fn forget(account: Option<&str>, cx: &mut App) {
    let kept = &mut cx.default_global::<KeptEdits>().of;
    kept.retain(|(typist, _), _| !goes_with(typist.scope.as_deref(), account));
}

/// Whether an edit in `pane`, or one kept, is of `scope` and not saved.
pub fn any(pane: Option<&AreaPane>, scope: Option<&str>, cx: &App) -> bool {
    let of = |(typist, _): &(Typist, String)| is_of(typist.scope.as_deref(), scope, cx);
    let kept = cx.try_global::<KeptEdits>();
    kept.is_some_and(|kept| kept.of.keys().any(of))
        || pane.is_some_and(|pane| all_in(pane, cx).iter().any(|(place, _)| of(place)))
}
