//! What was typed and not saved, outside the workspace's editors: an edit of a message, a
//! room's message box, a field of Settings or of a sheet.
//!
//! Where its view goes, or the account goes by itself, it is kept for whoever typed it, for
//! as long as the app runs. Quit and Sign Out ask about it ([`any`]). None of it is written
//! to the disk or to the log.

mod who;

use std::collections::{HashMap, HashSet};
use std::rc::Rc;

use gpui_kit::{App, Entity, Global};

#[cfg(test)]
pub use who::drafts_read;
pub use who::{Typist, Who, follow, person};

use super::accounts::AccountsStore;

/// A view that holds words of its own.
struct Place {
    /// Whether it holds any of an account (None: of anybody).
    holds: Holds,
    /// Those of an account (None: of every one) were discarded.
    forgets: Forgets,
}

type Holds = Rc<dyn Fn(Option<&str>, &App) -> bool>;
type Forgets = Rc<dyn Fn(Option<&str>, &mut App)>;

#[derive(Default)]
struct Unsaved {
    words: HashMap<(Typist, String), Vec<String>>,
    /// The views that hold words of their own, by name.
    places: HashMap<&'static str, Place>,
    /// Those whose words went, as nothing tells whether they are back. A view of theirs can
    /// close after that.
    gone: HashSet<Typist>,
    /// Those that keep them for whoever typed them, by name.
    keepers: HashMap<&'static str, Moves>,
}

/// Who typed as the first is known as the second; with none, nothing tells who it was.
type Moves = Rc<dyn Fn(&Typist, Option<&Typist>, &mut App)>;

impl Global for Unsaved {}

/// Keeps `words` of `place` for `typist`. Without an account they would be the next one's who
/// opens it: none are kept then, and Quit asks while they are there.
pub fn keep(typist: Typist, place: &str, words: Vec<String>, cx: &mut App) {
    let unsaved = cx.default_global::<Unsaved>();
    if typist.scope.is_some() && !unsaved.gone.contains(&typist) {
        (unsaved.words).insert((typist, place.to_string()), words);
    }
}

/// What was kept of `place` for `typist`, who has it again from now on.
pub fn take(typist: &Typist, place: &str, cx: &mut App) -> Option<Vec<String>> {
    let kept = &mut cx.default_global::<Unsaved>().words;
    kept.remove(&(typist.clone(), place.to_string()))
}

/// `place` keeps what it is given for a [`Typist`] itself, and `moves` it as it is known who
/// that is, or that nobody can tell.
pub fn keeps_itself(
    place: &'static str,
    moves: impl Fn(&Typist, Option<&Typist>, &mut App) + 'static,
    cx: &mut App,
) {
    let keepers = &mut cx.default_global::<Unsaved>().keepers;
    keepers.insert(place, Rc::new(moves));
}

fn moves(before: &Typist, now: Option<&Typist>, cx: &mut App) {
    let keepers: Vec<_> = (cx.default_global::<Unsaved>().keepers.values())
        .cloned()
        .collect();
    for moves in keepers {
        moves(before, now, cx);
    }
}

/// Who typed as `before` is known as `now`: what was kept meanwhile is theirs.
fn named_now(before: &Typist, now: &Typist, cx: &mut App) {
    moves(before, Some(now), cx);
    super::chat::name_edits_of(before, now, cx);
    let kept = &mut cx.default_global::<Unsaved>().words;
    let places: Vec<_> = (kept.keys())
        .filter(|(typist, _)| typist == before)
        .cloned()
        .collect();
    for (_, place) in places {
        if let Some(words) = kept.remove(&(before.clone(), place.clone())) {
            kept.insert((now.clone(), place), words);
        }
    }
}

/// Nothing tells whether `gone` is back: what waited for them goes.
fn goes_with_them(gone: &Typist, cx: &mut App) {
    moves(gone, None, cx);
    let unsaved = cx.default_global::<Unsaved>();
    unsaved.words.retain(|(typist, _), _| typist != gone);
    unsaved.gone.insert(gone.clone());
    super::chat::forget_edits_by(gone, cx);
}

/// `typist` types now: what they type from here on is kept.
fn is_here(typist: &Typist, cx: &mut App) {
    cx.default_global::<Unsaved>().gone.remove(typist);
}

/// Whether nobody gets back what `typist` typed.
pub fn is_gone(typist: &Typist, cx: &App) -> bool {
    (cx.try_global::<Unsaved>()).is_some_and(|unsaved| unsaved.gone.contains(typist))
}

/// Quit asks `place` too from now on, in place of what it gave before, and Sign Out tells it
/// what was discarded.
pub fn asks_in(
    place: &'static str,
    holds: impl Fn(Option<&str>, &App) -> bool + 'static,
    forgets: impl Fn(Option<&str>, &mut App) + 'static,
    cx: &mut App,
) {
    let (holds, forgets) = (Rc::new(holds), Rc::new(forgets));
    let places = &mut cx.default_global::<Unsaved>().places;
    places.insert(place, Place { holds, forgets });
}

/// [`asks_in`] for a place that only ever holds what the Open WebUI account in use has, as
/// Settings' pages do, whoever has the chats.
pub fn asks_in_open_web_ui(
    place: &'static str,
    accounts: &Entity<AccountsStore>,
    holds: impl Fn(&App) -> bool + 'static,
    forgets: impl Fn(&mut App) + 'static,
    cx: &mut App,
) {
    let accounts = accounts.clone();
    let its = move |account: Option<&str>, cx: &App| {
        let now = accounts.read(cx).active_in_session();
        account.is_none_or(|account| now.as_deref() == Some(account))
    };
    let of = its.clone();
    let holds = move |account: Option<&str>, cx: &App| of(account, cx) && holds(cx);
    let forgets = move |account: Option<&str>, cx: &mut App| {
        if its(account, cx) {
            forgets(cx);
        }
    };
    asks_in(place, holds, forgets, cx);
}

/// Whether anything typed isn't saved: by the account of `scope`, or by any that is still
/// there.
pub fn any(scope: Option<&str>, cx: &App) -> bool {
    if super::chat::holds_typed_edits(scope, cx) {
        return true;
    }
    let Some(unsaved) = cx.try_global::<Unsaved>() else {
        return false;
    };
    (unsaved.words.keys()).any(|(typist, _)| is_of(typist.scope.as_deref(), scope, cx))
        || (unsaved.places.values()).any(|place| (place.holds)(scope, cx))
}

/// What is typed and not saved, by anybody who is still there: each by where it is, and the
/// edits in chats with their words. For telling whether there is more since.
pub fn all(cx: &App) -> HashSet<Vec<String>> {
    let edits = super::chat::typed_edits(None, cx)
        .into_iter()
        .map(Vec::from);
    let Some(unsaved) = cx.try_global::<Unsaved>() else {
        return edits.collect();
    };
    let kept = unsaved.words.iter().map(|((_, place), words)| {
        let place = std::iter::once(place.clone());
        place.chain(words.iter().cloned()).collect()
    });
    let places = (unsaved.places.iter()).filter(|(_, place)| (place.holds)(None, cx));
    let places = places.map(|(name, _)| vec![name.to_string()]);
    edits.chain(kept).chain(places).collect()
}

/// The account a scope is of, as the accounts' list and [`super::accounts::AccountChange`]
/// name it: a LibreChat one's own id can begin as its scope does.
pub fn account_id(scope: &str) -> &str {
    scope.strip_prefix("librechat:").unwrap_or(scope)
}

/// Whether words of `theirs` are `account`'s, or with none anybody's who is still among the
/// accounts: nobody gets back those of one that was signed out of.
pub fn is_of(theirs: Option<&str>, account: Option<&str>, cx: &App) -> bool {
    if account.is_some() {
        return theirs.map(account_id) == account;
    }
    let Some((theirs, state)) = theirs.zip(cx.try_global::<crate::AppState>()) else {
        return true;
    };
    let accounts = state.stores.accounts.read(cx);
    accounts.list.is_none()
        || match theirs.strip_prefix("librechat:") {
            Some(id) => accounts.is_libre_chat(id),
            None => accounts.accounts().iter().any(|a| a.id == theirs),
        }
}

/// Whether words of `theirs` go with `account`, which is signed out of (None: every one).
pub fn goes_with(theirs: Option<&str>, account: Option<&str>) -> bool {
    theirs.is_some_and(|theirs| account.is_none_or(|account| account_id(theirs) == account))
}

/// `account` was signed out of, or every one, and what was typed there discarded. That it is
/// gone can be known before or after this: the words go from where they are kept and from
/// the open fields, which would be kept then.
pub fn forget(account: Option<&str>, cx: &mut App) {
    super::chat::forget_edits_of(account, cx);
    let unsaved = cx.default_global::<Unsaved>();
    (unsaved.words).retain(|(typist, _), _| !goes_with(typist.scope.as_deref(), account));
    let places: Vec<Forgets> = (unsaved.places.values())
        .map(|place| place.forgets.clone())
        .collect();
    for forgets in places {
        forgets(account, cx);
    }
}

/// [`forget`] of every account but those `left`, which weren't signed out of.
pub fn forget_all_but(left: &[String], accounts: &Entity<AccountsStore>, cx: &mut App) {
    if left.is_empty() {
        return forget(None, cx);
    }
    let accounts = accounts.read(cx);
    let listed = accounts.accounts().iter().map(|a| a.id.clone());
    let libre_chat = accounts.libre_chat_accounts().iter().map(|a| a.id.clone());
    // The list can be without them by now.
    let known = accounts
        .who
        .scopes()
        .map(|scope| account_id(scope).to_string());
    let gone: std::collections::HashSet<_> = (listed.chain(libre_chat).chain(known))
        .filter(|id| !left.contains(id))
        .collect();
    for account in gone {
        forget(Some(&account), cx);
    }
}
