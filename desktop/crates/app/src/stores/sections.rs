//! Which sidebar sections are closed, and which show all their items, per
//! account (`sidebar-sections.json`).
//!
//! A section is named by a key: an area (`notes`), or one of the Chats
//! area's own sections (`chats.pinned`, `chats.date.today`). A key no
//! section answers to any more (an area that became a top row) is kept as
//! it is and means nothing. Beside them, the workspace section and the
//! terminal server the top rows last opened, and the history the list
//! showed last (with Hermes beside the account). Each account
//! (an Open WebUI account by id; the Direct, Hermes and demo setups by
//! kind) keeps its own, as the phone keeps each account's tab. Apart from
//! the accounts, each Hermes connection keeps whether its list shows the
//! archived sessions. Saved a moment after a change, so a run of clicks
//! writes once.

use std::collections::{BTreeMap, BTreeSet};
use std::path::PathBuf;
use std::time::Duration;

use gpui_kit::{AsyncApp, Context, Task, WeakEntity};
use serde::{Deserialize, Serialize};

use crate::prefs;

/// One account's sections.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct SectionState {
    /// Closed sections, by key.
    pub collapsed: BTreeSet<String>,
    /// Areas listing every item rather than the first few.
    pub show_all: BTreeSet<String>,
    /// The workspace section last opened (the Workspace row opens it).
    #[serde(skip_serializing_if = "Option::is_none")]
    pub workspace: Option<String>,
    /// The terminal server last opened (the Terminal row opens it).
    #[serde(skip_serializing_if = "Option::is_none")]
    pub terminal: Option<String>,
    /// The history the list showed last (`chats` or `hermes`), with Hermes
    /// set up beside the account; none (an older file): the chats.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub history: Option<String>,
    /// Which chats the Chats section shows ([`ChatsShown::key`]); none (an
    /// older file), or one this build does not know: the active ones.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub chats_shown: Option<String>,
}

/// Which chats the account's Chats section shows, as Open WebUI's chat
/// list menu sets it: the active ones, the archived ones, or both.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum ChatsShown {
    #[default]
    Active,
    Archived,
    All,
}

impl ChatsShown {
    pub const ALL: [Self; 3] = [Self::Active, Self::Archived, Self::All];

    /// Its name in the sections file.
    pub fn key(self) -> &'static str {
        match self {
            Self::Active => "active",
            Self::Archived => "archived",
            Self::All => "all",
        }
    }

    fn of(key: &str) -> Self {
        Self::ALL
            .into_iter()
            .find(|c| c.key() == key)
            .unwrap_or_default()
    }

    /// Whether the archived chats are among them.
    pub fn archived(self) -> bool {
        self != Self::Active
    }
}

/// A Hermes connection's list, whichever account it is beside.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct HermesListState {
    /// Show Archived is ticked in the list's filter menu.
    pub show_archived: bool,
    /// The projects closed in it, by [`project_key`].
    #[serde(skip_serializing_if = "BTreeSet::is_empty")]
    pub closed_projects: BTreeSet<String>,
}

/// What a closed project is kept under: a project Hermes found by itself has
/// its folder's path for an id, which the file shouldn't hold. `None` is No
/// Project. FNV-1a, as the standard library's hashes may change.
pub fn project_key(id: Option<&str>) -> String {
    let hash = id.map(|id| {
        id.bytes().fold(0xcbf2_9ce4_8422_2325_u64, |h, b| {
            (h ^ u64::from(b)).wrapping_mul(0x0100_0000_01b3)
        })
    });
    hash.map_or("none".into(), |h| format!("{h:016x}"))
}

/// The file: each account's sections, by scope; each Hermes connection's
/// list, by its id (none: an older file, nothing ticked).
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct SectionsFile {
    pub accounts: BTreeMap<String, SectionState>,
    #[serde(skip_serializing_if = "BTreeMap::is_empty")]
    pub hermes: BTreeMap<String, HermesListState>,
}

pub struct SectionsStore {
    /// `None`: kept in memory only (tests, the fixtures).
    path: Option<PathBuf>,
    file: SectionsFile,
    /// The account the sections are this one's.
    scope: String,
    /// Bumped on every change, for the sidebar's rows cache.
    revision: u64,
    pending_save: Option<Task<()>>,
}

impl SectionsStore {
    pub fn load(path: Option<PathBuf>) -> Self {
        let file = path
            .as_deref()
            .map(prefs::load::<SectionsFile>)
            .unwrap_or_default();
        Self {
            path,
            file,
            scope: String::new(),
            revision: 0,
            pending_save: None,
        }
    }

    pub fn revision(&self) -> u64 {
        self.revision
    }

    pub fn scope(&self) -> &str {
        &self.scope
    }

    /// Another account's sections, from now on.
    pub fn set_scope(&mut self, scope: String, cx: &mut Context<Self>) {
        if self.scope != scope {
            self.scope = scope;
            self.revision += 1;
            cx.notify();
        }
    }

    fn state(&self) -> Option<&SectionState> {
        self.file.accounts.get(&self.scope)
    }

    /// The closed sections, by key.
    pub fn collapsed_keys(&self) -> Option<&BTreeSet<String>> {
        self.state().map(|s| &s.collapsed)
    }

    pub fn is_collapsed(&self, key: &str) -> bool {
        self.state().is_some_and(|s| s.collapsed.contains(key))
    }

    pub fn shows_all(&self, key: &str) -> bool {
        self.state().is_some_and(|s| s.show_all.contains(key))
    }

    /// Opens or closes section `key`.
    pub fn set_collapsed(&mut self, key: &str, collapsed: bool, cx: &mut Context<Self>) {
        if self.is_collapsed(key) == collapsed {
            return;
        }
        let state = self.file.accounts.entry(self.scope.clone()).or_default();
        if collapsed {
            state.collapsed.insert(key.to_string());
        } else {
            state.collapsed.remove(key);
        }
        self.changed(cx);
    }

    pub fn toggle_collapsed(&mut self, key: &str, cx: &mut Context<Self>) {
        let collapsed = !self.is_collapsed(key);
        self.set_collapsed(key, collapsed, cx);
    }

    /// Lists every item of area `key`, or the first few again.
    pub fn set_show_all(&mut self, key: &str, all: bool, cx: &mut Context<Self>) {
        if self.shows_all(key) == all {
            return;
        }
        let state = self.file.accounts.entry(self.scope.clone()).or_default();
        if all {
            state.show_all.insert(key.to_string());
        } else {
            state.show_all.remove(key);
        }
        self.changed(cx);
    }

    /// The workspace section last opened, by id.
    pub fn last_workspace(&self) -> Option<&str> {
        self.state().and_then(|s| s.workspace.as_deref())
    }

    /// The terminal server last opened, by id.
    pub fn last_terminal(&self) -> Option<&str> {
        self.state().and_then(|s| s.terminal.as_deref())
    }

    /// The history the list showed last, by id.
    pub fn last_history(&self) -> Option<&str> {
        self.state().and_then(|s| s.history.as_deref())
    }

    /// Which chats the account's Chats section shows.
    pub fn chats_shown(&self) -> ChatsShown {
        self.state()
            .and_then(|s| s.chats_shown.as_deref())
            .map(ChatsShown::of)
            .unwrap_or_default()
    }

    /// Shows `shown` in the account's Chats section from now on (never for
    /// no account).
    pub fn set_chats_shown(&mut self, shown: ChatsShown, cx: &mut Context<Self>) {
        if self.scope.is_empty() || self.chats_shown() == shown {
            return;
        }
        let state = self.file.accounts.entry(self.scope.clone()).or_default();
        state.chats_shown = Some(shown.key().to_string());
        self.changed(cx);
    }

    /// Remembers the history the list shows, for this account.
    pub fn set_last_history(&mut self, id: &str, cx: &mut Context<Self>) {
        if self.scope.is_empty() || self.last_history() == Some(id) {
            return;
        }
        let state = self.file.accounts.entry(self.scope.clone()).or_default();
        state.history = Some(id.to_string());
        self.changed(cx);
    }

    /// Workspace section `id` was opened. Nothing is kept before the
    /// sections know whose they are.
    pub fn set_last_workspace(&mut self, id: &str, cx: &mut Context<Self>) {
        if self.scope.is_empty() || self.last_workspace() == Some(id) {
            return;
        }
        let state = self.file.accounts.entry(self.scope.clone()).or_default();
        state.workspace = Some(id.to_string());
        self.changed(cx);
    }

    /// Terminal server `id` was opened (as above, never for no account).
    pub fn set_last_terminal(&mut self, id: &str, cx: &mut Context<Self>) {
        if self.scope.is_empty() || self.last_terminal() == Some(id) {
            return;
        }
        let state = self.file.accounts.entry(self.scope.clone()).or_default();
        state.terminal = Some(id.to_string());
        self.changed(cx);
    }

    /// Whether Hermes connection `connection`'s list shows its archived
    /// sessions.
    pub fn shows_hermes_archived(&self, connection: &str) -> bool {
        self.file
            .hermes
            .get(connection)
            .is_some_and(|h| h.show_archived)
    }

    pub fn set_hermes_archived(&mut self, connection: &str, on: bool, cx: &mut Context<Self>) {
        if self.shows_hermes_archived(connection) == on {
            return;
        }
        self.file
            .hermes
            .entry(connection.to_string())
            .or_default()
            .show_archived = on;
        self.changed(cx);
    }

    /// The projects closed in Hermes connection `connection`'s list, by
    /// [`project_key`].
    pub fn closed_projects(&self, connection: &str) -> Option<&BTreeSet<String>> {
        self.file.hermes.get(connection).map(|h| &h.closed_projects)
    }

    /// Opens or closes project `id` (`None`: No Project) in `connection`'s list.
    pub fn set_project_closed(
        &mut self,
        connection: &str,
        id: Option<&str>,
        closed: bool,
        cx: &mut Context<Self>,
    ) {
        let key = project_key(id);
        let held = self
            .closed_projects(connection)
            .is_some_and(|c| c.contains(&key));
        if held == closed {
            return;
        }
        let list = self.file.hermes.entry(connection.to_string()).or_default();
        if closed {
            list.closed_projects.insert(key);
        } else {
            list.closed_projects.remove(&key);
        }
        self.changed(cx);
    }

    fn changed(&mut self, cx: &mut Context<Self>) {
        self.revision += 1;
        cx.notify();
        if self.path.is_none() {
            return;
        }
        self.pending_save = Some(cx.spawn(
            async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
                cx.background_executor()
                    .timer(Duration::from_millis(300))
                    .await;
                let _ = this.update(cx, |s, _| s.save_now());
            },
        ));
    }

    pub fn save_now(&self) {
        if let Some(path) = &self.path
            && let Err(e) = prefs::save(path, &self.file)
        {
            log::error!("could not save {}: {e}", path.display());
        }
    }
}

#[cfg(test)]
mod tests {
    use gpui_kit::{AppContext as _, TestAppContext};

    use super::*;

    #[gpui_kit::test]
    fn each_account_keeps_its_own_sections_across_launches(cx: &mut TestAppContext) {
        let temp = crate::temp_dir_for_test();
        let dir = temp.path().to_path_buf();
        let path = dir.join("sidebar-sections.json");
        let store = cx.new(|_| SectionsStore::load(Some(path.clone())));
        store.update(cx, |s, cx| {
            s.set_scope("account-a".into(), cx);
            s.toggle_collapsed("notes", cx);
            s.set_show_all("channels", true, cx);
            s.set_scope("direct".into(), cx);
            assert!(!s.is_collapsed("notes"), "another account starts open");
            s.set_collapsed("chats.pinned", true, cx);
            s.set_chats_shown(ChatsShown::Archived, cx);
            s.set_scope("account-a".into(), cx);
            assert_eq!(s.chats_shown(), ChatsShown::Active, "another account's");
            s.save_now();
        });
        let again = SectionsStore::load(Some(path.clone()));
        let read = |scope: &str| again.file.accounts.get(scope).cloned().unwrap_or_default();
        assert!(read("account-a").collapsed.contains("notes"));
        assert!(read("account-a").show_all.contains("channels"));
        assert!(read("direct").collapsed.contains("chats.pinned"));
        assert!(!read("direct").collapsed.contains("notes"));
        assert_eq!(read("direct").chats_shown.as_deref(), Some("archived"));
        let _ = std::fs::remove_dir_all(dir);
    }

    /// A closed project is the connection's, and the file holds no folder.
    #[gpui_kit::test]
    fn a_closed_project_is_kept_by_connection_without_its_folder(cx: &mut TestAppContext) {
        let temp = crate::temp_dir_for_test();
        let path = temp.path().join("sidebar-sections.json");
        let folder = "/Users/sam/code/lighthouse";
        let store = cx.new(|_| SectionsStore::load(Some(path.clone())));
        store.update(cx, |s, cx| {
            s.set_project_closed("shed", Some(folder), true, cx);
            s.set_project_closed("shed", None, true, cx);
            s.set_project_closed("shed", Some("p_tide"), true, cx);
            s.set_project_closed("shed", Some("p_tide"), false, cx);
            s.save_now();
        });
        assert!(
            !std::fs::read_to_string(&path)
                .unwrap()
                .contains("lighthouse")
        );
        let again = SectionsStore::load(Some(path));
        assert_eq!(
            again.closed_projects("shed"),
            Some(&[project_key(Some(folder)), project_key(None)].into())
        );
        assert_eq!(again.closed_projects("lab"), None, "another connection's");
    }

    /// Before the sections know whose they are, nothing is remembered
    /// under no account.
    #[gpui_kit::test]
    fn nothing_is_remembered_for_no_account(cx: &mut TestAppContext) {
        let store = cx.new(|_| SectionsStore::load(None));
        store.update(cx, |s, cx| {
            s.set_last_workspace("tools", cx);
            s.set_last_terminal("box", cx);
            assert!(s.file.accounts.is_empty(), "{:?}", s.file.accounts);
        });
    }

    /// A file as 0.2.0 wrote it, with keys for areas that are top rows
    /// now: it loads, its other keys still count, and saving keeps every
    /// key as it was, beside the workspace section and terminal each
    /// account opened last.
    #[gpui_kit::test]
    fn an_older_file_loads_and_keeps_its_keys(cx: &mut TestAppContext) {
        let temp = crate::temp_dir_for_test();
        let path = temp.path().join("sidebar-sections.json");
        let old = r#"{
  "accounts": {
    "account:a": {
      "collapsed": ["calendar", "chats.pinned", "notes", "terminal", "workspace"],
      "showAll": ["automations", "channels", "notes"]
    },
    "direct": {
      "collapsed": ["chats.date.today"],
      "showAll": []
    }
  }
}"#;
        std::fs::write(&path, old).unwrap();
        let store = cx.new(|_| SectionsStore::load(Some(path.clone())));
        store.update(cx, |s, cx| {
            s.set_scope("account:a".into(), cx);
            assert!(s.is_collapsed("chats.pinned") && s.is_collapsed("notes"));
            assert!(s.shows_all("channels"));
            assert_eq!(s.last_workspace(), None);
            assert_eq!(s.last_history(), None, "an older file: the chats");
            assert_eq!(s.chats_shown(), ChatsShown::Active, "an older file");
            assert!(
                !s.shows_hermes_archived("shed"),
                "an older file: nothing ticked"
            );
            s.set_hermes_archived("shed", true, cx);
            s.set_collapsed("hermes.date.today", true, cx);
            s.set_last_history("hermes", cx);
            s.set_last_workspace("prompts", cx);
            s.set_last_terminal("box", cx);
            s.set_scope("direct".into(), cx);
            assert_eq!(s.last_workspace(), None, "another account's");
            assert!(
                s.shows_hermes_archived("shed"),
                "the connection's, beside any account"
            );
            assert!(!s.shows_hermes_archived("lab"), "another connection's");
            s.save_now();
        });
        let again = SectionsStore::load(Some(path.clone()));
        let a = again.file.accounts["account:a"].clone();
        let keys = |set: &BTreeSet<String>| set.iter().cloned().collect::<Vec<_>>();
        assert_eq!(
            keys(&a.collapsed),
            [
                "calendar",
                "chats.pinned",
                "hermes.date.today",
                "notes",
                "terminal",
                "workspace"
            ]
        );
        assert_eq!(keys(&a.show_all), ["automations", "channels", "notes"]);
        assert_eq!(a.workspace.as_deref(), Some("prompts"));
        assert_eq!(a.terminal.as_deref(), Some("box"));
        assert_eq!(a.history.as_deref(), Some("hermes"));
        assert_eq!(again.file.accounts["direct"].history, None);
        assert!(again.shows_hermes_archived("shed"));
        assert!(
            again.file.accounts["direct"]
                .collapsed
                .contains("chats.date.today")
        );
    }

    /// The list's sections read a file as 0.2.0 wrote it and as 0.2.1
    /// writes it the same way: Folders, now a section beside Chats, is
    /// closed by the key it was closed by inside Chats; Chats and Notes
    /// keep theirs; Models, new, starts open. Hermes's list, whose keys
    /// are new, has every section open and nothing filtered.
    #[gpui_kit::test]
    fn the_sections_read_older_files_as_they_meant(cx: &mut TestAppContext) {
        use crate::stores::navigation::Area;
        use crate::stores::navigation::AreaItem as AreaItemRef;
        use crate::views::sidebar_model::{ChatParts, ListGroup, SidebarItem, compose};
        let folder: conduit_protocol::FolderSummary =
            serde_json::from_value(serde_json::json!({"id": "garden", "name": "Garden"})).unwrap();
        let chat: conduit_protocol::ChatSummary = serde_json::from_value(
            serde_json::json!({"id": "c1", "title": "c1", "updatedAtMs": 0}),
        )
        .unwrap();
        let model: conduit_protocol::ModelSummary =
            serde_json::from_value(serde_json::json!({"id": "kestrel", "name": "Kestrel"}))
                .unwrap();
        // 0.2.0 kept the Folders sub-section's state under `chats.folders`
        // and had areas still listed (Terminal) as sections; 0.2.1's file
        // (main's until this change) adds the workspace section opened
        // last and the history shown last.
        let files = [
            r#"{"accounts": {"account:a": {
                "collapsed": ["chats.folders", "notes", "terminal"],
                "showAll": ["channels"]}}}"#,
            r#"{"accounts": {"account:a": {
                "collapsed": ["chats.folders", "notes"],
                "showAll": [], "workspace": "prompts", "history": "hermes"}}}"#,
        ];
        for old in files {
            let temp = crate::temp_dir_for_test();
            let path = temp.path().join("sidebar-sections.json");
            std::fs::write(&path, old).unwrap();
            let store = cx.new(|_| SectionsStore::load(Some(path.clone())));
            store.update(cx, |s, cx| s.set_scope("account:a".into(), cx));
            let headings = store.read_with(cx, |s, _| {
                compose(
                    &[Area::Chats, Area::Notes],
                    ChatParts {
                        models: vec![SidebarItem::Model(model.clone())],
                        folders: vec![SidebarItem::Folder {
                            folder: folder.clone(),
                            depth: 0,
                            expanded: false,
                            count: 0,
                        }],
                        chats: vec![SidebarItem::Chat {
                            chat: chat.clone(),
                            depth: 0,
                        }],
                    },
                    |_| vec![],
                    |key| s.is_collapsed(key),
                )
                .into_iter()
                .filter_map(|r| match r {
                    SidebarItem::GroupHeader { group, expanded } => Some((group.id(), expanded)),
                    SidebarItem::AreaHeader { area, expanded } => Some((area.id(), expanded)),
                    _ => None,
                })
                .collect::<Vec<_>>()
            });
            assert_eq!(
                headings,
                [
                    (ListGroup::Models.id(), true),
                    ("notes", false),
                    (ListGroup::Folders.id(), false),
                    ("chats", true),
                ],
                "{old}"
            );
            // Hermes's list: every section open, nothing filtered.
            let session = |id: &str, pinned: bool| -> conduit_protocol::HermesSessionDto {
                serde_json::from_value(serde_json::json!({
                    "id": id, "chatId": format!("local:hermes_{id}"), "pinned": pinned,
                }))
                .unwrap()
            };
            let hermes = conduit_protocol::HermesSessions {
                sessions: vec![session("p1", true), session("s1", false)],
                archived: vec![session("a1", false)],
                ..Default::default()
            };
            let rows = store.read_with(cx, |s, _| {
                crate::views::sidebar_model::area_rows(
                    Area::Hermes,
                    &crate::views::sidebar_model::AreaLists {
                        hermes: Some(&hermes),
                        collapsed: s.collapsed_keys(),
                        hermes_archived: s.shows_hermes_archived("shed"),
                        ..Default::default()
                    },
                    false,
                    &crate::views::sidebar_model::list_now(),
                )
            });
            let ids: Vec<&AreaItemRef> = rows.iter().filter_map(SidebarItem::area_item).collect();
            assert_eq!(
                ids,
                [
                    &AreaItemRef::HermesSession("p1".into()),
                    &AreaItemRef::HermesSession("s1".into()),
                ],
                "{old}"
            );
        }
    }
}
