//! A picture too large for a message to a Direct or Apple model, made to fit
//! as the phones make it (the core's `_inlineImageSource`): as a JPEG, when
//! that is smaller and goes in beside the message's other pictures, else
//! refused as it is. A GIF or a WebP is never converted: a JPEG would lose
//! its animation or its transparency.

use std::sync::Arc;

use gpui_kit::{AsyncApp, Context, WeakEntity};

use super::{ComposerStore, Converter, Files, UploadError, UploadState, extension, jpeg_name};

/// Refused for the pictures' budget (the core's `DirectAttachmentRefusal`).
const TOGETHER: &str = "imagesTooLarge";
/// Over the whole budget by itself (the core's `FileRefusalReason`).
const ALONE: &str = "fileTooLarge";

impl ComposerStore {
    /// Takes picture `id`, refused with `e` for the pictures' budget, in
    /// hand: true when it is being converted, or was refused as too large by
    /// itself. False leaves the refusal as it is.
    pub(super) fn fit_picture(&mut self, id: u64, e: &UploadError, cx: &mut Context<Self>) -> bool {
        let Some(limit) = e.limit.filter(|_| e.reason.as_deref() == Some(TOGETHER)) else {
            return false;
        };
        let device = self.files() == Files::Device;
        let Some(a) = self.attachments.iter().find(|a| a.local_id == id) else {
            return false;
        };
        let ext = extension(&a.name);
        let eligible = device
            && !a.converted
            && (matches!(ext.as_str(), "png" | "jpg" | "jpeg") || self.converts(&a.name));
        let bytes = a.bytes.clone().filter(|_| eligible);
        let (Some(convert), Some(bytes)) = (self.converter.clone(), bytes) else {
            return self.refuse_alone(id, e, a.size, limit, cx);
        };
        let Some(a) = self.get(id) else {
            return false;
        };
        a.state = UploadState::Converting;
        a.conversion += 1;
        let conversion = a.conversion;
        cx.notify();
        let picture = bytes.clone();
        let made = cx
            .background_executor()
            .spawn(async move { jpeg_of(&convert, &picture, &ext) });
        let e = e.clone();
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            let jpeg = made.await;
            let _ = this.update(cx, |s, cx| {
                // Removed meanwhile, or taken elsewhere; or converted again, for
                // another model and what that one takes.
                let Some((judged, held_for)) = s
                    .get(id)
                    .filter(|a| a.state == UploadState::Converting && a.conversion == conversion)
                    .map(|a| (a.judged_with.clone(), a.held_for.clone()))
                else {
                    return;
                };
                // The message goes elsewhere now, or to another model with its
                // own limit, or the pictures beside it changed: judged again as
                // it was added.
                let shown = s.attachments.iter().any(|a| a.local_id == id);
                if !shown
                    || s.files() != Files::Device
                    || held_for != s.held_for_now()
                    || s.tray_changed(&judged)
                {
                    s.upload(id, bytes, cx);
                    return;
                }
                let whole = bytes.len() as u64;
                let jpeg = jpeg.ok().filter(|j| (j.len() as u64) < whole);
                let smallest = jpeg.as_ref().map_or(whole, |j| j.len() as u64);
                match jpeg {
                    Some(jpeg) if smallest <= limit.saturating_sub(s.pictures_before(id)) => {
                        s.becomes_jpeg(id);
                        let jpeg = Arc::new(jpeg);
                        if let Some(a) = s.get(id) {
                            a.converted = true;
                            a.name = jpeg_name(&a.name);
                            a.content_type = Some("image/jpeg".into());
                            a.image = None;
                            a.bytes = Some(jpeg.clone());
                            a.attempt = 1;
                        }
                        s.upload(id, jpeg, cx);
                    }
                    _ => {
                        if !s.refuse_alone(id, &e, smallest, limit, cx) {
                            s.refuse_file(id, e, true, cx);
                        }
                    }
                }
            });
        })
        .detach();
        true
    }

    /// Refuses picture `id`, `smallest` bytes at best, when it is over
    /// `limit` by itself: removing another makes no room for it.
    fn refuse_alone(
        &mut self,
        id: u64,
        e: &UploadError,
        smallest: u64,
        limit: u64,
        cx: &mut Context<Self>,
    ) -> bool {
        if smallest <= limit {
            return false;
        }
        let e = UploadError {
            reason: Some(ALONE.into()),
            ..e.clone()
        };
        self.refuse_file(id, e, false, cx);
        true
    }

    /// What the pictures counted before `id` weigh together.
    fn pictures_before(&self, id: u64) -> u64 {
        self.tray_before(id)
            .filter(|a| a.is_picture())
            .map(|a| a.size)
            .sum()
    }
}

/// `bytes`, a picture of type `ext`, as a JPEG: through a scratch copy of the
/// app's own, as `convert` reads files.
fn jpeg_of(convert: &Converter, bytes: &[u8], ext: &str) -> Result<Vec<u8>, String> {
    static NEXT: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
    let n = NEXT.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
    let dir = std::env::temp_dir().join(format!("conduit-fit-{}", std::process::id()));
    std::fs::create_dir_all(&dir).map_err(|e| e.to_string())?;
    let copy = dir.join(format!("{n}.{ext}"));
    let jpeg = std::fs::write(&copy, bytes)
        .map_err(|e| e.to_string())
        .and_then(|()| convert(&copy));
    let _ = std::fs::remove_file(&copy);
    jpeg
}
