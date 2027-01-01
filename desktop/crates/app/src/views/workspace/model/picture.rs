//! A model's picture: one picked here, the server's, or one on another site once it may
//! load.

use std::rc::Rc;
use std::sync::Arc;

use base64::Engine as _;
use conduit_components::assets::IconName;
use conduit_components::views::kit::{Button, IconButton};
use conduit_protocol::{WorkspaceImageSource, WorkspaceModelDto};
use gpui_kit::prelude::*;
use gpui_kit::{
    AnyElement, App, AsyncApp, Context, Image, ImageFormat, PathPromptOptions, Role, SharedString,
    WeakEntity, Window, div, px,
};

use super::ModelEditor;
use crate::l10n::{ActiveL10n as _, L10n};
use crate::stores::media;

/// The biggest profile image the editor sends (the server stores it in
/// the model's record).
const MAX_IMAGE_BYTES: usize = 1024 * 1024;

/// An image in a `data:` URL, decoded to show.
pub fn data_url_image(url: &str) -> Option<Arc<Image>> {
    let rest = url.strip_prefix("data:")?;
    let (meta, data) = rest.split_once(',')?;
    let mime = meta.strip_suffix(";base64")?;
    let format = match mime {
        "image/png" => ImageFormat::Png,
        "image/jpeg" | "image/jpg" => ImageFormat::Jpeg,
        "image/gif" => ImageFormat::Gif,
        "image/webp" => ImageFormat::Webp,
        _ => return None,
    };
    let bytes = base64::engine::general_purpose::STANDARD
        .decode(data)
        .ok()?;
    Some(Arc::new(Image::from_bytes(format, bytes)))
}

impl ModelEditor {
    /// Where the saved model's picture is on its server, when the window
    /// loads it from there: the model is saved, keeps no `data:` picture
    /// and none on another site.
    pub(super) fn server_picture(
        &self,
        m: &WorkspaceModelDto,
        cx: &App,
    ) -> Option<crate::stores::files::ModelImageRef> {
        if m.id.is_empty() || m.image_source != WorkspaceImageSource::Server {
            return None;
        }
        let server_id = self
            .stores
            .accounts
            .read(cx)
            .active()
            .map(|a| a.connection.id.clone())?;
        Some(crate::stores::files::ModelImageRef {
            server_id,
            model_id: m.id.clone(),
        })
    }

    /// The picture the editor shows: one drawn here, else the server's
    /// once loaded, else one on another site once the user lets it load;
    /// None for the model's initial.
    pub(super) fn picture(
        &self,
        window: &mut Window,
        cx: &mut App,
    ) -> Option<gpui_kit::ImageSource> {
        if let Some(image) = &self.image {
            return Some(gpui_kit::ImageSource::Image(image.clone()));
        }
        if self.image_removed {
            return None;
        }
        if let Some((url, host)) = self.remote_picture(cx) {
            if !media::may_load(&url, &host, cx) {
                return None;
            }
            return match media::image_state(&url, window, cx)? {
                Ok(loaded) => Some(gpui_kit::ImageSource::Render(loaded.tile.render)),
                Err(_) => None,
            };
        }
        // The server's: only for a model it has.
        self.id.as_ref()?;
        let picture = self.server_picture(&self.model, cx)?;
        match crate::stores::files::model_image_state(&picture, window, cx)? {
            Ok(image) => Some(gpui_kit::ImageSource::Render(image)),
            Err(_) => None,
        }
    }

    /// A picture on another site ([`WorkspaceImageSource::Remote`]): its
    /// address and host. It follows an answer's pictures' rule
    /// ([`media::classify`]): fetching it tells that site the user opened
    /// the model, so it loads only after Load Image (until the app quits)
    /// or while its host is in Settings › Chats › Remote Content, and then
    /// through the daemon's anonymous `/media/image`.
    pub(super) fn remote_picture(&self, cx: &App) -> Option<(String, String)> {
        if self.image.is_some()
            || self.image_removed
            || self.model.image_source != WorkspaceImageSource::Remote
        {
            return None;
        }
        let raw = self.model.image_url.as_deref()?;
        match media::classify(raw, media::ServerOrigin::active(cx).as_ref()) {
            media::LinkTarget::Remote { url, host } => Some((url, host)),
            _ => None,
        }
    }

    /// Whether the model has a picture on another site that has not been
    /// let load: the E2E pass.
    pub fn remote_picture_waits(&self, cx: &App) -> Option<String> {
        self.remote_picture(cx)
            .filter(|(url, host)| !media::may_load(url, host, cx))
            .map(|(_, host)| host)
    }

    /// Whether the last frame drew a picture (not the initial): the E2E
    /// pass. (The picture itself loads only while drawing.)
    pub fn shows_picture(&self) -> bool {
        self.drew_picture.get()
    }

    pub(super) fn pick_image(&mut self, cx: &mut Context<Self>) {
        let paths = cx.prompt_for_paths(PathPromptOptions {
            files: true,
            directories: false,
            multiple: false,
            prompt: None,
        });
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            let Ok(Ok(Some(mut paths))) = paths.await else {
                return;
            };
            let Some(path) = paths.pop() else {
                return;
            };
            let _ = this.update(cx, |s, cx| s.set_image_from(&path, cx));
        })
        .detach();
    }

    /// The profile image from the file at `path`, as a `data:` URL.
    pub fn set_image_from(&mut self, path: &std::path::Path, cx: &mut Context<Self>) {
        let l = cx.l10n().clone();
        let mime = match path
            .extension()
            .and_then(|e| e.to_str())
            .map(str::to_ascii_lowercase)
            .as_deref()
        {
            Some("png") => "image/png",
            Some("jpg" | "jpeg") => "image/jpeg",
            Some("gif") => "image/gif",
            Some("webp") => "image/webp",
            _ => {
                self.failure = Some(l.desktop_workspace_model_image_failed());
                cx.notify();
                return;
            }
        };
        match std::fs::read(path) {
            Ok(bytes) if bytes.len() <= MAX_IMAGE_BYTES => {
                let url = format!(
                    "data:{mime};base64,{}",
                    base64::engine::general_purpose::STANDARD.encode(&bytes)
                );
                self.image = data_url_image(&url);
                self.model.image_url = Some(url);
            }
            Ok(_) => self.failure = Some(l.desktop_workspace_image_too_large()),
            Err(_) => self.failure = Some(l.desktop_workspace_model_image_failed()),
        }
        cx.notify();
    }
}

/// Beside a model's initial while its picture on another site waits:
/// where the picture is, Load Image, and a menu with Always Load Images
/// from that site, as an answer's picture offers.
pub(super) fn remote_picture_prompt(
    url: &str,
    host: &str,
    l: &L10n,
    t: &conduit_components::theme::ConduitTheme,
) -> AnyElement {
    use crate::views::chat::remote_image::ImageAction;
    use gpui_kit::component::native_menu::NativeMenu;

    let r = t.roles;
    let load_url = url.to_string();
    let menu = {
        let load = (l.desktop_load_image(), url.to_string());
        let always = (l.desktop_always_load_images_from(host), host.to_string());
        move |position, window: &mut Window, cx: &mut App| {
            NativeMenu::new()
                .menu(load.0.clone(), Box::new(ImageAction::Load(load.1.clone())))
                .separator()
                .menu(
                    always.0.clone(),
                    Box::new(ImageAction::AllowHost(always.1.clone())),
                )
                .show(position, window, cx);
        }
    };
    div()
        .id("model-image-remote")
        .role(Role::Group)
        .aria_label(SharedString::from(l.desktop_remote_image_label(host)))
        .flex()
        .flex_col()
        .gap(px(4.))
        .min_w_0()
        .child(
            div()
                .truncate()
                .text_size(px(t.metrics.small))
                .text_color(r.text_subtle)
                .child(SharedString::from(l.desktop_remote_image_from(host))),
        )
        .child(
            div()
                .flex()
                .items_center()
                .gap(px(4.))
                .child(
                    Button::new("model-image-load", l.desktop_load_image())
                        .on_click(Rc::new(move |_, _, cx| media::load_once(&load_url, cx))),
                )
                .child(
                    IconButton::new(
                        "model-image-options",
                        IconName::ChevronDown,
                        l.desktop_image_options(),
                    )
                    .size(24., 14.)
                    .round()
                    .on_click(Rc::new(move |e, window, cx| menu(e.position(), window, cx))),
                ),
        )
        .into_any_element()
}
