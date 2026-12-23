//! A channel's pane in the main window: [`ChannelPane`], made when a
//! channel is shown and closed when something else is.

use conduit_components::theme::ConduitTheme;
use gpui_kit::prelude::*;
use gpui_kit::{AnyElement, App, Context, Window, div};

use super::AreaPane;
use crate::l10n::L10n;
use crate::stores::navigation::AreaItem;
use crate::views::channels::ChannelPane;

/// Keeps the area pane's channel pane on the channel shown (`item`), at the
/// thread a link asked for, or closes it.
pub fn sync(
    pane: &mut AreaPane,
    item: Option<&AreaItem>,
    window: &mut Window,
    cx: &mut Context<AreaPane>,
) {
    sync_pane(pane, item, window, cx);
    let Some(view) = pane.channel.clone() else {
        return;
    };
    let id = view.read(cx).channel_id.clone();
    let navigation = pane.stores.navigation.clone();
    if let Some(thread) = navigation.update(cx, |n, _| n.take_channel_thread(&id)) {
        // After this frame: opening it moves the focus.
        window.defer(cx, move |window, cx| {
            view.update(cx, |p, cx| p.open_thread(thread, window, cx));
        });
    }
}

fn sync_pane(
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
    if let Some(old) = pane.channel.take() {
        old.update(cx, |p, cx| p.close(cx));
    }
    if let Some(id) = wanted {
        let stores = pane.stores.clone();
        let view = cx.new(|cx| ChannelPane::new(stores, id, window, cx));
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
    if !keep && let Some(old) = pane.channel.take() {
        old.update(cx, |p, cx| p.close(cx));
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
    /// already or not, and only there.
    #[gpui_kit::test]
    fn a_links_thread_opens_in_its_channel(cx: &mut gpui_kit::TestAppContext) {
        let (daemon, stores, vcx) = bench(cx);
        let temp = crate::temp_dir_for_test();
        let layout = vcx.new(|_| LayoutStore::load(temp.path().join("layout.json")));
        let s = stores.clone();
        let (_area, vcx) =
            vcx.add_window_view(move |window, cx| AreaPane::new(s, layout, window, cx));
        let ask = |channel: &str, thread: &str, vcx: &mut gpui_kit::VisualTestContext| {
            stores.navigation.update(vcx, |n, cx| {
                n.open_item(AreaItem::Channel(channel.into()), cx);
                n.ask_channel_thread(thread.into(), cx);
            });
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
        ask("c1", "m7", vcx);
        vcx.run_until_parked();
        assert_eq!(threads(), [("c1".into(), "m7".into())]);
        ask("c1", "m8", vcx);
        vcx.run_until_parked();
        assert_eq!(threads().last(), Some(&("c1".into(), "m8".into())));

        // Another channel is opened before the pane is drawn at the link's.
        stores.navigation.update(vcx, |n, cx| {
            n.open_item(AreaItem::Channel("c1".into()), cx);
            n.ask_channel_thread("m9".into(), cx);
            n.open_item(AreaItem::Channel("c2".into()), cx);
        });
        vcx.run_until_parked();
        assert_eq!(threads().len(), 2);
    }
}
