//! A channel's pane in the main window: [`ChannelPane`], made when a
//! channel is shown and closed when something else is.

use conduit_components::theme::ConduitTheme;
use conduit_daemon::RpcError;
use futures::future::BoxFuture;
use gpui_kit::prelude::*;
use gpui_kit::{AnyElement, App, Context, Entity, Window, div};

use super::AreaPane;
use crate::l10n::L10n;
use crate::stores::Stores;
use crate::stores::navigation::AreaItem;
use crate::stores::unsaved::{self, Typist};
use crate::views::channels::ChannelPane;
use crate::views::channels::words::{Now, kept_edits};

/// Opens the thread under message `thread` in channel `id`, the item just
/// selected: its pane is made here if it isn't drawn yet, so nothing waits
/// for it to be.
pub fn open_thread(
    pane: &mut AreaPane,
    id: &str,
    thread: String,
    window: &mut Window,
    cx: &mut Context<AreaPane>,
) {
    let item = AreaItem::Channel(id.to_string());
    if pane.stores.navigation.read(cx).selected_item() != Some(&item) {
        return;
    }
    sync(pane, Some(&item), window, cx);
    if let Some(view) = &pane.channel {
        view.update(cx, |p, cx| p.open_thread(thread, window, cx));
    }
}

/// Keeps the area pane's channel pane on the channel shown (`item`), or
/// closes it.
pub fn sync(
    pane: &mut AreaPane,
    item: Option<&AreaItem>,
    window: &mut Window,
    cx: &mut Context<AreaPane>,
) {
    let wanted = match item {
        Some(AreaItem::Channel(id)) => Some(id.clone()),
        _ => None,
    };
    let current = pane.channel.as_ref().map(|c| c.read(cx).channel_id.clone());
    if current == wanted {
        return;
    }
    close(pane, cx);
    if let Some(id) = wanted {
        let stores = pane.stores.clone();
        let account = active_account(pane, cx);
        let view = match pane.channel_words.take(account, &id) {
            Some(words) => cx.new(|cx| ChannelPane::with(stores, id, words, window, cx)),
            None => cx.new(|cx| ChannelPane::new(stores, id, window, cx)),
        };
        cx.observe(&view, |_, _, cx| cx.notify()).detach();
        pane.channel = Some(view);
    }
}

/// The selection moved: the channel pane closes unless it still shows
/// the channel selected.
pub fn on_navigation(pane: &mut AreaPane, cx: &mut Context<AreaPane>) {
    let selected = match pane.stores.navigation.read(cx).selected_item() {
        Some(AreaItem::Channel(id)) => Some(id.clone()),
        _ => None,
    };
    let keep = pane
        .channel
        .as_ref()
        .is_some_and(|c| Some(&c.read(cx).channel_id) == selected.as_ref());
    if !keep {
        close(pane, cx);
    }
}

/// The channel shown goes; what is written in it stays in the window.
fn close(pane: &mut AreaPane, cx: &mut Context<AreaPane>) {
    let Some(old) = pane.channel.take() else {
        return;
    };
    old.update(cx, |p, cx| p.close(cx));
    let (id, words) = {
        let old = old.read(cx);
        (old.channel_id.clone(), old.words.clone())
    };
    let active = active_account(pane, cx);
    pane.channel_words.keep(id, words, active.as_deref(), cx);
}

/// Channel `id` of `account` was left or deleted: what was written in it goes along.
pub fn forget(account: Option<String>, id: &str, cx: &mut App) {
    kept_edits::forget_channel(account.as_deref(), id, cx);
    let view = cx
        .try_global::<crate::AppState>()
        .and_then(|s| s.main_view.clone());
    if let Some(view) = view {
        let pane = view.read(cx).area_pane.clone();
        pane.update(cx, |p, _| drop(p.channel_words.take(account, id)));
    }
}

/// The app quits, or the account is left: what is written in channels and not stored
/// yet, to wait for.
pub fn keep_before_leaving(
    pane: &Entity<AreaPane>,
    cx: &mut App,
) -> Vec<BoxFuture<'static, Result<(), RpcError>>> {
    let pane = pane.read(cx);
    let mut all = pane.channel_words.all();
    all.extend(pane.channel.as_ref().map(|c| c.read(cx).words.clone()));
    (all.iter())
        .flat_map(|words| words.update(cx, |w, cx| w.keep_before_leaving(cx)))
        .collect()
}

/// Quit asks about what is being edited in the channels and typed in Hermes's rooms. The
/// edits go on in the next window.
pub fn asks_about_words(stores: &Stores, window: &Window, cx: &mut Context<AreaPane>) {
    kept_edits::page_opens(window.window_handle(), cx);
    let (pane, rooms) = (cx.entity().downgrade(), stores.hermes_rooms.clone());
    // Whose the accounts are now: the next list can name somebody else already.
    let accounts = stores.accounts.read(cx);
    if accounts.known_scope().is_some() {
        let (typist, listed) = (Typist::now(accounts, cx), accounts.scopes());
        rooms.update(cx, |h, _| h.follow_accounts(&typist, &listed));
    }
    let rooms_too = rooms.clone();
    // Those the panes hold go as the accounts' list tells of it.
    let forgets = move |account: Option<&str>, cx: &mut App| {
        kept_edits::forget(account, cx);
        rooms_too.update(cx, |h, _| h.forget_drafts(account));
    };
    let holds = move |scope: Option<&str>, cx: &App| {
        let pane = pane.upgrade();
        kept_edits::any(pane.as_ref().map(|pane| pane.read(cx)), scope, cx)
            || rooms.read(cx).has_drafts(scope, cx)
    };
    unsaved::asks_in("areas", holds, forgets, cx);
    unsaved::keeps_itself("channels", kept_edits::moves, cx);
    let id = cx.entity_id();
    cx.on_release(move |pane, cx| kept_edits::page_goes(id, pane, cx))
        .detach();
}

fn active_account(pane: &AreaPane, cx: &App) -> Option<String> {
    pane.stores.accounts.read(cx).active_in_session()
}

/// The accounts changed: see [`KeptWords::follow_accounts`]. Not while their
/// list is read again, which names nobody.
pub fn follow_accounts(pane: &mut AreaPane, cx: &mut Context<AreaPane>) {
    let accounts = pane.stores.accounts.read(cx);
    if accounts.known_scope().is_none() {
        return;
    }
    let (listed, scopes) = (accounts.accounts().to_vec(), accounts.scopes());
    let active = active_account(pane, cx);
    let rooms = pane.stores.hermes_rooms.clone();
    let typist = Typist::now(pane.stores.accounts.read(cx), cx);
    rooms.update(cx, |h, _| h.follow_accounts(&typist, &scopes));
    // A channel is of the Open WebUI account, whoever has the chats.
    let here = Typist::in_open_web_ui(pane.stores.accounts.read(cx), cx);
    let now = Now {
        has_chats: typist.scope == here.scope,
        typist: here,
    };
    pane.channel_words
        .follow_accounts(active.as_deref(), &listed, &now, cx);
    // The one shown, too: signing in to the same account as somebody else
    // leaves the selection where it is.
    if let Some(shown) = pane.channel.clone()
        && !shown.read(cx).words.clone().update(cx, |w, cx| {
            w.follow(active.as_deref());
            w.stays(&listed, &now, cx)
        })
    {
        shown.update(cx, |p, cx| p.close(cx));
        pane.channel = None;
        cx.notify();
    }
}

/// The channel's title as its open pane has it (`channels.open`, with
/// the list's fresher fields): a channel opened from a link, or just made,
/// before the list has it. Read from the area pane's own field, never
/// through the main view, which may be drawing this pane.
pub fn shown_title(pane: &AreaPane, item: &AreaItem, cx: &App) -> Option<String> {
    let AreaItem::Channel(id) = item else {
        return None;
    };
    let channel = pane.channel.as_ref()?.read(cx);
    (channel.channel_id == *id)
        .then(|| channel.title(cx))
        .flatten()
}

/// The toolbar's Members and More while a channel is shown.
pub fn toolbar_items(pane: &AreaPane, cx: &mut Context<AreaPane>) -> Option<AnyElement> {
    let channel = pane.channel.clone()?;
    if channel.read(cx).unavailable {
        return None;
    }
    Some(channel.update(cx, |p, cx| p.toolbar_items(cx)))
}

/// Channel `id`'s pane.
pub fn pane(area: &AreaPane, id: &str, title: &str, t: &ConduitTheme, l: &L10n) -> AnyElement {
    match &area.channel {
        Some(view) => div()
            .flex_1()
            .min_h_0()
            .flex()
            .child(view.clone())
            .into_any_element(),
        None => super::placeholder(&AreaItem::Channel(id.to_string()), title, t, l),
    }
}

#[cfg(test)]
mod tests {
    use conduit_protocol::methods;

    use super::*;
    use crate::stores::layout::LayoutStore;
    use crate::views::sheet::bench::bench;

    /// A link's thread opens in its channel, whether the channel is shown
    /// already or not, and goes with it: whatever is opened next has none.
    #[gpui_kit::test]
    fn a_links_thread_opens_in_its_channel(cx: &mut gpui_kit::TestAppContext) {
        let (daemon, stores, vcx) = bench(cx);
        let temp = crate::temp_dir_for_test();
        let layout = vcx.new(|_| LayoutStore::load(temp.path().join("layout.json")));
        let s = stores.clone();
        let (area, vcx) =
            vcx.add_window_view(move |window, cx| AreaPane::new(s, layout, window, cx));
        let show = |selection: Option<&str>, vcx: &mut gpui_kit::VisualTestContext| {
            stores.navigation.update(vcx, |n, cx| match selection {
                Some(id) => n.open_item(AreaItem::Channel(id.into()), cx),
                None => n.open("chat-a", cx),
            });
        };
        let thread = |channel: &str, thread: &str, vcx: &mut gpui_kit::VisualTestContext| {
            vcx.update(|window, cx| {
                area.update(cx, |p, cx| {
                    open_thread(p, channel, thread.into(), window, cx)
                })
            });
            vcx.run_until_parked();
        };
        let threads = || -> Vec<(String, String)> {
            daemon
                .calls::<methods::ChannelsMessages>()
                .iter()
                .filter_map(|c| {
                    let thread = c["parentId"].as_str()?;
                    Some((c["channelId"].as_str()?.into(), thread.into()))
                })
                .collect()
        };
        show(Some("c1"), vcx);
        thread("c1", "m7", vcx);
        assert_eq!(threads(), [("c1".into(), "m7".into())]);
        thread("c1", "m8", vcx);
        assert_eq!(threads().last(), Some(&("c1".into(), "m8".into())));

        // Another channel, or a chat, was opened before the thread could be;
        // the channel itself later opens without it.
        for next in [Some("c2"), None] {
            show(next, vcx);
            thread("c1", "m9", vcx);
            show(Some("c1"), vcx);
            vcx.run_until_parked();
            assert_eq!(threads().len(), 2, "{next:?}");
        }
    }
}
