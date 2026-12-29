//! A message's pictures and files, as [`super::file_list`] draws them: those
//! it carries itself (`data:` URLs), and where the others are read from.

use std::sync::Arc;

use conduit_protocol::ChatFileDto;
use gpui_kit::{
    App, ElementId, Image, ImageCacheError, ImageFormat, ImageSource, WeakEntity, Window,
};

use super::{ImageState, decode_data_image, fit_image};
use crate::stores::chat::ChatStore;
use crate::stores::files::{FileRef, file_image_state};
use crate::stores::held_pictures;
use crate::stores::media::{CarriedImage, Tile};
use crate::views::chat::rows::RowHost;

type Decoded = Vec<Option<Arc<Image>>>;

#[cfg(test)]
thread_local! {
    /// How often a message's pictures were decoded.
    pub(crate) static DECODINGS: std::cell::Cell<usize> = const { std::cell::Cell::new(0) };
}

/// Whose files a [`file_list`] shows: the account's server, for those it holds,
/// and the chat, for the pictures it holds itself.
#[derive(Clone, Copy, Default)]
pub struct FilesOf<'a> {
    pub server: Option<&'a str>,
    pub chat: Option<&'a str>,
    /// Knows what stands in for one of those.
    pub store: Option<&'a WeakEntity<ChatStore>>,
}

impl FilesOf<'_> {
    /// Where `file` is read from; none for one that is all here, or that
    /// nothing here can read.
    pub(crate) fn file(self, file: &ChatFileDto) -> Option<FileRef> {
        if let Some(picture) = &file.in_chat {
            return held_pictures::file(&picture.name)
                .or_else(|| Some(FileRef::in_chat(self.chat?, &picture.name)));
        }
        Some(FileRef {
            server_id: self.server?.to_string(),
            file_id: file.id.clone()?,
        })
    }
}

impl RowHost {
    pub(in crate::views::chat) fn chat_id(&self, cx: &App) -> Option<String> {
        let store = self.store.upgrade()?;
        Some(store.read(cx).chat_id().to_string())
    }

    /// Whose files its rows show, in [`Self::chat_id`]'s chat.
    pub(in crate::views::chat) fn files_of<'a>(&'a self, chat: &'a Option<String>) -> FilesOf<'a> {
        FilesOf {
            server: self.server_id.as_deref(),
            chat: chat.as_deref(),
            store: Some(&self.store),
        }
    }
}

/// Where `file`'s picture is. The stored copy of a message just sent names its
/// pictures anew: until one is loaded, what the window showed of it stays, also
/// where it can't be.
pub(super) fn shown_picture(
    file: &FileRef,
    of: FilesOf<'_>,
    window: &mut Window,
    cx: &mut App,
) -> Option<Result<Tile, ImageCacheError>> {
    let state = file_image_state(file, window, cx);
    if matches!(state, Some(Ok(_))) {
        return state;
    }
    let store = of.store.and_then(|store| store.upgrade());
    let held = store.and_then(|store| store.read(cx).stand_in(&file.file_id));
    held.and_then(|held| file_image_state(&held, window, cx).filter(Result::is_ok))
        .or(state)
}

/// Each of `files`' pictures carried as a `data:` URL, decoded (None for
/// any other file, or one that does not decode), in `files`' order.
pub(super) fn decoded_pictures(files: &[ChatFileDto]) -> Decoded {
    #[cfg(test)]
    DECODINGS.set(DECODINGS.get() + 1);
    files
        .iter()
        .map(|f| {
            f.data_url
                .as_deref()
                .filter(|_| f.image)
                .and_then(decode_data_image)
                .map(Arc::new)
        })
        .collect()
}

/// [`decoded_pictures`] of list `id`, kept while it is drawn: a message is
/// built again for every frame, and a picture can have 20 MB.
pub(super) fn kept_pictures(
    id: &str,
    files: &[ChatFileDto],
    window: &mut Window,
    cx: &mut App,
) -> Decoded {
    let texts: Vec<Option<(usize, u64)>> = files
        .iter()
        .map(|f| {
            let text = f.data_url.as_ref().filter(|_| f.image)?;
            Some((text.len(), gpui_kit::hash(text)))
        })
        .collect();
    if texts.iter().all(Option::is_none) {
        return vec![None; files.len()];
    }
    let id = ElementId::Name(format!("pictures-{id}").into());
    let kept = window.use_keyed_state(id, cx, |_, _| (vec![], Decoded::new()));
    kept.update(cx, |(of, pictures), _| {
        if *of != texts {
            *pictures = decoded_pictures(files);
            *of = texts;
        }
        pictures.clone()
    })
}

/// Where a picture the message carries is.
pub(super) fn carried(image: Arc<Image>, window: &mut Window, cx: &mut App) -> ImageState {
    // Drawn by GPUI, which knows an SVG's own size.
    if image.format == ImageFormat::Svg {
        return ImageState::Ready(ImageSource::Image(image), None);
    }
    match window.use_asset::<CarriedImage>(&image, cx) {
        Some(Ok(tile)) => {
            let size = fit_image(tile.size.0, tile.size.1);
            ImageState::Ready(ImageSource::Render(tile.render), Some(size))
        }
        Some(Err(_)) => ImageState::Failed,
        None => ImageState::Loading,
    }
}
