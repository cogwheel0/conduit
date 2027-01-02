//! What was typed in the workspace's editors and not saved.
//!
//! Where somebody leaves it behind (Quit, Switch, Sign Out), it is asked about once, for
//! all editors. Where the window or the account goes by itself, or the window is closed,
//! it is kept under its account for as long as the app runs, and is in the editors again
//! once that account's workspace is open.

use std::collections::HashMap;

use gpui_kit::{AnyWindowHandle, App, AsyncApp, Context, Global, Task, WeakEntity, Window};

use super::{EditorView, WorkspacePane, knowledge, model, prompt, skill, tool};
use crate::AppState;
use crate::l10n::ActiveL10n as _;
use crate::shell::sheet::{SheetSpec, beep, present_sheet, question_up};
use crate::stores::Stores;
use crate::stores::accounts::AccountChange;
use crate::stores::navigation::WorkspaceSection;
use crate::stores::unsaved;
use crate::views::sheet;

/// Whose workspace it is, the user by email: another one can sign in to the same account.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub(super) struct Whose {
    account: String,
    user: Option<String>,
}

pub(super) fn whose(stores: &Stores, cx: &App) -> Option<Whose> {
    let active = stores.accounts.read(cx).active()?;
    Some(Whose {
        account: active.id.clone(),
        user: active.user.as_ref().and_then(|u| u.email.clone()),
    })
}

/// Whether `now` is somebody else than `was`. A user not known yet is nobody else.
fn is_another(was: &Option<Whose>, now: &Option<Whose>) -> bool {
    match (was, now) {
        (Some(was), Some(now)) => {
            let users = was.user.as_ref().zip(now.user.as_ref());
            was.account != now.account || users.is_some_and(|(was, now)| was != now)
        }
        (None, None) => false,
        _ => true,
    }
}

/// The edits of one editor.
pub(super) enum Edits {
    Model(Box<model::kept::Edits>),
    Knowledge(knowledge::kept::Edits),
    Prompt(prompt::kept::Edits),
    Tool(tool::kept::Edits),
    Skill(skill::kept::Edits),
}

impl Edits {
    fn of(editor: &EditorView, cx: &App) -> Option<Self> {
        editor.is_dirty(cx).then(|| match editor {
            EditorView::Model(e) => Self::Model(Box::new(e.read(cx).edits(cx))),
            EditorView::Knowledge(e) => Self::Knowledge(e.read(cx).edits(cx)),
            EditorView::Prompt(e) => Self::Prompt(e.read(cx).edits(cx)),
            EditorView::Tool(e) => Self::Tool(e.read(cx).edits(cx)),
            EditorView::Skill(e) => Self::Skill(e.read(cx).edits(cx)),
        })
    }

    /// The item they are of; none for a new one.
    fn item(&self) -> Option<String> {
        match self {
            Self::Model(e) => e.id.clone(),
            Self::Knowledge(e) => e.id.clone(),
            Self::Prompt(e) => e.id.clone(),
            Self::Tool(e) => e.id.clone(),
            Self::Skill(e) => e.id.clone(),
        }
    }

    fn put_into(self, editor: &EditorView, window: &mut Window, cx: &mut App) {
        match (self, editor) {
            (Self::Model(k), EditorView::Model(e)) => {
                e.update(cx, |e, cx| e.take_edits(*k, window, cx))
            }
            (Self::Knowledge(k), EditorView::Knowledge(e)) => {
                e.update(cx, |e, cx| e.take_edits(k, window, cx))
            }
            (Self::Prompt(k), EditorView::Prompt(e)) => {
                e.update(cx, |e, cx| e.take_edits(k, window, cx))
            }
            (Self::Tool(k), EditorView::Tool(e)) => {
                e.update(cx, |e, cx| e.take_edits(k, window, cx))
            }
            (Self::Skill(k), EditorView::Skill(e)) => {
                e.update(cx, |e, cx| e.take_edits(k, window, cx))
            }
            _ => {}
        }
    }
}

#[derive(Default)]
struct Kept {
    edits: HashMap<Whose, HashMap<WorkspaceSection, Edits>>,
    /// The workspace in the main window, if it was opened.
    pane: Option<WeakEntity<WorkspacePane>>,
}

impl Global for Kept {}

impl WorkspacePane {
    pub(super) fn keeps_edits(&self, cx: &mut Context<Self>) {
        cx.default_global::<Kept>().pane = Some(cx.entity().downgrade());
        cx.on_release(|this, cx| this.keep_edits(cx)).detach();
    }

    /// The accounts are others. Gives whether this is another one's workspace now; what
    /// was typed is kept for the one before.
    pub(super) fn follows_account(&mut self, cx: &mut Context<Self>) -> bool {
        if self.stores.accounts.read(cx).list.is_none() {
            return false;
        }
        let now = whose(&self.stores, cx);
        let another = is_another(&self.whose, &now);
        if another {
            self.keep_edits(cx);
        }
        let user = |whose: &Option<Whose>| whose.as_ref()?.user.clone();
        if another || user(&now).is_some() {
            let is_known_now = user(&self.whose).is_none();
            self.whose = now;
            // What is kept is this user's, and comes back with the rights.
            if !another && is_known_now {
                self.load_access(cx);
            }
        }
        another
    }

    fn keep_edits(&self, cx: &mut App) {
        let Some(whose) = self.whose.clone() else {
            return;
        };
        let edits: Vec<_> = (self.editors.iter())
            .filter_map(|(section, editor)| Some((*section, Edits::of(editor, cx)?)))
            .collect();
        if !edits.is_empty() {
            let kept = &mut cx.default_global::<Kept>().edits;
            kept.entry(whose).or_default().extend(edits);
        }
    }

    /// What was kept is in its editors again. Called once the account's rights are known,
    /// which an editor is made with.
    pub(super) fn take_edits(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        let Some(whose) = self.whose.clone() else {
            return;
        };
        for (section, edits) in
            (cx.default_global::<Kept>().edits.remove(&whose)).unwrap_or_default()
        {
            // Somebody was faster, and writes in another one.
            if self.editors.get(&section).is_some_and(|e| e.is_dirty(cx)) {
                let kept = &mut cx.default_global::<Kept>().edits;
                kept.entry(whose.clone())
                    .or_default()
                    .insert(section, edits);
                continue;
            }
            self.open_now(section, edits.item(), window, cx);
            if let Some(editor) = self.editors.get(&section).cloned() {
                edits.put_into(&editor, window, cx);
            }
        }
    }
}

/// Whether anything typed is there that wasn't saved, in the workspace or elsewhere: of
/// `account`, or of anybody who is still among the accounts and in the sheet that is down.
pub fn has_edits(account: Option<&str>, cx: &App) -> bool {
    beside_a_sheet(account, cx) || account.is_none() && sheet::has_unsaved(cx)
}

/// [`has_edits`], but for a sheet that asks about its own.
pub(crate) fn beside_a_sheet(account: Option<&str>, cx: &App) -> bool {
    in_workspace(account, cx) || unsaved::any(account, cx)
}

pub(crate) fn in_workspace(account: Option<&str>, cx: &App) -> bool {
    let Some(kept) = cx.try_global::<Kept>() else {
        return false;
    };
    let is_it = |whose: &Whose| account.is_none_or(|account| whose.account == account);
    let pane = kept.pane.as_ref().and_then(|pane| pane.upgrade());
    let open = pane.as_ref().is_some_and(|pane| {
        let pane = pane.read(cx);
        pane.whose.as_ref().is_some_and(is_it) && pane.editors.values().any(|e| e.is_dirty(cx))
    });
    let stores = (pane.map(|pane| pane.read(cx).stores.clone()))
        .or_else(|| Some(cx.try_global::<AppState>()?.stores.clone()));
    // The edits of one that was signed out of can't be got back.
    let is_there = |whose: &Whose| {
        let Some(stores) = &stores else { return true };
        let accounts = stores.accounts.read(cx);
        accounts.list.is_none() || accounts.accounts().iter().any(|a| a.id == whose.account)
    };
    open || (kept.edits.keys()).any(|whose| is_it(whose) && is_there(whose))
}

/// Whether nothing would be lost of `account`'s edits, or anybody's, or `window` was told
/// to discard them.
pub async fn discards(window: AnyWindowHandle, account: Option<String>, cx: &mut AsyncApp) -> bool {
    if !cx.update(|cx| has_edits(account.as_deref(), cx)) {
        return true;
    }
    let ask = window.update(cx, |_, window, cx| {
        let l10n = cx.l10n();
        let spec = SheetSpec::new(
            l10n.desktop_discard_changes_title(),
            l10n.desktop_discard_changes_message(),
            l10n.desktop_discard(),
            l10n.cancel(),
        );
        present_sheet(window, spec.destructive(), cx)
    });
    match ask {
        Ok(ask) => ask.await,
        Err(_) => false,
    }
}

/// The account that `change` takes somebody away from, if it has edits.
pub(crate) fn lost_by(stores: &Stores, change: &AccountChange, cx: &App) -> Option<String> {
    let accounts = stores.accounts.read(cx);
    let active = accounts.active().map(|a| a.id.clone());
    match change {
        AccountChange::Remove { account_id } => {
            Some(account_id.clone()).filter(|account| has_edits(Some(account), cx))
        }
        // What is typed elsewhere waits for its account.
        AccountChange::Switch { account_id } => active
            .filter(|active| active != account_id)
            .filter(|account| in_workspace(Some(account), cx)),
        _ => None,
    }
}

/// The edits of `account`, or of all, were discarded, and the change that was asked about
/// went through. That the account is another one can be known before or after this: they
/// go from where they are kept and from the editors, which would be kept then.
pub(crate) fn forget(account: Option<&str>, cx: &mut App) {
    let goes = |whose: &Whose| account.is_none_or(|account| whose.account == account);
    let kept = cx.default_global::<Kept>();
    kept.edits.retain(|whose, _| !goes(whose));
    let Some(pane) = kept.pane.as_ref().and_then(|pane| pane.upgrade()) else {
        return;
    };
    pane.update(cx, |pane, cx| {
        if pane.whose.as_ref().is_some_and(goes) {
            pane.editors.clear();
            pane.editor_subscriptions.clear();
            pane.selected.clear();
            cx.notify();
        }
    });
}

/// Goes on with a Quit, once edits that aren't saved may go.
pub(crate) fn quit_with(cx: &mut App, then: impl FnOnce(&mut App) + 'static) {
    // With nothing to ask about, whoever quits waits for the saves.
    let may = if has_edits(None, cx) {
        may_quit(cx)
    } else {
        asks(cx)
    };
    let Some(may) = may else {
        return then(cx);
    };
    cx.spawn(async move |cx| {
        if may.await {
            cx.update(then);
        }
    })
    .detach();
}

/// Whether the app may quit, however that came about: what can be saved is first
/// ([`sheet::saves`]), and [`asks`] about what is left. None where there is neither.
pub fn may_quit(cx: &mut App) -> Option<Task<bool>> {
    if sheet::holds_still(cx) {
        return asks(cx);
    }
    let Some(saves) = sheet::saves(cx) else {
        return asks(cx);
    };
    Some(cx.spawn(async move |cx| {
        saves.await;
        match cx.update(asks) {
            Some(answer) => answer.await,
            None => true,
        }
    }))
}

/// Asks whether what is unsaved may go: on the sheet that is down, if one is. None where
/// nothing unsaved would go. While a question stands, or a sheet is at work, the answer is
/// no at once.
pub(crate) fn asks(cx: &mut App) -> Option<Task<bool>> {
    // Saving, or asking something.
    if sheet::holds_still(cx) {
        beep(cx);
        return Some(Task::ready(false));
    }
    if !has_edits(None, cx) {
        return None;
    }
    let down = sheet::current_window(cx);
    // Without a window there is nobody to ask, and no way to the edits either: an app
    // that can't show one isn't kept from ending.
    let Some(window) = down.or_else(|| window_to_ask(cx)) else {
        log::warn!("quit: no window to ask in about unsaved edits");
        return None;
    };
    if down.is_some() {
        let _ = window.update(cx, |_, window, cx| {
            conduit_components::chrome::activate(window, cx)
        });
    }
    if question_up(window, cx) {
        beep(cx);
        return Some(Task::ready(false));
    }
    Some(cx.spawn(async move |cx| discards(window, None, cx).await))
}

/// The window the app fronts with, brought forward, and opened where it was closed: the
/// main one, or the one that asks for a sign-in. The handles the app holds outlast their
/// windows.
fn window_to_ask(cx: &mut App) -> Option<AnyWindowHandle> {
    if cx.has_global::<AppState>() {
        crate::desktop::show_main(cx);
        return crate::windows::front_window(cx).or_else(|| cx.active_window());
    }
    let pane = (cx.try_global::<Kept>()).and_then(|kept| kept.pane.as_ref()?.upgrade());
    (pane.map(|pane| pane.read(cx).window)).or_else(|| cx.active_window())
}

#[cfg(test)]
mod tests;
