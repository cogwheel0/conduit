//! A link in a message to a file on the account's own Open WebUI server
//! (`/api/v1/files/{id}/content`): opened here, from words Open WebUI holds.
//!
//! The daemon decides (`files.resolveLink`) and says the file's name and type;
//! this only acts on its answer. The words of a link are a model's, so nothing
//! is opened by them: a file that is no plain document goes through a save
//! panel, which shows its real name, and what is written is marked as
//! downloaded, so that the system asks as it does for a browser's file.

use std::path::Path;

use conduit_daemon::RpcError;
use conduit_protocol::{ChatFileDto, ErrorCode, FileLinkRef, NoticeLevel, methods};
use gpui_kit::{App, AsyncApp};

use crate::l10n::ActiveL10n as _;
use crate::stores::Stores;
use crate::stores::files::{FileRef, mark_downloaded, stage_file};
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

/// Opens what `url` names, for the account in charge now.
pub fn open(stores: &Stores, url: &str, cx: &mut App) {
    let link = url.to_string();
    let toasts = stores.clone();
    resolve(
        stores,
        url.to_string(),
        move |plan, cx| match plan {
            Plan::Open(Way::Viewer, file, name) => {
                image_viewer::open(vec![ViewerImage::File { file, name }], 0, cx)
            }
            Plan::Open(Way::ItsApp, file, name) => open_in_its_app(toasts, file, name, cx),
            Plan::Open(Way::Save, file, name) => save(toasts, file, name, cx),
            Plan::Web => open_web_link(&link, cx),
            Plan::Failed => say(&toasts, cx.l10n().desktop_file_open_failed(), cx),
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
    done: impl FnOnce(Plan, &mut App) + 'static,
    cx: &mut App,
) {
    let click = Click::new(cx);
    let Some(server) = ServerOrigin::active(cx) else {
        return done(Plan::Web, cx);
    };
    let call = stores
        .connection
        .read(cx)
        .rpc()
        .call::<methods::FilesResolveLink>(&FileLinkRef {
            url,
            account_id: server.id.clone(),
        });
    let stores = stores.clone();
    let asked = stores.accounts.read(cx).scope_key();
    cx.spawn(async move |cx: &mut AsyncApp| {
        let result = call.await;
        cx.update(|cx| {
            if stores.accounts.read(cx).scope_key() != asked || !click.is_last(cx) {
                return;
            }
            let plan = match result {
                Ok(target) => match target.file {
                    Some(file) => plan_for(&file, server.id),
                    None => Plan::Web,
                },
                Err(RpcError {
                    code: ErrorCode::SessionExpired,
                    ..
                }) => return,
                Err(e) => {
                    log::warn!("files.resolveLink: {e}");
                    Plan::Failed
                }
            };
            done(plan, cx);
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

fn open_in_its_app(stores: Stores, file: FileRef, name: String, cx: &mut App) {
    let staged = stage_file(file, &name, cx);
    cx.spawn(async move |cx: &mut AsyncApp| {
        // Not marked, it is not opened.
        let ready = staged.await.and_then(|path| match mark_downloaded(&path) {
            Ok(()) => Ok(path),
            Err(e) => Err(e.to_string()),
        });
        cx.update(|cx| match ready {
            Ok(path) => cx.open_with_system(&path),
            Err(e) => {
                log::warn!("opening a linked file: {e}");
                say(&stores, cx.l10n().desktop_file_open_failed(), cx);
            }
        });
    })
    .detach();
}

fn save(stores: Stores, file: FileRef, name: String, cx: &mut App) {
    let shown = crate::stores::files::safe_name(&name);
    let ask = cx.prompt_for_new_path(&conduit_daemon::paths::downloads(), Some(&shown));
    cx.spawn(async move |cx: &mut AsyncApp| {
        let Ok(Ok(Some(target))) = ask.await else {
            return;
        };
        let staged = cx.update(|cx| stage_file(file, &name, cx));
        let saved = staged
            .await
            .and_then(|path| save_marked(&path, &target).map_err(|e| e.to_string()));
        if let Err(e) = saved {
            log::warn!("saving a linked file: {e}");
            cx.update(|cx| say(&stores, cx.l10n().desktop_file_download_failed(), cx));
        }
    })
    .detach();
}

/// Copies `from` to `target` and marks it.
fn save_marked(from: &Path, target: &Path) -> std::io::Result<()> {
    std::fs::copy(from, target)?;
    // A disk that keeps no such mark still gets the file the user asked for.
    if let Err(e) = mark_downloaded(target) {
        log::warn!("a saved file was not marked as downloaded: {e}");
    }
    Ok(())
}

fn say(stores: &Stores, text: String, cx: &mut App) {
    stores
        .toasts
        .update(cx, |t, cx| t.show(NoticeLevel::Error, text, cx));
}

#[cfg(test)]
mod tests {
    use std::cell::RefCell;
    use std::rc::Rc;

    use conduit_protocol::FileLinkTarget;

    use super::*;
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
                    move |plan, _| plans.borrow_mut().push(plan),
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
        let said = vec![opens, Plan::Web, Plan::Failed, Plan::Failed];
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

    #[test]
    #[cfg(target_os = "macos")]
    fn a_saved_file_is_marked_as_downloaded() {
        let temp = crate::temp_dir_for_test();
        let (from, target) = (
            temp.path().join("staged"),
            temp.path().join("tides.command"),
        );
        std::fs::write(&from, "echo tides").unwrap();
        save_marked(&from, &target).unwrap();
        assert_eq!(std::fs::read(&target).unwrap(), b"echo tides");
        let mark = std::process::Command::new("/usr/bin/xattr")
            .args(["-p", "com.apple.quarantine"])
            .arg(&target)
            .output()
            .unwrap();
        let mark = String::from_utf8(mark.stdout).unwrap();
        assert!(
            mark.starts_with("0081;") && mark.contains(";Conduit;"),
            "{mark}"
        );
    }
}
