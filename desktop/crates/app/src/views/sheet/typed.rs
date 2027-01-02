//! What is typed in a sheet, as it closes.

use std::cell::RefCell;
use std::rc::Rc;

use gpui_kit::{App, Context, Global, Subscription, Window};

use super::{OpenSheet, SheetBody, dismiss};
use crate::l10n::ActiveL10n as _;
use crate::shell::sheet::{SheetSpec, present_sheet};
use crate::stores::Stores;
use crate::stores::unsaved::{self, Typist, goes_with, is_of};

/// Whether it is Quit that closes the sheet ([`SheetBody::cancel`]), and hasn't asked yet.
pub fn quit_asks(cx: &App) -> bool {
    let quit = cx.try_global::<OpenSheet>().and_then(|o| o.quit.as_ref());
    quit.is_some_and(|quit| !quit.shown)
}

/// Closes the sheet whose body `cx` is, once its words may go if it `asks`.
pub fn leave<V: SheetBody>(asks: bool, window: &mut Window, cx: &mut Context<V>) {
    if !asks {
        return dismiss(cx);
    }
    let l = cx.l10n();
    let spec = SheetSpec::new(
        l.desktop_discard_changes_title(),
        l.desktop_discard_changes_message(),
        l.desktop_discard(),
        l.cancel(),
    );
    let ask = present_sheet(window, spec.destructive(), cx);
    cx.spawn(async move |_, cx| {
        if ask.await {
            cx.update(dismiss);
        }
    })
    .detach();
}

type Keep = Rc<dyn Fn(&mut App)>;

/// Keeps the words of the sheet down now.
#[derive(Default)]
struct Keeps(Option<Keep>);

impl Global for Keeps {}

/// The sheet ended its own way, saved or cancelled, or its words were discarded.
pub(super) fn ended(cx: &mut App) {
    cx.default_global::<Keeps>().0 = None;
}

/// The sheet goes with its account, or with the window it hangs from: its words stay for who
/// typed them.
pub(super) fn goes_with_its_window(cx: &mut App) {
    if let Some(keep) = cx.default_global::<Keeps>().0.take() {
        keep(cx);
    }
}

/// The `words` of a sheet that closes as its account goes ([`super::close_with_account`]),
/// or with its window, stay for who typed them, at `place`; with nothing typed, it `fills` in
/// what waited there for somebody who wasn't known as it opened. Comes before that one, or
/// the sheet is gone by then.
pub fn keep_with_account<V: 'static>(
    stores: &Stores,
    place: String,
    window: &mut Window,
    cx: &mut Context<V>,
    words: impl Fn(&V, &App) -> Option<Vec<String>> + 'static,
    fills: impl Fn(&mut V, &[String], &mut Window, &mut Context<V>) + 'static,
) -> Subscription {
    let accounts = stores.accounts.read(cx);
    let (opened, typist) = (
        accounts.scope_in_session(),
        Typist::in_open_web_ui(accounts, cx),
    );
    // Somebody not known yet as it opens is by the time it goes.
    let known = Rc::new(RefCell::new(typist.clone()));
    let words = Rc::new(words);
    let (body, of, held) = (cx.entity().downgrade(), known.clone(), words.clone());
    let at = place.clone();
    cx.default_global::<Keeps>().0 = Some(Rc::new(move |cx: &mut App| {
        let words = body.upgrade().and_then(|b| held(b.read(cx), cx));
        if let Some(words) = words {
            unsaved::keep(of.borrow().clone(), &at, words, cx);
        }
    }));
    let (body, of, held) = (cx.entity().downgrade(), typist.clone(), words.clone());
    let holds = move |scope: Option<&str>, cx: &App| {
        let words = || body.upgrade().and_then(|b| held(b.read(cx), cx));
        is_of(of.scope.as_deref(), scope, cx) && words().is_some()
    };
    let of = typist;
    let forgets = move |account: Option<&str>, cx: &mut App| {
        if goes_with(of.scope.as_deref(), account) {
            ended(cx);
        }
    };
    unsaved::asks_in("sheet", holds, forgets, cx);
    cx.observe_in(
        &stores.accounts,
        window,
        move |body, accounts, window, cx| {
            let now = Typist::in_open_web_ui(accounts.read(cx), cx);
            let was = known.borrow().clone();
            if now.person.is_some() && !was.is_another(&now) {
                known.replace(now.clone());
                if was != now
                    && words(body, cx).is_none()
                    && let Some(kept) = unsaved::take(&now, &place, cx)
                {
                    fills(body, &kept, window, cx);
                }
            }
            if !accounts.read(cx).is_another(&opened)
                || cx.default_global::<Keeps>().0.take().is_none()
            {
                return;
            }
            if let Some(words) = words(body, cx) {
                unsaved::keep(known.borrow().clone(), &place, words, cx);
            }
        },
    )
}

/// Whether the sheet down now can't go: a save of it is on its way, or it asks something.
pub fn holds_still(cx: &mut App) -> bool {
    let Some(open) = cx.try_global::<OpenSheet>() else {
        return false;
    };
    let Some((sheet, _)) = open.current.clone() else {
        return false;
    };
    let (waits, unsaved) = (open.quit.is_some(), open.unsaved.clone());
    waits || unsaved.is_some_and(|u| (u.busy)(cx)) || crate::shell::sheet::question_up(sheet, cx)
}
