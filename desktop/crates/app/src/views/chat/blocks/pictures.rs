//! The pictures a message carries itself (`data:` URLs), as [`super::file_list`]
//! draws them.

use std::sync::Arc;

use conduit_protocol::ChatFileDto;
use gpui_kit::{App, ElementId, Image, ImageFormat, ImageSource, Window};

use super::{ImageState, decode_data_image, fit_image};
use crate::stores::media::CarriedImage;

type Decoded = Vec<Option<Arc<Image>>>;

#[cfg(test)]
thread_local! {
    /// How often a message's pictures were decoded.
    pub(crate) static DECODINGS: std::cell::Cell<usize> = const { std::cell::Cell::new(0) };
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
