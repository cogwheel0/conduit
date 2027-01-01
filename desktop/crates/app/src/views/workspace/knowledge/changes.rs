//! Rename, Move, Remove and Delete of a base's files and folders: shown at once, over
//! every list that comes meanwhile, and as they were where the server refuses.

use conduit_protocol::{WorkspaceDirectoryOp, WorkspaceFile, WorkspaceFileOp, WorkspaceFiles};
use futures::channel::oneshot;
use gpui_kit::Context;

use super::{KnowledgeEditor, WorkspaceRequest};
use crate::l10n::ActiveL10n as _;
use crate::views::workspace::editor;

/// A change the server has not answered yet.
pub(super) struct Change {
    id: u64,
    asked: WorkspaceRequest,
    /// The file it is of, as it was shown before it.
    file: Option<WorkspaceFile>,
    /// When it was asked for: a renamed file is the one changed last.
    at_ms: i64,
}

impl Change {
    fn apply(&self, files: &mut WorkspaceFiles) {
        match &self.asked {
            WorkspaceRequest::File(asked) => {
                let id = &asked.file_id;
                let to = asked.directory_id.as_deref().unwrap_or_default();
                match asked.op {
                    WorkspaceFileOp::Rename => {
                        let Some(name) = &asked.filename else { return };
                        for file in files.pending.iter_mut().filter(|f| f.id == *id) {
                            file.filename = name.clone();
                        }
                        if let Some(at) = files.files.iter().position(|f| f.id == *id) {
                            let mut file = files.files.remove(at);
                            file.filename = name.clone();
                            file.updated_at_ms = Some(self.at_ms);
                            files.files.insert(0, file);
                        }
                    }
                    WorkspaceFileOp::Move if files.directory_id == to => {
                        let here = files.files.iter().any(|f| f.id == *id);
                        let Some(file) = self.file.as_ref().filter(|_| !here) else {
                            return;
                        };
                        // The server's order: the one changed last first.
                        let mut listed = files.files.iter();
                        let next = listed.position(|f| f.updated_at_ms < file.updated_at_ms);
                        // Behind what was read of the folder: the next page brings it.
                        if next.is_none() && files.has_more {
                            return;
                        }
                        let at = next.unwrap_or(files.files.len());
                        files.files.insert(at, file.clone());
                        files.total += 1;
                    }
                    WorkspaceFileOp::Move => without(files, id),
                    WorkspaceFileOp::Remove | WorkspaceFileOp::Delete => {
                        without(files, id);
                        files.pending.retain(|f| f.id != *id);
                    }
                    WorkspaceFileOp::Reindex | WorkspaceFileOp::Unknown => {}
                }
            }
            WorkspaceRequest::Directory(asked) => {
                let Some(id) = &asked.directory_id else {
                    return;
                };
                match asked.op {
                    WorkspaceDirectoryOp::Rename => {
                        // A name another has is the server's to refuse.
                        let mut others = files.directories.iter().filter(|d| d.id != *id);
                        if others.any(|d| d.name == asked.name) {
                            return;
                        }
                        let all = files.directories.iter_mut().chain(&mut files.breadcrumbs);
                        for folder in all.filter(|d| d.id == *id) {
                            folder.name = asked.name.clone();
                        }
                        files.directories.sort_by(|a, b| a.name.cmp(&b.name));
                    }
                    WorkspaceDirectoryOp::Delete => files.directories.retain(|d| d.id != *id),
                    WorkspaceDirectoryOp::Create | WorkspaceDirectoryOp::Unknown => {}
                }
            }
        }
    }
}

fn without(files: &mut WorkspaceFiles, id: &str) {
    let before = files.files.len();
    files.files.retain(|f| f.id != id);
    files.total -= (before - files.files.len()) as i64;
}

impl KnowledgeEditor {
    /// What the server lists of the folder shown, or of the one it says is open.
    pub(super) fn take_files(&mut self, files: WorkspaceFiles) {
        self.directory = files.directory_id.clone();
        self.read = Some(files);
        self.files_unread = false;
        self.show_files();
    }

    /// Shows what was read with the changes on their way.
    fn show_files(&mut self) {
        self.files = self.read.clone();
        if let Some(files) = &mut self.files {
            for change in &self.changes {
                change.apply(files);
            }
        }
    }

    /// Shows what was `asked` at once, and asks the server for it after the changes
    /// before it. Refused, that one is taken back, and what `failed` is said.
    pub(super) fn change(
        &mut self,
        asked: WorkspaceRequest,
        failed: String,
        cx: &mut Context<Self>,
    ) {
        self.changed += 1;
        let id = self.changed;
        let file = match &asked {
            WorkspaceRequest::File(asked) => self.file(&asked.file_id),
            WorkspaceRequest::Directory(_) => None,
        };
        self.changes.push(Change {
            id,
            asked: asked.clone(),
            file,
            at_ms: chrono::Utc::now().timestamp_millis(),
        });
        self.files_failure = None;
        self.show_files();
        cx.notify();
        let rpc = self.rpc.clone();
        let accounts = self.stores.accounts.clone();
        let account = accounts.read(cx).scope_key();
        // One after the other: a folder's name may be free only once the last is done.
        let (done, turn) = oneshot::channel::<()>();
        let before = self.last_change.replace(turn);
        // Sent though the editor is left meanwhile.
        cx.spawn(async move |this, cx| {
            if let Some(before) = before {
                let _ = before.await;
            }
            let another = |cx: &mut gpui_kit::AsyncApp| {
                cx.update(|cx| accounts.read(cx).is_another(&account))
            };
            let result = match another(cx) {
                true => None,
                false => Some(asked.send(&rpc).await),
            };
            let told = !another(cx);
            this.update(cx, |s, cx| {
                s.change_ended(id, matches!(result, Some(Ok(_))));
                match result {
                    // The folder left meanwhile is read as it is opened again.
                    Some(Ok(files)) if files.directory_id == s.directory => s.take_files(files),
                    Some(Err(e)) if told => {
                        log::warn!("knowledge files: {}", e.code);
                        let l = cx.l10n().clone();
                        s.files_failure = Some(editor::refused_text(&e, failed, &l));
                    }
                    _ => {}
                }
                cx.notify();
            })
            .ok();
            let _ = done.send(());
        })
        .detach();
    }

    /// The file that `refused` would have renamed has its old name in the changes
    /// after it, too: a move takes it along into the folder it goes to.
    fn give_name_back(&mut self, refused: &Change) {
        let (WorkspaceRequest::File(asked), Some(was)) = (&refused.asked, &refused.file) else {
            return;
        };
        if asked.op != WorkspaceFileOp::Rename {
            return;
        }
        for file in self.changes.iter_mut().filter_map(|c| c.file.as_mut()) {
            if file.id == was.id && Some(&file.filename) == asked.filename.as_ref() {
                *file = was.clone();
            }
        }
    }

    /// Change `id` was `made`, or not.
    fn change_ended(&mut self, id: u64, made: bool) {
        let Some(at) = self.changes.iter().position(|c| c.id == id) else {
            return;
        };
        let change = self.changes.remove(at);
        if let Some(read) = self.read.as_mut().filter(|_| made) {
            change.apply(read);
        }
        if !made {
            self.give_name_back(&change);
        }
        self.show_files();
    }
}

#[cfg(test)]
mod tests {
    use conduit_protocol::{WorkspaceKind, methods};
    use gpui_kit::prelude::*;
    use gpui_kit::{Entity, TestAppContext, VisualTestContext, WeakEntity};
    use serde_json::{Value, json};

    use super::*;
    use crate::stores::Stores;
    use crate::stores::rpc::fake::FakeDaemon;
    use crate::views::sheet::bench::{bench, switch_account};
    use crate::views::workspace::editor::bench as items;

    fn listed(folders: &[(&str, &str)], files: &[(&str, &str, i64)]) -> Value {
        json!({
            "knowledgeId": "k1", "directoryId": "", "total": files.len(),
            "directories": folders.iter().map(|(id, name)| json!({"id": id, "name": name}))
                .collect::<Vec<_>>(),
            "files": files.iter().map(|(id, name, at)| json!({
                "id": id, "filename": name, "updatedAtMs": at,
            })).collect::<Vec<_>>(),
        })
    }

    const FOLDERS: [(&str, &str); 2] = [("d1", "Maps"), ("d2", "Trips")];
    const FILES: [(&str, &str, i64); 3] = [
        ("f1", "route.txt", 30),
        ("f2", "gear.md", 20),
        ("f3", "tides.csv", 10),
    ];
    const ALL: [&str; 5] = ["Maps/", "Trips/", "route.txt", "gear.md", "tides.csv"];

    fn open(
        cx: &mut TestAppContext,
    ) -> (
        FakeDaemon,
        Stores,
        Entity<KnowledgeEditor>,
        &mut VisualTestContext,
    ) {
        let (daemon, stores, vcx) = bench(cx);
        daemon.returns::<methods::WorkspaceGet>(items::detail(
            WorkspaceKind::Knowledge,
            json!({"id": "k1", "name": "Trail notes", "description": "", "fileCount": 3,
                   "external": false}),
        ));
        daemon.on::<methods::WorkspaceFiles>(|_| Ok(listed(&FOLDERS, &FILES)));
        let s = stores.clone();
        let editor = vcx.update(|window, cx| {
            cx.new(|cx| {
                let (pane, id) = (WeakEntity::new_invalid(), Some("k1".into()));
                KnowledgeEditor::new(s, pane, id, items::manage(), window, cx)
            })
        });
        vcx.run_until_parked();
        assert_eq!(shown(&editor, vcx), ALL);
        (daemon, stores, editor, vcx)
    }

    fn shown(editor: &Entity<KnowledgeEditor>, vcx: &mut VisualTestContext) -> Vec<String> {
        editor.read_with(vcx, |e, _| {
            let files = e.files.as_ref().unwrap();
            let folders = files.directories.iter().map(|d| format!("{}/", d.name));
            let names = files.files.iter().map(|f| f.filename.clone());
            folders.chain(names).collect()
        })
    }

    fn file(op: &str, id: &str, more: Value) -> WorkspaceRequest {
        let mut asked = json!({"knowledgeId": "k1", "fileId": id, "op": op});
        for (key, value) in more.as_object().unwrap() {
            asked[key] = value.clone();
        }
        WorkspaceRequest::File(serde_json::from_value(asked).unwrap())
    }

    fn folder(op: &str, id: &str, name: &str) -> WorkspaceRequest {
        let asked = json!({
            "knowledgeId": "k1", "op": op, "directoryId": id, "parentId": "", "name": name,
        });
        WorkspaceRequest::Directory(serde_json::from_value(asked).unwrap())
    }

    fn refused() -> conduit_daemon::RpcError {
        conduit_daemon::protocol::error("net.serverError", "x")
    }

    /// Each change shows with the press and nothing is busy; refused, it is as it was
    /// and says so.
    #[gpui_kit::test]
    fn a_change_shows_at_once_and_is_back_where_refused(cx: &mut TestAppContext) {
        let cases = [
            (
                file("rename", "f2", json!({"filename": "kit.md"})),
                vec!["Maps/", "Trips/", "kit.md", "route.txt", "tides.csv"],
            ),
            (
                file("move", "f2", json!({"directoryId": "d1"})),
                vec!["Maps/", "Trips/", "route.txt", "tides.csv"],
            ),
            (
                file("remove", "f1", json!({})),
                vec!["Maps/", "Trips/", "gear.md", "tides.csv"],
            ),
            (
                file("delete", "f1", json!({})),
                vec!["Maps/", "Trips/", "gear.md", "tides.csv"],
            ),
            (
                folder("rename", "d1", "Walks"),
                vec!["Trips/", "Walks/", "route.txt", "gear.md", "tides.csv"],
            ),
            (
                folder("delete", "d1", ""),
                vec!["Trips/", "route.txt", "gear.md", "tides.csv"],
            ),
        ];
        let (daemon, _stores, editor, vcx) = open(cx);
        daemon.on::<methods::WorkspaceFileAction>(|_| Err(refused()));
        daemon.on::<methods::WorkspaceDirectoryAction>(|_| Err(refused()));
        for (asked, shows) in cases {
            let held = (
                daemon.hold::<methods::WorkspaceFileAction>(),
                daemon.hold::<methods::WorkspaceDirectoryAction>(),
            );
            editor.update(vcx, |e, cx| e.change(asked, "It stayed.".into(), cx));
            assert_eq!(shown(&editor, vcx), shows);
            vcx.run_until_parked();
            assert_eq!(shown(&editor, vcx), shows);
            editor.read_with(vcx, |e, _| {
                assert_eq!((&e.busy, &e.files_failure), (&None, &None))
            });
            drop(held);
            vcx.run_until_parked();
            assert_eq!(shown(&editor, vcx), ALL);
            let said = editor.read_with(vcx, |e, _| e.files_failure.clone());
            assert_eq!(said.as_deref(), Some("It stayed."));
        }
    }

    /// Two at once: the second is asked for once the first has ended, a list read
    /// meanwhile brings neither back, and a refusal takes back its own alone.
    #[gpui_kit::test]
    fn several_changes_are_under_way(cx: &mut TestAppContext) {
        let (daemon, _stores, editor, vcx) = open(cx);
        let left = [FILES[0], FILES[2]];
        daemon.on::<methods::WorkspaceFileAction>(move |p| match p["fileId"].as_str() {
            Some("f2") => Ok(listed(&FOLDERS, &left)),
            _ => Err(refused()),
        });
        let asked = || daemon.calls::<methods::WorkspaceFileAction>().len();
        let first = daemon.hold_one::<methods::WorkspaceFileAction>(0);
        editor.update(vcx, |e, cx| {
            e.change(file("remove", "f2", json!({})), "1".into(), cx);
            e.change(file("remove", "f1", json!({})), "2".into(), cx);
        });
        vcx.run_until_parked();
        assert_eq!(asked(), 1);
        let none_back = ["Maps/", "Trips/", "tides.csv"];
        assert_eq!(shown(&editor, vcx), none_back);
        editor.update(vcx, |e, cx| e.open_directory(String::new(), cx));
        vcx.run_until_parked();
        assert_eq!(shown(&editor, vcx), none_back);

        first.release();
        vcx.run_until_parked();
        assert_eq!(asked(), 2);
        assert_eq!(
            shown(&editor, vcx),
            ["Maps/", "Trips/", "route.txt", "tides.csv"]
        );
        let said = editor.read_with(vcx, |e, _| e.files_failure.clone());
        assert_eq!(said.as_deref(), Some("2"));
    }

    /// A file moved is in the folder opened meanwhile, and the answer about the folder
    /// left doesn't go back to it.
    #[gpui_kit::test]
    fn an_answer_about_the_folder_left_does_not_go_back(cx: &mut TestAppContext) {
        let (daemon, _stores, editor, vcx) = open(cx);
        daemon.on::<methods::WorkspaceFileAction>(|_| Ok(listed(&FOLDERS, &[FILES[0]])));
        let held = daemon.hold::<methods::WorkspaceFileAction>();
        daemon.on::<methods::WorkspaceFiles>(|_| {
            let mut inside = listed(&[], &[("f4", "peak.txt", 15)]);
            inside["directoryId"] = "d1".into();
            Ok(inside)
        });
        editor.update(vcx, |e, cx| {
            let moved = file("move", "f2", json!({"directoryId": "d1"}));
            e.change(moved, String::new(), cx);
            e.open_directory("d1".into(), cx);
        });
        vcx.run_until_parked();
        assert_eq!(shown(&editor, vcx), ["gear.md", "peak.txt"]);
        drop(held);
        vcx.run_until_parked();
        assert_eq!(shown(&editor, vcx), ["gear.md", "peak.txt"]);
        assert_eq!(editor.read_with(vcx, |e, _| e.directory.clone()), "d1");
    }

    /// A file renamed, then moved: in the folder it goes to it has the name its server
    /// gives it, also where that one was refused.
    #[gpui_kit::test]
    fn a_refused_name_does_not_go_along_with_a_move(cx: &mut TestAppContext) {
        for made in [true, false] {
            let (daemon, _stores, editor, vcx) = open(cx);
            daemon.on::<methods::WorkspaceFileAction>(move |p| match p["op"].as_str() {
                Some("rename") if !made => Err(refused()),
                _ => Ok(listed(&FOLDERS, &FILES)),
            });
            let rename = daemon.hold_one::<methods::WorkspaceFileAction>(0);
            daemon.on::<methods::WorkspaceFiles>(|_| {
                let mut inside = listed(&[], &[("f4", "peak.txt", 15)]);
                inside["directoryId"] = "d1".into();
                Ok(inside)
            });
            editor.update(vcx, |e, cx| {
                let renamed = file("rename", "f2", json!({"filename": "kit.md"}));
                e.change(renamed, String::new(), cx);
                let moved = file("move", "f2", json!({"directoryId": "d1"}));
                e.change(moved, String::new(), cx);
                e.open_directory("d1".into(), cx);
            });
            vcx.run_until_parked();
            assert_eq!(shown(&editor, vcx), ["kit.md", "peak.txt"]);
            rename.release();
            vcx.run_until_parked();
            let name = if made { "kit.md" } else { "gear.md" };
            assert_eq!(shown(&editor, vcx), [name, "peak.txt"]);
        }
    }

    /// Another account is asked nothing that still waited, and told of nothing.
    #[gpui_kit::test]
    fn another_account_hears_nothing_of_a_change(cx: &mut TestAppContext) {
        let (daemon, stores, editor, vcx) = open(cx);
        daemon.once::<methods::WorkspaceFileAction>(Err(refused()));
        let first = daemon.hold_one::<methods::WorkspaceFileAction>(0);
        editor.update(vcx, |e, cx| {
            e.change(file("remove", "f2", json!({})), "1".into(), cx);
            e.change(file("remove", "f1", json!({})), "2".into(), cx);
        });
        vcx.run_until_parked();
        switch_account(&stores, vcx);
        first.release();
        vcx.run_until_parked();
        assert_eq!(daemon.calls::<methods::WorkspaceFileAction>().len(), 1);
        editor.read_with(vcx, |e, _| assert_eq!(e.files_failure, None));
    }

    /// Rename's form closes with the press.
    #[gpui_kit::test]
    fn a_rename_closes_its_form_at_once(cx: &mut TestAppContext) {
        use crate::views::sheet;
        use crate::views::workspace::sheets::FormSheet;
        let (daemon, _stores, editor, vcx) = open(cx);
        let _held = daemon.hold::<methods::WorkspaceFileAction>();
        editor.update_in(vcx, |e, window, cx| {
            e.file_command("rename", "f2", window, cx)
        });
        vcx.run_until_parked();
        let form = vcx
            .update(|_, cx| sheet::current::<FormSheet>(cx))
            .expect("Rename opens its form");
        form.update_in(vcx, |f, window, cx| {
            f.set_value(0, "kit.md", window, cx);
            f.confirm(window, cx);
        });
        vcx.run_until_parked();
        assert!(
            vcx.update(|_, cx| sheet::current::<FormSheet>(cx))
                .is_none()
        );
        assert!(shown(&editor, vcx).contains(&"kit.md".to_string()));
        let calls = daemon.calls::<methods::WorkspaceFileAction>();
        assert_eq!(calls[0]["filename"], "kit.md");
    }
}
