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
//! kind) keeps its own, as the phone keeps each account's tab. Saved a
//! moment after a change, so a run of clicks writes once.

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
}

/// The file: each account's sections, by scope.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct SectionsFile {
    pub accounts: BTreeMap<String, SectionState>,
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
            s.save_now();
        });
        let again = SectionsStore::load(Some(path.clone()));
        let read = |scope: &str| again.file.accounts.get(scope).cloned().unwrap_or_default();
        assert!(read("account-a").collapsed.contains("notes"));
        assert!(read("account-a").show_all.contains("channels"));
        assert!(read("direct").collapsed.contains("chats.pinned"));
        assert!(!read("direct").collapsed.contains("notes"));
        let _ = std::fs::remove_dir_all(dir);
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
            s.set_last_history("hermes", cx);
            s.set_last_workspace("prompts", cx);
            s.set_last_terminal("box", cx);
            s.set_scope("direct".into(), cx);
            assert_eq!(s.last_workspace(), None, "another account's");
            s.save_now();
        });
        let again = SectionsStore::load(Some(path.clone()));
        let a = again.file.accounts["account:a"].clone();
        let keys = |set: &BTreeSet<String>| set.iter().cloned().collect::<Vec<_>>();
        assert_eq!(
            keys(&a.collapsed),
            ["calendar", "chats.pinned", "notes", "terminal", "workspace"]
        );
        assert_eq!(keys(&a.show_all), ["automations", "channels", "notes"]);
        assert_eq!(a.workspace.as_deref(), Some("prompts"));
        assert_eq!(a.terminal.as_deref(), Some("box"));
        assert_eq!(a.history.as_deref(), Some("hermes"));
        assert_eq!(again.file.accounts["direct"].history, None);
        assert!(
            again.file.accounts["direct"]
                .collapsed
                .contains("chats.date.today")
        );
    }

    /// The list's sections read a file as 0.2.0 wrote it and as 0.2.1
    /// writes it the same way: Folders, now a section beside Chats, is
    /// closed by the key it was closed by inside Chats; Chats and Notes
    /// keep theirs; Models, new, starts open.
    #[gpui_kit::test]
    fn the_sections_read_older_files_as_they_meant(cx: &mut TestAppContext) {
        use crate::stores::navigation::Area;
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
        // and had areas still listed (Terminal) as sections; main's file
        // (0.2.1) adds the workspace section opened last.
        let files = [
            r#"{"accounts": {"account:a": {
                "collapsed": ["chats.folders", "notes", "terminal"],
                "showAll": ["channels"]}}}"#,
            r#"{"accounts": {"account:a": {
                "collapsed": ["chats.folders", "notes"],
                "showAll": [], "workspace": "prompts"}}}"#,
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
        }
    }
}
