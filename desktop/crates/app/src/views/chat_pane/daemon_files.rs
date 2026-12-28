//! How files reach the daemon: over its HTTP client, beside the calls.

use std::sync::{Arc, Mutex};

use gpui_kit::{App, Entity, Subscription};

use crate::stores::composer::{UploadError, UploadFuture, UploadRequest, UploadTo, Uploader};
use crate::stores::connection::ConnectionStore;

/// `/upload` through the daemon's HTTP client, on its tokio runtime;
/// `/hermes-files` for a file a message takes to the Hermes gateway,
/// `/direct-files` for one a Direct model's own request carries, or
/// `/librechat-files` for one a LibreChat model's message names
/// ([`UploadTo`]): none of those ever goes to Open WebUI.
pub fn daemon_uploader() -> Uploader {
    Arc::new(|req: UploadRequest| -> UploadFuture {
        let (tx, rx) = futures::channel::oneshot::channel();
        let http = CURRENT_HTTP.lock().ok().and_then(|h| h.clone());
        Box::pin(async move {
            let Some(http) = http else {
                return Err(UploadError::manual("the daemon is not running"));
            };
            conduit_daemon::runtime::shared().spawn(async move {
                let progress = req.progress.clone();
                let progress: conduit_daemon::http::Progress =
                    Arc::new(move |sent, total| progress(sent, total));
                let body = bytes::Bytes::from(req.bytes);
                let sent = match req.to {
                    UploadTo::OpenWebUi => {
                        http.upload_to(
                            &req.name,
                            req.content_type.as_deref(),
                            body,
                            Some(progress),
                            req.attempt,
                            req.channel_id.as_deref(),
                            req.account.as_deref(),
                        )
                        .await
                    }
                    UploadTo::HermesGateway => {
                        http.hermes_file(
                            &req.name,
                            req.content_type.as_deref(),
                            body,
                            Some(progress),
                            req.hold.as_ref().map(|(key, try_)| (key.as_str(), *try_)),
                        )
                        .await
                    }
                    UploadTo::Device => {
                        let Some(target) = req.direct.as_ref() else {
                            let _ = tx.send(Err(UploadError::manual("no model to hold it for")));
                            return;
                        };
                        http.direct_file(
                            &req.name,
                            req.content_type.as_deref(),
                            body,
                            Some(progress),
                            &target.model,
                            target.chat.as_deref(),
                            &target.tray,
                            req.hold.as_ref().map(|(key, try_)| (key.as_str(), *try_)),
                        )
                        .await
                    }
                    UploadTo::LibreChat => {
                        let Some(model) = req.model.as_deref() else {
                            let _ = tx.send(Err(UploadError::manual("no model to send it for")));
                            return;
                        };
                        http.librechat_file(
                            &req.name,
                            req.content_type.as_deref(),
                            body,
                            Some(progress),
                            model,
                            req.attempt,
                            req.account.as_deref(),
                        )
                        .await
                    }
                };
                let result = sent.map_err(|e| UploadError::from_rpc(&e)).and_then(|v| {
                    serde_json::from_value::<conduit_protocol::UploadedFile>(v)
                        .map_err(|e| UploadError::manual(e.to_string()))
                });
                let _ = tx.send(result);
            });
            rx.await
                .unwrap_or_else(|_| Err(UploadError::manual("the upload was dropped")))
        })
    })
}

/// The daemon's HTTP client, as the connection store last published it
/// (uploads run off the UI thread and cannot read GPUI globals).
pub(super) static CURRENT_HTTP: Mutex<Option<conduit_daemon::http::HttpClient>> = Mutex::new(None);

/// Publishes `connection`'s HTTP client for [`daemon_uploader`] now and on
/// every change. Each window with a composer keeps one, so uploads work
/// whichever window exists (Quick Ask with no main window, say).
pub fn follow_daemon_http(connection: &Entity<ConnectionStore>, cx: &mut App) -> Subscription {
    let publish = |connection: &Entity<ConnectionStore>, cx: &App| {
        let http = connection.read(cx).http().cloned();
        if let Ok(mut current) = CURRENT_HTTP.lock() {
            *current = http;
        }
    };
    publish(connection, cx);
    cx.observe(connection, move |connection, cx| publish(&connection, cx))
}
