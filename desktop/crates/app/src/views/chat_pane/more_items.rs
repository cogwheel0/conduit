//! The open chat's More items by the core's rule (`chatPageMoreItems`), read
//! from what the wire already carries (the chat's summary and details, and
//! the Chat Settings entry the composer last asked for). A copy, as the
//! iPhone's Swift one is, held to the same `chat_page/more_items.json`: the
//! menu bar cannot wait for a round trip, since AppKit validates its items
//! as it draws them.

use conduit_protocol::ChatSettingsEntry;
use gpui_kit::App;

use super::ChatPane;

/// An item of the chat page's More menu (the core's `ChatPageMoreItem`).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum MoreItem {
    Pin,
    Unpin,
    Archive,
    Unarchive,
    Share,
    Rename,
    /// A Hermes session's read mark.
    MarkRead,
    MarkUnread,
    GenerateTitle,
    Duplicate,
    Move,
    /// Chat Settings: the editor.
    ChatSettings,
    /// Chat Settings Applied: what applies, read only.
    ChatSettingsApplied,
    HermesContext,
    Export,
    Delete,
}

/// What the rule decides from.
#[derive(Clone, Debug, PartialEq)]
pub struct MoreInputs {
    /// A chat is open (not a new one).
    pub chat: bool,
    pub temporary: bool,
    pub hermes: bool,
    pub read_only: bool,
    pub pinned: bool,
    pub archived: bool,
    pub share: bool,
    pub generate_title: bool,
    pub duplicate: bool,
    pub r#move: bool,
    /// Not where the Open WebUI account may not delete chats.
    pub delete: bool,
    pub export: bool,
    pub chat_settings: ChatSettingsEntry,
    pub hermes_context: bool,
    /// A Hermes session's read state; none where its server does not track
    /// reading.
    pub unread: Option<bool>,
}

impl Default for MoreInputs {
    fn default() -> Self {
        Self {
            chat: false,
            temporary: false,
            hermes: false,
            read_only: false,
            pinned: false,
            archived: false,
            share: false,
            generate_title: false,
            duplicate: false,
            r#move: false,
            delete: true,
            export: false,
            chat_settings: ChatSettingsEntry::None,
            hermes_context: false,
            unread: None,
        }
    }
}

/// The core's `chatPageMoreItems`, in its order.
pub fn more_items(i: &MoreInputs) -> Vec<MoreItem> {
    // `read_only` means something else for each: another user's Open WebUI
    // chat takes no changes (only Export), while a Hermes session another
    // Hermes app owns keeps every session command, as Hermes Desktop offers.
    let own = i.chat && !i.temporary && (i.hermes || !i.read_only);
    let mut items = vec![];
    if own {
        // An archived Hermes session is pinned again only once unarchived.
        if !(i.hermes && i.archived) {
            items.push(if i.pinned {
                MoreItem::Unpin
            } else {
                MoreItem::Pin
            });
        }
        items.push(if i.archived {
            MoreItem::Unarchive
        } else {
            MoreItem::Archive
        });
        match (i.hermes, i.unread) {
            (true, Some(true)) => items.push(MoreItem::MarkRead),
            (true, Some(false)) => items.push(MoreItem::MarkUnread),
            _ => {}
        }
        if i.share {
            items.push(MoreItem::Share);
        }
        items.push(MoreItem::Rename);
        if i.generate_title {
            items.push(MoreItem::GenerateTitle);
        }
        if i.duplicate {
            items.push(MoreItem::Duplicate);
        }
        if i.r#move {
            items.push(MoreItem::Move);
        }
    }
    match i.chat_settings {
        ChatSettingsEntry::Editor => items.push(MoreItem::ChatSettings),
        ChatSettingsEntry::Applied => items.push(MoreItem::ChatSettingsApplied),
        _ => {}
    }
    if i.hermes_context {
        items.push(MoreItem::HermesContext);
    }
    if i.chat && i.export {
        items.push(MoreItem::Export);
    }
    if own && i.delete {
        items.push(MoreItem::Delete);
    }
    items
}

impl ChatPane {
    /// The rule's inputs for what this pane shows.
    pub fn more_inputs(&self, cx: &App) -> MoreInputs {
        let mut inputs = MoreInputs {
            chat_settings: self.settings_offer.chat_settings,
            ..MoreInputs::default()
        };
        let Some(chat) = self.chat.as_ref() else {
            return inputs;
        };
        let store = chat.store.read(cx);
        let Some(detail) = store.detail.as_ref() else {
            return inputs;
        };
        // The listed summary is the newer one (a pin or an archive lands
        // there first); the detail's until the chat is listed.
        let listed = self
            .stores
            .chat_list
            .read(cx)
            .find(&detail.summary.id)
            .cloned();
        let summary = listed.as_ref().unwrap_or(&detail.summary);
        inputs.chat = true;
        inputs.temporary = store.temporary || detail.temporary;
        inputs.hermes = detail.hermes.is_some();
        inputs.read_only = store.read_only()
            || summary.read_only
            || detail.hermes.as_ref().is_some_and(|h| h.read_only);
        inputs.pinned = summary.pinned;
        inputs.archived = summary.archived;
        inputs.share = summary.menu.share;
        inputs.generate_title = summary.menu.generate_title;
        inputs.duplicate = summary.menu.duplicate;
        inputs.r#move = summary.menu.r#move;
        inputs.delete = summary.menu.delete;
        inputs.export = detail.abilities.export;
        inputs.hermes_context = detail.abilities.hermes_context;
        // A Hermes chat's own state is its session's, as the list has it.
        if let Some(hermes) = detail.hermes.as_ref()
            && let Some(session) = self
                .stores
                .areas
                .read(cx)
                .hermes_session(&hermes.session_id)
        {
            inputs.pinned = session.pinned;
            inputs.archived = session.archived;
            inputs.unread = session.unread;
        }
        // Another user's chat has no Chat Settings of its own (the core's
        // entry rule gives none there): an offer still held from the last
        // chat is not this one's.
        if inputs.read_only {
            inputs.chat_settings = ChatSettingsEntry::None;
        }
        inputs
    }

    /// The open chat's More items, by the rule.
    pub fn more_items(&self, cx: &App) -> Vec<MoreItem> {
        more_items(&self.more_inputs(cx))
    }
}

#[cfg(test)]
mod shared_case_tests {
    use super::*;
    use crate::shared_cases::{bool_at, cases_at, same, str_at, strings_at, verdict};

    const FILE: &str = "chat_page/more_items.json";

    fn name(item: MoreItem) -> &'static str {
        match item {
            MoreItem::Pin => "pin",
            MoreItem::Unpin => "unpin",
            MoreItem::Archive => "archive",
            MoreItem::Unarchive => "unarchive",
            MoreItem::Share => "share",
            MoreItem::Rename => "rename",
            MoreItem::MarkRead => "markRead",
            MoreItem::MarkUnread => "markUnread",
            MoreItem::GenerateTitle => "generateTitle",
            MoreItem::Duplicate => "duplicate",
            MoreItem::Move => "move",
            MoreItem::ChatSettings => "chatSettings",
            MoreItem::ChatSettingsApplied => "chatSettingsApplied",
            MoreItem::HermesContext => "hermesContext",
            MoreItem::Export => "export",
            MoreItem::Delete => "delete",
        }
    }

    #[test]
    fn the_core_shared_more_item_cases() {
        let mut results = vec![];
        for case in cases_at(FILE, "cases") {
            let f = case.take(&["inputs", "expected"]);
            let i = f["inputs"].as_object().expect("inputs");
            let flag = |key| bool_at(i, key, false);
            let inputs = MoreInputs {
                chat: flag("chat"),
                temporary: flag("temporary"),
                hermes: flag("hermes"),
                read_only: flag("readOnly"),
                pinned: flag("pinned"),
                archived: flag("archived"),
                share: flag("share"),
                generate_title: flag("generateTitle"),
                duplicate: flag("duplicate"),
                r#move: flag("move"),
                delete: bool_at(i, "delete", true),
                export: flag("export"),
                chat_settings: match str_at(i, "chatSettings") {
                    None | Some("none") => ChatSettingsEntry::None,
                    Some("editor") => ChatSettingsEntry::Editor,
                    Some("applied") => ChatSettingsEntry::Applied,
                    Some(other) => panic!("{}: chatSettings {other}", case.name),
                },
                hermes_context: flag("hermesContext"),
                unread: i.get("unread").and_then(|v| v.as_bool()),
            };
            for key in i.keys() {
                assert!(
                    [
                        "chat",
                        "temporary",
                        "hermes",
                        "readOnly",
                        "pinned",
                        "archived",
                        "share",
                        "generateTitle",
                        "duplicate",
                        "move",
                        "delete",
                        "export",
                        "chatSettings",
                        "hermesContext",
                        "unread",
                    ]
                    .contains(&key.as_str()),
                    "{}: an input this test does not read: {key}",
                    case.name
                );
            }
            let got: Vec<&str> = more_items(&inputs).into_iter().map(name).collect();
            let want = strings_at(f, "expected");
            let want: Vec<&str> = want.iter().map(String::as_str).collect();
            results.push((case.name.clone(), same(got, want)));
        }
        verdict(FILE, results, &[]);
    }
}
