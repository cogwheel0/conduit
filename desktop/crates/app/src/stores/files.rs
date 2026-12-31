//! Server files through the daemon: images for the window and attachments
//! opened in another app.
//!
//! * **Images:** [`file_image_state`] loads `/files/{server}/{id}` through
//!   GPUI's asset cache ([`DaemonFileImage`]): the daemon is asked once per
//!   file and port (a restarted daemon is a new port, so a stale failure is
//!   not kept), with the session token as the bearer, and the bytes are
//!   decoded by GPUI like any other image. [`retry_file_image`] forgets a
//!   failure so the next draw asks again, and [`retry_failed_images`] every
//!   one: as a chat opens, and once the server or the network is back.
//! * **Attachments:** [`open_attachment`] downloads a file into the daemon's
//!   staging directory and opens it with its default app or in Quick Look.
//!
//! [`FileAccess`] (a global the connection store keeps current) holds the
//! HTTP client and the staging directory.

use std::collections::HashSet;
use std::path::{Path, PathBuf};
use std::sync::Arc;

use crate::stores::connection::ConnectionEvent;
use crate::stores::media::Tile;
use crate::stores::session::SessionEvent;
use conduit_daemon::http::HttpClient;
use conduit_daemon::runtime;
use conduit_protocol::NoticeLevel;
use gpui_kit::{
    App, AppContext as _, Asset, Global, Image, ImageCacheError, ImageFormat, RenderImage, Task,
    Window,
};

/// What file loads need: set by the connection store.
#[derive(Clone, Default)]
pub struct FileAccess {
    pub http: Option<HttpClient>,
    pub port: Option<u16>,
    /// The daemon's staging directory (`DaemonPaths.staging`).
    pub staging: Option<PathBuf>,
}

impl Global for FileAccess {}

/// A file on the active account's server, or a picture that a chat holds itself
/// ([`FileRef::in_chat`]).
#[derive(Clone, Debug, Hash, PartialEq, Eq)]
pub struct FileRef {
    /// The active account's id (its `ServerSummary.id`).
    pub server_id: String,
    pub file_id: String,
}

/// Begins the `server_id` of a chat's own picture: no account's id does.
const IN_CHAT: &str = "chat:";

impl FileRef {
    /// Chat `chat`'s own picture `name` (`ChatFileDto::in_chat`).
    pub fn in_chat(chat: &str, name: &str) -> Self {
        Self {
            server_id: format!("{IN_CHAT}{chat}"),
            file_id: name.to_string(),
        }
    }

    /// The chat that holds it, when it is one's own picture.
    pub fn chat(&self) -> Option<&str> {
        self.server_id.strip_prefix(IN_CHAT)
    }
}

/// A channel message's file as a message's files list draws it: a file the
/// server holds, by its id.
pub fn channel_file(f: &conduit_protocol::ChannelFileDto) -> conduit_protocol::ChatFileDto {
    conduit_protocol::ChatFileDto {
        id: Some(f.id.clone()),
        name: f.name.clone(),
        image: f.image,
        content_type: f.content_type.clone(),
        data_url: None,
        in_chat: None,
        library_kind: None,
        terminal: None,
    }
}

/// The image format for a response, from its type, else its bytes.
pub fn image_format(content_type: &str, bytes: &[u8]) -> Option<ImageFormat> {
    let mime = content_type
        .split(';')
        .next()
        .unwrap_or_default()
        .trim()
        .to_ascii_lowercase();
    let by_type = match mime.as_str() {
        "image/png" => Some(ImageFormat::Png),
        "image/jpeg" | "image/jpg" => Some(ImageFormat::Jpeg),
        "image/webp" => Some(ImageFormat::Webp),
        "image/gif" => Some(ImageFormat::Gif),
        "image/svg+xml" => Some(ImageFormat::Svg),
        "image/bmp" => Some(ImageFormat::Bmp),
        "image/tiff" => Some(ImageFormat::Tiff),
        "image/x-icon" | "image/vnd.microsoft.icon" => Some(ImageFormat::Ico),
        _ => None,
    };
    by_type.or_else(|| sniff(bytes))
}

fn sniff(b: &[u8]) -> Option<ImageFormat> {
    if b.starts_with(b"\x89PNG\r\n\x1a\n") {
        Some(ImageFormat::Png)
    } else if b.starts_with(&[0xff, 0xd8, 0xff]) {
        Some(ImageFormat::Jpeg)
    } else if b.starts_with(b"GIF8") {
        Some(ImageFormat::Gif)
    } else if b.len() >= 12 && &b[0..4] == b"RIFF" && &b[8..12] == b"WEBP" {
        Some(ImageFormat::Webp)
    } else if b.starts_with(b"BM") {
        Some(ImageFormat::Bmp)
    } else if b.starts_with(b"II*\0") || b.starts_with(b"MM\0*") {
        Some(ImageFormat::Tiff)
    } else {
        let head = String::from_utf8_lossy(&b[..b.len().min(256)]).to_ascii_lowercase();
        (head.contains("<svg") || head.trim_start().starts_with("<?xml"))
            .then_some(ImageFormat::Svg)
    }
}

/// Fetches `file` on the daemon's tokio runtime; any executor can await it.
/// A picture that only this window has is taken as this is called, not once it is
/// awaited: its message may let go of it by then.
fn fetch(
    http: HttpClient,
    file: FileRef,
) -> impl std::future::Future<Output = Result<(Vec<u8>, String), String>> + Send + 'static {
    let held = super::held_pictures::read(&file);
    async move {
        match held {
            Some(bytes) => Ok((bytes.to_vec(), String::new())),
            None => download(http, file).await,
        }
    }
}

async fn download(http: HttpClient, file: FileRef) -> Result<(Vec<u8>, String), String> {
    let (tx, rx) = futures::channel::oneshot::channel();
    runtime::shared().spawn(async move {
        let read = match file.chat() {
            Some(chat) => http.chat_picture(chat, &file.file_id).await,
            None => http.file(&file.server_id, &file.file_id).await,
        };
        let result = read
            .map(|f| (f.bytes.to_vec(), f.content_type))
            .map_err(|e| e.to_string());
        let _ = tx.send(result);
    });
    rx.await
        .unwrap_or_else(|_| Err("the download was dropped".into()))
}

#[cfg(test)]
thread_local! {
    /// The pictures asked for, by file.
    pub(crate) static ASKED: std::cell::RefCell<Vec<String>> = const { std::cell::RefCell::new(vec![]) };
}

/// The pictures whose last read failed.
#[derive(Default)]
struct FailedImages(HashSet<FileRef>);

impl Global for FailedImages {}

/// The GPUI asset that loads a `/files` image.
pub enum DaemonFileImage {}

impl Asset for DaemonFileImage {
    /// The daemon's port (a new daemon refetches) and the file.
    type Source = (u16, FileRef);
    type Output = Result<Tile, ImageCacheError>;

    fn load(
        (_, file): Self::Source,
        cx: &mut App,
    ) -> impl std::future::Future<Output = Self::Output> + Send + 'static {
        #[cfg(test)]
        ASKED.with_borrow_mut(|asked| asked.push(file.file_id.clone()));
        let tile = read_picture(file, crate::stores::media::decode_tile, cx);
        async move { tile.await.map_err(|e| ImageCacheError::Other(Arc::new(e))) }
    }
}

/// `file` fetched and decoded by `decode`, off the main thread.
fn read_picture<T: Send + 'static>(
    file: FileRef,
    decode: fn(&Image, gpui_kit::SvgRenderer) -> anyhow::Result<T>,
    cx: &App,
) -> impl std::future::Future<Output = anyhow::Result<T>> + Send + 'static {
    let http = cx.try_global::<FileAccess>().and_then(|a| a.http.clone());
    let renderer = cx.svg_renderer();
    let id = match file.chat() {
        Some(_) => "in a chat".to_string(),
        None => file.file_id.clone(),
    };
    let read = http.map(|http| fetch(http, file));
    async move {
        let fetched = async {
            let read = read.ok_or_else(|| "the daemon is not running".to_string())?;
            let (bytes, content_type) = read.await?;
            let format = image_format(&content_type, &bytes)
                .ok_or_else(|| format!("not an image ({content_type})"))?;
            Ok::<_, String>(Image::from_bytes(format, bytes))
        }
        .await;
        // The decoder's own error is kept (an SVG from outside the app
        // is told apart by it: the tile offers Open in Browser).
        let result = match fetched {
            Ok(image) => decode(&image, renderer),
            Err(m) => Err(anyhow::anyhow!(m)),
        };
        if let Err(e) = &result {
            log::warn!("image {id}: {e}");
        }
        result
    }
}

/// The whole of `file`'s picture, for a view that lets go of it itself;
/// `None` while the daemon is down.
pub fn whole_picture(file: FileRef, cx: &App) -> Option<Task<anyhow::Result<Arc<RenderImage>>>> {
    cx.try_global::<FileAccess>().and_then(|a| a.port)?;
    let picture = read_picture(file, crate::stores::media::decode_picture, cx);
    Some(cx.background_spawn(picture))
}

/// A model's profile image on the active account's server.
#[derive(Clone, Debug, Hash, PartialEq, Eq)]
pub struct ModelImageRef {
    pub server_id: String,
    pub model_id: String,
}

/// The GPUI asset that loads a model's picture through the daemon's
/// `/files/{server}/models/{model}`, as [`DaemonFileImage`] loads a file.
pub enum DaemonModelImage {}

impl Asset for DaemonModelImage {
    type Source = (u16, ModelImageRef);
    type Output = Result<Arc<RenderImage>, ImageCacheError>;

    fn load(
        (_, model): Self::Source,
        cx: &mut App,
    ) -> impl std::future::Future<Output = Self::Output> + Send + 'static {
        let http = cx.try_global::<FileAccess>().and_then(|a| a.http.clone());
        let renderer = cx.svg_renderer();
        async move {
            let other = |m: String| ImageCacheError::Other(Arc::new(anyhow::anyhow!(m)));
            let result = async {
                let http = http.ok_or_else(|| "the daemon is not running".to_string())?;
                let (tx, rx) = futures::channel::oneshot::channel();
                runtime::shared().spawn(async move {
                    let result = http
                        .model_image(&model.server_id, &model.model_id)
                        .await
                        .map(|f| (f.bytes.to_vec(), f.content_type))
                        .map_err(|e| e.to_string());
                    let _ = tx.send(result);
                });
                let (bytes, content_type) = rx
                    .await
                    .unwrap_or_else(|_| Err("the download was dropped".into()))?;
                let format = image_format(&content_type, &bytes)
                    .ok_or_else(|| format!("not an image ({content_type})"))?;
                crate::stores::media::decode_tile(&Image::from_bytes(format, bytes), renderer)
                    .map(|tile| tile.render)
                    .map_err(|e| e.to_string())
            }
            .await;
            // A model with no picture of its own is not news; the window
            // draws its initial.
            if let Err(e) = &result {
                log::debug!("model image: {e}");
            }
            result.map_err(other)
        }
    }
}

/// Where a model's picture is, as [`file_image_state`] says for a file.
pub fn model_image_state(
    model: &ModelImageRef,
    window: &mut Window,
    cx: &mut App,
) -> Option<Result<Arc<RenderImage>, ImageCacheError>> {
    let port = cx.try_global::<FileAccess>().and_then(|a| a.port)?;
    window.use_asset::<DaemonModelImage>(&(port, model.clone()), cx)
}

/// Forgets a model's picture, so the next draw asks again (after a save
/// changed it).
pub fn forget_model_image(model: &ModelImageRef, cx: &mut App) {
    if let Some(port) = cx.try_global::<FileAccess>().and_then(|a| a.port) {
        cx.remove_asset::<DaemonModelImage>(&(port, model.clone()));
    }
}

/// Where `file`'s image is: `None` while it loads (or the daemon is down),
/// then the picture as a chat draws it or why it failed. Asking starts the load, and the
/// calling view is drawn again when it ends.
pub fn file_image_state(
    file: &FileRef,
    window: &mut Window,
    cx: &mut App,
) -> Option<Result<Tile, ImageCacheError>> {
    let port = cx.try_global::<FileAccess>().and_then(|a| a.port)?;
    let state = window.use_asset::<DaemonFileImage>(&(port, file.clone()), cx);
    let marked = (cx.try_global::<FailedImages>()).is_some_and(|failed| failed.0.contains(file));
    match &state {
        // What was read and isn't shown stays so, however often it is read.
        Some(Err(e)) if !marked && !crate::stores::media::is_untrusted_svg(e) => {
            cx.default_global::<FailedImages>().0.insert(file.clone());
        }
        // It failed under the last daemon.
        Some(Ok(_)) if marked => {
            cx.global_mut::<FailedImages>().0.remove(file);
        }
        _ => {}
    }
    state
}

/// Forgets `file`'s load (a failure), so the next draw asks the daemon
/// again.
pub fn retry_file_image(file: &FileRef, cx: &mut App) {
    if let Some(port) = cx.try_global::<FileAccess>().and_then(|a| a.port) {
        cx.remove_asset::<DaemonFileImage>(&(port, file.clone()));
    }
    if cx.has_global::<FailedImages>() {
        cx.global_mut::<FailedImages>().0.remove(file);
    }
}

/// Pictures that failed are asked for once more when the server, or the
/// network, is back.
pub fn wire(stores: &super::Stores, cx: &mut App) {
    cx.subscribe(&stores.session, |_, event, cx| match event {
        SessionEvent::ServerBack => retry_failed_images(cx),
    })
    .detach();
    cx.subscribe(&stores.connection, |_, event, cx| {
        if matches!(event, ConnectionEvent::Reachable) {
            retry_failed_images(cx);
        }
    })
    .detach();
}

/// [`retry_file_image`] for every picture that failed: those on screen are
/// asked for once more now, the others when they are next drawn.
pub fn retry_failed_images(cx: &mut App) {
    let failed = match cx.try_global::<FailedImages>() {
        Some(failed) if !failed.0.is_empty() => failed.0.clone(),
        _ => return,
    };
    for file in &failed {
        retry_file_image(file, cx);
    }
    cx.refresh_windows();
}

/// How [`open_attachment`] shows a file.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum OpenWith {
    /// The file's default app (Preview for a PDF).
    DefaultApp,
    /// A Quick Look panel.
    QuickLook,
}

/// A safe file name for `name`: no path parts, no control characters, not
/// hidden, at most 120 bytes, with its extension kept.
pub fn safe_name(name: &str) -> String {
    let base = name.rsplit(['/', '\\']).next().unwrap_or_default();
    let mut out: String = crate::views::terminal::names::undisguised_name(base)
        .chars()
        .map(|c| {
            if c.is_control() || matches!(c, ':' | '/' | '\\') {
                '_'
            } else {
                c
            }
        })
        .collect();
    out = out.trim().trim_start_matches('.').to_string();
    if out.is_empty() {
        out = "attachment".into();
    }
    if out.len() > 120 {
        let ext = Path::new(&out)
            .extension()
            .and_then(|e| e.to_str())
            .filter(|e| e.len() <= 10)
            .map(|e| format!(".{e}"))
            .unwrap_or_default();
        let mut cut = 120 - ext.len();
        while !out.is_char_boundary(cut) {
            cut -= 1;
        }
        out = format!("{}{ext}", &out[..cut]);
    }
    out
}

/// Where `file` is staged: `<staging>/open/<file id>/<name>`, so two files
/// with one name do not collide.
pub fn staged_path(staging: &Path, file: &FileRef, name: &str) -> PathBuf {
    // Keyed by server too: two servers may hand out the same file id.
    staging
        .join("open")
        .join(safe_name(&file.server_id))
        .join(safe_name(&file.file_id))
        .join(safe_name(name))
}

/// Reads `file` into memory: nothing of it is written.
pub fn read_file(file: FileRef, cx: &App) -> Task<Result<Vec<u8>, String>> {
    let http = cx.try_global::<FileAccess>().and_then(|a| a.http.clone());
    let Some(http) = http else {
        return Task::ready(Err("the daemon is not running".into()));
    };
    let read = fetch(http, file);
    cx.background_executor()
        .spawn(async move { read.await.map(|(bytes, _)| bytes) })
}

/// Downloads `file` into the staging directory (the image viewer's Share
/// and Save…, a video to play). Resolves with where it was saved; a file
/// already staged is not fetched again.
pub fn stage_file(file: FileRef, name: &str, cx: &mut App) -> Task<Result<PathBuf, String>> {
    let access = cx.try_global::<FileAccess>().cloned().unwrap_or_default();
    let (Some(http), Some(staging)) = (access.http, access.staging) else {
        return Task::ready(Err("the daemon is not running".into()));
    };
    let path = staged_path(&staging, &file, name);
    let read = fetch(http, file);
    cx.spawn(async move |cx| {
        if path.is_file() {
            return Ok(path);
        }
        let (bytes, _) = read.await?;
        let target = path.clone();
        cx.background_executor()
            .spawn(async move { write_staged(&target, &bytes) })
            .await?;
        Ok(path)
    })
}

/// Writes `bytes` beside `target`, marked as downloaded, then moves them into
/// place: a file is at `target` only once it is whole and marked. Another open
/// of the same file may be about to hand it to its app, a staged file found
/// there is taken as done, and a video player may already be reading it.
fn write_staged(target: &Path, bytes: &[u8]) -> Result<(), String> {
    write_whole(target, bytes, mark_downloaded)
}

fn write_whole(
    target: &Path,
    bytes: &[u8],
    mark: impl FnOnce(&Path) -> std::io::Result<()>,
) -> Result<(), String> {
    if let Some(dir) = target.parent() {
        std::fs::create_dir_all(dir).map_err(|e| e.to_string())?;
    }
    static WRITES: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
    let n = WRITES.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
    let part = target.with_file_name(format!(
        ".{}.staging.{n}.part",
        target
            .file_name()
            .and_then(|f| f.to_str())
            .unwrap_or("file")
    ));
    std::fs::write(&part, bytes)
        .and_then(|()| mark(&part))
        .and_then(|()| std::fs::rename(&part, target))
        .map_err(|e| {
            let _ = std::fs::remove_file(&part);
            e.to_string()
        })
}

/// A marked copy beside where it is to go, gone if it isn't put there.
pub struct Beside {
    part: PathBuf,
    target: PathBuf,
}

impl Beside {
    /// Copies `from`, something a server or a model sent.
    pub fn copy(from: &Path, target: &Path) -> std::io::Result<Self> {
        static COPIES: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
        let n = COPIES.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        let part = format!(".conduit-{}-{n}.part", std::process::id());
        let copy = Self {
            part: target.with_file_name(part),
            target: target.to_path_buf(),
        };
        std::fs::copy(from, &copy.part)?;
        mark_saved(&copy.part);
        Ok(copy)
    }

    pub fn put(self) -> std::io::Result<()> {
        std::fs::rename(&self.part, &self.target)
    }
}

impl Drop for Beside {
    fn drop(&mut self) {
        // Nothing is there once it was put.
        let _ = std::fs::remove_file(&self.part);
    }
}

/// Copies `from`, something a server or a model sent, to `target`, where the
/// user saves it, and marks it.
pub fn save_marked(from: &Path, target: &Path) -> std::io::Result<()> {
    std::fs::copy(from, target)?;
    mark_saved(target);
    Ok(())
}

/// [`save_marked`] for `bytes`.
pub fn save_bytes_marked(bytes: &[u8], target: &Path) -> std::io::Result<()> {
    std::fs::write(target, bytes)?;
    mark_saved(target);
    Ok(())
}

/// A disk that keeps no such mark still gets the file the user asked for.
fn mark_saved(target: &Path) {
    if let Err(e) = mark_downloaded(target) {
        log::warn!("a saved file was not marked as downloaded: {e}");
    }
}

/// Marks the file at `path` as downloaded, as a browser does, so that the
/// system asks before it runs one. Linux has no such mark.
pub fn mark_downloaded(path: &Path) -> std::io::Result<()> {
    #[cfg(target_os = "macos")]
    {
        use std::os::unix::ffi::OsStrExt as _;
        let path = std::ffi::CString::new(path.as_os_str().as_bytes())?;
        let now = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map_or(0, |d| d.as_secs());
        // Flags, time, the app that fetched it, and no id of a record.
        let mark = format!("0081;{now:x};Conduit;");
        // SAFETY: both names end in NUL, and the value is `mark.len()` bytes,
        // read only during the call.
        let set = unsafe {
            libc::setxattr(
                path.as_ptr(),
                c"com.apple.quarantine".as_ptr(),
                mark.as_ptr().cast(),
                mark.len(),
                0,
                0,
            )
        };
        if set != 0 {
            return Err(std::io::Error::last_os_error());
        }
    }
    #[cfg(windows)]
    {
        let mut zone = path.as_os_str().to_os_string();
        zone.push(":Zone.Identifier");
        std::fs::write(zone, "[ZoneTransfer]\r\nZoneId=3\r\n")?;
    }
    #[cfg(target_os = "linux")]
    let _ = path;
    Ok(())
}

/// Writes `bytes` (an image an answer carried inline) into the staging
/// directory as `name`, for Share and Save…
pub fn stage_bytes(bytes: Vec<u8>, key: &str, name: &str, cx: &App) -> Result<PathBuf, String> {
    let staging = cx
        .try_global::<FileAccess>()
        .and_then(|a| a.staging.clone())
        .unwrap_or_else(std::env::temp_dir);
    let path = staging
        .join("open")
        .join(safe_name(key))
        .join(safe_name(name));
    write_staged(&path, &bytes)?;
    Ok(path)
}

/// Downloads `file` into the staging directory, marked as downloaded, and
/// opens it. Resolves with where it was saved.
pub fn open_attachment(
    file: FileRef,
    name: &str,
    how: OpenWith,
    cx: &mut App,
) -> Task<Result<PathBuf, String>> {
    let access = cx.try_global::<FileAccess>().cloned().unwrap_or_default();
    let (Some(http), Some(staging)) = (access.http, access.staging) else {
        return Task::ready(Err("the daemon is not running".into()));
    };
    let path = staged_path(&staging, &file, name);
    let read = fetch(http, file);
    cx.spawn(async move |cx| {
        let (bytes, _) = read.await?;
        let target = path.clone();
        cx.background_executor()
            .spawn(async move { write_staged(&target, &bytes) })
            .await?;
        match how {
            OpenWith::DefaultApp => {
                cx.update(|cx| cx.open_with_system(&path));
            }
            OpenWith::QuickLook => {
                let mut child = std::process::Command::new("/usr/bin/qlmanage")
                    .arg("-p")
                    .arg(&path)
                    .stdout(std::process::Stdio::null())
                    .stderr(std::process::Stdio::null())
                    .spawn()
                    .map_err(|e| e.to_string())?;
                // Reaped once the preview closes, on a thread of its own.
                std::thread::spawn(move || {
                    let _ = child.wait();
                });
            }
        }
        Ok(path)
    })
}

/// A notice that something the user asked for failed.
pub fn say_failed(text: String, cx: &mut App) {
    if let Some(state) = cx.try_global::<crate::AppState>() {
        let toasts = state.stores.toasts.clone();
        toasts.update(cx, |t, cx| t.show(NoticeLevel::Error, text, cx));
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn formats_come_from_the_type_then_the_bytes() {
        assert_eq!(image_format("image/png", b""), Some(ImageFormat::Png));
        assert_eq!(
            image_format("image/jpeg; charset=binary", b""),
            Some(ImageFormat::Jpeg)
        );
        assert_eq!(
            image_format("application/octet-stream", b"\x89PNG\r\n\x1a\n...."),
            Some(ImageFormat::Png)
        );
        assert_eq!(
            image_format("application/octet-stream", b"RIFF\0\0\0\0WEBPVP8 "),
            Some(ImageFormat::Webp)
        );
        assert_eq!(
            image_format("", b"<svg xmlns='http://www.w3.org/2000/svg'/>"),
            Some(ImageFormat::Svg)
        );
        assert_eq!(image_format("application/pdf", b"%PDF-1.7"), None);
    }

    /// A file opened in its app, and those saved where the user says.
    #[test]
    #[cfg(target_os = "macos")]
    fn a_file_from_a_server_is_marked_as_downloaded() {
        let temp = crate::temp_dir_for_test();
        let opened = temp.path().join("open").join("tides.command");
        let saved = temp.path().join("tides.command");
        let written = temp.path().join("written.command");
        write_staged(&opened, b"echo tides").unwrap();
        std::fs::write(temp.path().join("staged"), "echo tides").unwrap();
        save_marked(&temp.path().join("staged"), &saved).unwrap();
        save_bytes_marked(b"echo tides", &written).unwrap();
        for file in [opened, saved, written] {
            assert_eq!(std::fs::read(&file).unwrap(), b"echo tides");
            let mark = std::process::Command::new("/usr/bin/xattr")
                .args(["-p", "com.apple.quarantine"])
                .arg(&file)
                .output()
                .unwrap();
            let mark = String::from_utf8(mark.stdout).unwrap();
            assert!(
                mark.starts_with("0081;") && mark.contains(";Conduit;"),
                "{mark}"
            );
        }
    }

    /// Two opens of one attachment share its path: what the second writes must
    /// not stand there unmarked while the first hands it to its app.
    #[test]
    fn a_staged_file_is_in_place_only_once_marked() {
        let temp = crate::temp_dir_for_test();
        let target = temp.path().join("tides.command");
        let stands = || std::fs::read(&target).ok();
        write_whole(&target, b"echo first", |_| Ok(())).unwrap();
        write_whole(&target, b"echo second", |part| {
            assert_eq!(std::fs::read(part).unwrap(), b"echo second");
            assert_eq!(stands().unwrap(), b"echo first", "in place before its mark");
            Ok(())
        })
        .unwrap();
        assert_eq!(stands().unwrap(), b"echo second");
        let refused = write_whole(&target, b"echo third", |_| {
            Err(std::io::Error::other("the disk keeps no marks"))
        });
        assert!(refused.is_err());
        assert_eq!(stands().unwrap(), b"echo second", "an unmarked file");
        assert_eq!(
            std::fs::read_dir(temp.path()).unwrap().count(),
            1,
            "a part was left"
        );
    }

    #[test]
    fn a_staged_file_is_in_place_only_once_whole() {
        let temp = crate::temp_dir_for_test();
        let dir = temp.path().to_path_buf();
        let target = dir.join("open").join("clip.mp4");
        write_staged(&target, b"synthetic movie bytes").unwrap();
        assert_eq!(std::fs::read(&target).unwrap(), b"synthetic movie bytes");
        let left: Vec<_> = std::fs::read_dir(target.parent().unwrap())
            .unwrap()
            .filter_map(|e| e.ok())
            .map(|e| e.file_name().to_string_lossy().to_string())
            .collect();
        assert_eq!(left, vec!["clip.mp4".to_string()], "a part file was left");
    }

    #[test]
    fn staged_names_cannot_escape_the_staging_directory() {
        let file = FileRef {
            server_id: "s".into(),
            file_id: "../../etc".into(),
        };
        let p = staged_path(Path::new("/stage"), &file, "../../.ssh/id_rsa");
        assert!(p.starts_with("/stage/open"), "{}", p.display());
        assert_eq!(p.file_name().unwrap(), "id_rsa");
        assert_eq!(safe_name(".hidden"), "hidden");
        assert_eq!(safe_name("a:b\u{0}c.pdf"), "a_b_c.pdf");
        assert_eq!(safe_name("report\u{202e}gnp.exe"), "report_gnp.exe");
        assert_eq!(safe_name(""), "attachment");
        let long = format!("{}.pdf", "é".repeat(100));
        let s = safe_name(&long);
        assert!(s.len() <= 120 && s.ends_with(".pdf"), "{s}");
        // Two servers' files with one id and name never share a path.
        let on = |server: &str| FileRef {
            server_id: server.into(),
            file_id: "file-1".into(),
        };
        assert_ne!(
            staged_path(Path::new("/stage"), &on("server-a"), "notes.md"),
            staged_path(Path::new("/stage"), &on("server-b"), "notes.md")
        );
    }
}
