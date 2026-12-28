//! The daemon's copies of the files that unsent messages hold.

use std::sync::Arc;

use super::daemon_files::CURRENT_HTTP;
use crate::stores::composer::{Copies, DraftKey, NoCopy};

/// Over the daemon's HTTP client, on its tokio runtime: a large file's copy
/// holds up no window.
pub(super) fn daemon_copies() -> Copies {
    Copies {
        keep: Box::new(|draft: DraftKey, name: String, bytes: Arc<Vec<u8>>| {
            let Some(http) = CURRENT_HTTP.lock().ok().and_then(|http| http.clone()) else {
                return Box::pin(std::future::ready(None));
            };
            Box::pin(on_the_runtime(async move {
                let body = bytes::Bytes::from(bytes.to_vec());
                let (chat, folder) = (draft.chat_id.as_deref(), draft.folder_id.as_deref());
                http.keep_draft_file(chat, folder, &name, body).await.ok()
            }))
        }),
        read: Box::new(|draft: DraftKey, name: String| {
            let Some(http) = CURRENT_HTTP.lock().ok().and_then(|http| http.clone()) else {
                return Box::pin(std::future::ready(Err(NoCopy::NotNow)));
            };
            let read = on_the_runtime(async move {
                let (chat, folder) = (draft.chat_id.as_deref(), draft.folder_id.as_deref());
                Some(match http.draft_file(chat, folder, &name).await {
                    Ok(file) => Ok(file.bytes.to_vec()),
                    Err(e) if e.code.as_str() == "resource.notFound" => Err(NoCopy::Gone),
                    Err(e) => {
                        log::warn!("draft-files: {}", e.code.as_str());
                        Err(NoCopy::NotNow)
                    }
                })
            });
            Box::pin(async move { read.await.unwrap_or(Err(NoCopy::NotNow)) })
        }),
    }
}

async fn on_the_runtime<T: Send + 'static>(
    work: impl Future<Output = Option<T>> + Send + 'static,
) -> Option<T> {
    let work = conduit_daemon::runtime::shared().spawn(work);
    work.await.ok().flatten()
}
