//! A link in a message to a file on the account's own Open WebUI server
//! (`/api/v1/files/{id}/content`): opened here, from words Open WebUI holds.
//!
//! The daemon decides (`files.resolveLink`) and says the file's name and type;
//! this only acts on its answer. The words of a link are a model's, so nothing
//! is opened by them: a file that is no plain document goes through a save
//! panel, which shows its real name, and what is written is marked as
//! downloaded, so that the system asks as it does for a browser's file.

use std::path::Path;

use conduit_protocol::{ChatFileDto, FileLinkRef, NoticeLevel, methods};
use gpui_kit::{App, AsyncApp};

use crate::l10n::ActiveL10n as _;
use crate::stores::Stores;
use crate::stores::files::{Beside, FileRef, mark_downloaded, stage_file};
use crate::stores::media::ServerOrigin;
use crate::views::channels::link::Click;
use crate::views::chat::markdown::open_web_link;
use crate::views::image_viewer::{self, ViewerImage};

/// Endings that open in their app: documents without macros, sound and video.
const OPENS_IN_ITS_APP: &[&str] = &[
    "pdf", "txt", "md", "csv", "tsv", "log", "json", "rtf", "epub", "docx", "xlsx", "pptx", "odt",
    "ods", "odp", "mp3", "m4a", "aac", "wav", "flac", "ogg", "opus", "mp4", "m4v", "mov", "webm",
    "mkv",
];

/// Whether `url` can name a file of an Open WebUI server: worth asking about.
pub fn may_be_file(url: &str) -> bool {
    url.contains("/api/v1/files/")
}

/// How a linked file opens.
#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Way {
    Viewer,
    ItsApp,
    /// The save panel.
    Save,
}

/// By what the server says of the file, never by the link's words.
pub fn way(file: &ChatFileDto) -> Way {
    if file.image {
        return Way::Viewer;
    }
    let ending = Path::new(&file.name).extension().and_then(|e| e.to_str());
    if ending.is_some_and(|e| OPENS_IN_ITS_APP.contains(&e.to_lowercase().as_str())) {
        Way::ItsApp
    } else {
        Way::Save
    }
}

/// What a clicked link does here.
#[derive(Clone, Debug, PartialEq)]
pub enum Plan {
    Open(Way, FileRef, String),
    /// The browser, as any link.
    Web,
    /// Gone, not for this account, or not to be read now.
    Failed,
}

/// Who asked for a file, and with which click.
#[derive(Clone)]
pub struct Asked {
    stores: Stores,
    account: Option<String>,
    click: Click,
}

impl Asked {
    pub fn new(stores: &Stores, cx: &mut App) -> Self {
        Self {
            stores: stores.clone(),
            account: stores.accounts.read(cx).scope_key(),
            click: Click::new(cx),
        }
    }

    fn account_in_charge(&self, cx: &App) -> bool {
        !self.stores.accounts.read(cx).is_another(&self.account)
    }

    /// The account is in charge and no other link was clicked since.
    fn stands(&self, cx: &App) -> bool {
        self.account_in_charge(cx) && self.click.is_last(cx)
    }

    fn say(&self, text: String, cx: &mut App) {
        self.stores
            .toasts
            .update(cx, |t, cx| t.show(NoticeLevel::Error, text, cx));
    }
}

/// Opens what `url` names, for the account in charge now.
pub fn open(stores: &Stores, url: &str, cx: &mut App) {
    let link = url.to_string();
    resolve(
        stores,
        url.to_string(),
        move |plan, asked, cx| match plan {
            Plan::Open(Way::Viewer, file, name) => {
                image_viewer::open(vec![ViewerImage::File { file, name }], 0, cx)
            }
            Plan::Open(Way::ItsApp, file, name) => open_in_its_app(asked, file, name, cx),
            Plan::Open(Way::Save, file, name) => save(asked, file, name, cx),
            Plan::Web => open_web_link(&link, cx),
            Plan::Failed => asked.say(cx.l10n().desktop_file_open_failed(), cx),
        },
        cx,
    );
}

/// Asks the daemon about `url` and hands `done` what to do. Nothing once
/// another account is in charge than the one the link was clicked under, or
/// another link was clicked since.
pub fn resolve(
    stores: &Stores,
    url: String,
    done: impl FnOnce(Plan, Asked, &mut App) + 'static,
    cx: &mut App,
) {
    let asked = Asked::new(stores, cx);
    let Some(server) = ServerOrigin::active(cx) else {
        return done(Plan::Web, asked, cx);
    };
    let call = stores
        .connection
        .read(cx)
        .rpc()
        .call::<methods::FilesResolveLink>(&FileLinkRef {
            url,
            account_id: server.id.clone(),
        });
    cx.spawn(async move |cx: &mut AsyncApp| {
        let result = call.await;
        cx.update(|cx| {
            if !asked.stands(cx) {
                return;
            }
            let plan = match result {
                Ok(target) => match target.file {
                    Some(file) => plan_for(&file, server.id),
                    None => Plan::Web,
                },
                Err(e) => {
                    log::warn!("files.resolveLink: {e}");
                    Plan::Failed
                }
            };
            done(plan, asked, cx);
        });
    })
    .detach();
}

fn plan_for(file: &ChatFileDto, server_id: String) -> Plan {
    match &file.id {
        Some(id) => Plan::Open(
            way(file),
            FileRef {
                server_id,
                file_id: id.clone(),
            },
            file.name.clone(),
        ),
        None => Plan::Failed,
    }
}

fn open_in_its_app(asked: Asked, file: FileRef, name: String, cx: &mut App) {
    let staged = stage_file(file, &name, cx);
    cx.spawn(async move |cx: &mut AsyncApp| {
        let ready = match staged.await {
            // Not marked, it is not opened.
            Ok(path) => {
                cx.background_executor()
                    .spawn(async move {
                        mark_downloaded(&path)
                            .map(|()| path)
                            .map_err(|e| e.to_string())
                    })
                    .await
            }
            Err(e) => Err(e),
        };
        cx.update(|cx| {
            if !asked.stands(cx) {
                return;
            }
            match ready {
                Ok(path) => cx.open_with_system(&path),
                Err(e) => {
                    log::warn!("opening a linked file: {e}");
                    asked.say(cx.l10n().desktop_file_open_failed(), cx);
                }
            }
        });
    })
    .detach();
}

/// Asks where to, and saves there while the account is still in charge. A
/// later click takes nothing from a place the user chose.
pub fn save(asked: Asked, file: FileRef, name: String, cx: &mut App) {
    let shown = crate::stores::files::safe_name(&name);
    let ask = cx.prompt_for_new_path(&conduit_daemon::paths::downloads(), Some(&shown));
    cx.spawn(async move |cx: &mut AsyncApp| {
        let Ok(Ok(Some(target))) = ask.await else {
            return;
        };
        let staged = cx.update(|cx| {
            asked
                .account_in_charge(cx)
                .then(|| stage_file(file, &name, cx))
        });
        let Some(staged) = staged else { return };
        let staged = staged.await;
        if !cx.update(|cx| asked.account_in_charge(cx)) {
            return;
        }
        let copied = match staged {
            Ok(path) => {
                cx.background_executor()
                    .spawn(async move { Beside::copy(&path, &target).map_err(|e| e.to_string()) })
                    .await
            }
            Err(e) => Err(e),
        };
        cx.update(|cx| {
            // A long copy may end under another account.
            if !asked.account_in_charge(cx) {
                return;
            }
            if let Err(e) = copied.and_then(|copy| copy.put().map_err(|e| e.to_string())) {
                log::warn!("saving a linked file: {e}");
                asked.say(cx.l10n().desktop_file_download_failed(), cx);
            }
        });
    })
    .detach();
}

#[cfg(test)]
mod tests {
    use std::cell::RefCell;
    use std::rc::Rc;

    use conduit_daemon::RpcError;
    use conduit_daemon::http::HttpClient;
    use conduit_protocol::{ErrorCode, FileLinkTarget};

    use super::*;
    use crate::stores::accounts::tests::{account, list};
    use crate::stores::files::{FileAccess, staged_path};
    use crate::views::sheet::bench::{bench, switch_account};

    fn file(name: &str, image: bool) -> ChatFileDto {
        serde_json::from_value(serde_json::json!({"id": "f-42", "name": name, "image": image}))
            .unwrap()
    }

    #[test]
    fn a_file_opens_by_its_own_name() {
        for (name, image, expected) in [
            ("heron.png", true, Way::Viewer),
            ("Tide table.PDF", false, Way::ItsApp),
            ("tides.docx", false, Way::ItsApp),
            ("surf.mp3", false, Way::ItsApp),
            // Would run something, or could.
            ("tides.pdf.command", false, Way::Save),
            ("tides.terminal", false, Way::Save),
            ("tides.xlsm", false, Way::Save),
            ("tides.html", false, Way::Save),
            ("tides.pkg", false, Way::Save),
            ("pdf", false, Way::Save),
        ] {
            assert_eq!(way(&file(name, image)), expected, "{name}");
        }
    }

    /// The daemon's answer decides, and the account in charge is named. An
    /// answer that comes once another account is, or after a later click, does
    /// nothing.
    #[gpui_kit::test]
    fn the_daemons_answer_decides(cx: &mut gpui_kit::TestAppContext) {
        let (daemon, stores, vcx) = bench(cx);
        vcx.update(|_, cx| crate::install_state_for_test(stores.clone(), cx));
        let server = vcx.update(|_, cx| ServerOrigin::active(cx)).unwrap().id;
        let plans: Rc<RefCell<Vec<Plan>>> = Rc::default();
        let click = |vcx: &mut gpui_kit::VisualTestContext| {
            let plans = plans.clone();
            let link = "/api/v1/files/f-42/content".to_string();
            vcx.update(|_, cx| {
                resolve(
                    &stores,
                    link,
                    move |plan, _, _| plans.borrow_mut().push(plan),
                    cx,
                )
            });
            vcx.run_until_parked();
        };
        daemon.once::<methods::FilesResolveLink>(Ok(FileLinkTarget {
            file: Some(file("tides.pdf", false)),
        }));
        click(vcx);
        daemon.once::<methods::FilesResolveLink>(Ok(FileLinkTarget { file: None }));
        click(vcx);
        for code in [
            ErrorCode::NotFound,
            ErrorCode::ConnectionFailed,
            ErrorCode::SessionExpired,
        ] {
            daemon.once::<methods::FilesResolveLink>(Err(RpcError::new(code)));
            click(vcx);
        }
        let opens = Plan::Open(
            Way::ItsApp,
            FileRef {
                server_id: server.clone(),
                file_id: "f-42".into(),
            },
            "tides.pdf".into(),
        );
        // A signed-out account's is a failure like any other while it is the
        // account on screen.
        let mut said = vec![opens, Plan::Web];
        said.extend([Plan::Failed, Plan::Failed, Plan::Failed]);
        assert_eq!(*plans.borrow(), said);
        let asked = daemon.calls::<methods::FilesResolveLink>();
        assert!(asked.iter().all(|a| a["accountId"] == server.as_str()));

        daemon.returns::<methods::FilesResolveLink>(FileLinkTarget {
            file: Some(file("tides.pdf", false)),
        });
        let held = daemon.hold_one::<methods::FilesResolveLink>(0);
        click(vcx);
        vcx.update(|_, cx| open_web_link("https://example.com/tides", cx));
        held.release();
        vcx.run_until_parked();
        assert_eq!(*plans.borrow(), said, "another link was clicked since");

        let held = daemon.hold::<methods::FilesResolveLink>();
        click(vcx);
        switch_account(&stores, vcx);
        held.release();
        vcx.run_until_parked();
        assert_eq!(*plans.borrow(), said, "the next account's screen is left");
    }

    fn linked(name: &str) -> (FileRef, String) {
        let file = FileRef {
            server_id: "garden".into(),
            file_id: "f-42".into(),
        };
        (file, name.to_string())
    }

    /// Fetching the file takes a while: after a later click, or under another
    /// account, it neither opens nor says that it couldn't.
    #[gpui_kit::test]
    fn a_file_that_comes_too_late_does_nothing(cx: &mut gpui_kit::TestAppContext) {
        let (_daemon, stores, vcx) = bench(cx);
        let open = |vcx: &mut gpui_kit::VisualTestContext| {
            let (file, name) = linked("tides.pdf");
            vcx.update(|_, cx| {
                let asked = Asked::new(&stores, cx);
                open_in_its_app(asked, file, name, cx);
            });
        };
        // Nothing to fetch it with here: it fails.
        let notices = |vcx: &mut gpui_kit::VisualTestContext| {
            vcx.run_until_parked();
            stores.toasts.read_with(vcx, |t, _| t.toasts.len())
        };
        open(vcx);
        vcx.update(|_, cx| Click::new(cx));
        assert_eq!(notices(vcx), 0, "another link was clicked since");
        open(vcx);
        switch_account(&stores, vcx);
        assert_eq!(notices(vcx), 0, "another account");
        open(vcx);
        assert_eq!(notices(vcx), 1);
    }

    /// The save panel can stand for long. What is chosen there is written
    /// after a later click, but not once another account is in charge.
    #[gpui_kit::test]
    fn a_save_is_the_accounts_alone(cx: &mut gpui_kit::TestAppContext) {
        let (_daemon, stores, vcx) = bench(cx);
        let temp = crate::temp_dir_for_test();
        let (file, name) = linked("tides.html");
        let staged = staged_path(temp.path(), &file, &name);
        std::fs::create_dir_all(staged.parent().unwrap()).unwrap();
        std::fs::write(&staged, "<p>tides</p>").unwrap();
        vcx.update(|_, cx| {
            cx.set_global(FileAccess {
                http: Some(HttpClient::new(1, "token")),
                port: None,
                staging: Some(temp.path().to_path_buf()),
            })
        });
        for (target, switched) in [("kept.html", false), ("left.html", true)] {
            let target = temp.path().join(target);
            let (file, name) = (file.clone(), name.clone());
            vcx.update(|_, cx| {
                let asked = Asked::new(&stores, cx);
                save(asked, file, name, cx);
                Click::new(cx);
            });
            vcx.run_until_parked();
            if switched {
                switch_account(&stores, vcx);
            }
            vcx.simulate_new_path_selection(|_| Some(target.clone()));
            vcx.run_until_parked();
            assert_eq!(target.exists(), !switched);
        }
        assert!(stores.toasts.read_with(vcx, |t, _| t.toasts.is_empty()));
    }
    /// Copying takes a while. An account that takes over meanwhile, at any
    /// point, gets neither the file nor the word that it failed, and what was said
    /// by then goes with the last one.
    #[gpui_kit::test]
    fn a_save_under_way_ends_with_its_account(cx: &mut gpui_kit::TestAppContext) {
        let (_daemon, stores, vcx) = bench(cx);
        let temp = crate::temp_dir_for_test();
        let (file, name) = linked("tides.html");
        let staged = staged_path(temp.path(), &file, &name);
        std::fs::create_dir_all(staged.parent().unwrap()).unwrap();
        std::fs::write(&staged, "<p>tides</p>").unwrap();
        vcx.update(|_, cx| {
            cx.set_global(FileAccess {
                http: Some(HttpClient::new(1, "token")),
                port: None,
                staging: Some(temp.path().to_path_buf()),
            })
        });
        let saved = temp.path().join("saved");
        std::fs::create_dir(&saved).unwrap();
        for folder in ["saved", "gone"] {
            let (mut before, mut after) = (0, 0);
            for steps in 0..24 {
                stores.accounts.update(vcx, |a, cx| {
                    a.adopt(list(vec![account("a", "Avery", true, true)]), cx)
                });
                stores.toasts.update(vcx, |t, _| t.toasts.clear());
                let target = temp.path().join(folder).join(format!("{steps}.html"));
                let (file, name) = (file.clone(), name.clone());
                vcx.update(|_, cx| {
                    let asked = Asked::new(&stores, cx);
                    save(asked, file, name, cx);
                });
                vcx.run_until_parked();
                vcx.simulate_new_path_selection(|_| Some(target.clone()));
                for _ in 0..steps {
                    vcx.executor().tick();
                }
                let state = |vcx: &mut gpui_kit::VisualTestContext| {
                    let said = stores.toasts.read_with(vcx, |t, _| t.toasts.len());
                    (target.exists(), said)
                };
                let at_the_switch = state(vcx);
                switch_account(&stores, vcx);
                let now = (at_the_switch.0, 0);
                assert_eq!(state(vcx), now, "{folder}, {steps} steps in");
                if at_the_switch == (false, 0) {
                    before += 1;
                } else {
                    after += 1;
                }
            }
            assert!(before > 1 && after > 0, "{before} before, {after} after");
        }
        let left = std::fs::read_dir(&saved).unwrap().flatten();
        let parts = left.filter(|f| f.file_name().to_string_lossy().ends_with(".part"));
        assert_eq!(parts.count(), 0);
    }
}
