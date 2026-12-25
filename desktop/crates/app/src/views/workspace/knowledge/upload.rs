//! How the Knowledge editor's files go up.

use std::path::PathBuf;
use std::pin::Pin;
use std::sync::Arc;

/// One file up through the daemon's `/upload`: its answer (the uploaded
/// file, by id), or why not.
pub type FileUpload = Arc<
    dyn Fn(
            String,
            PathBuf,
        ) -> Pin<
            Box<dyn Future<Output = Result<serde_json::Value, conduit_daemon::RpcError>> + Send>,
        > + Send
        + Sync,
>;

/// [`FileUpload`] through the daemon's HTTP client: the file read and sent
/// on the client's runtime, off the main thread.
pub fn daemon_file_upload(
    http: conduit_daemon::http::HttpClient,
    account: Option<String>,
) -> FileUpload {
    Arc::new(move |name: String, path: PathBuf| {
        let (http, account) = (http.clone(), account.clone());
        let (tx, rx) = futures::channel::oneshot::channel();
        conduit_daemon::runtime::shared().spawn(async move {
            let result = match std::fs::read(&path) {
                Ok(bytes) => {
                    http.upload(
                        &name,
                        None,
                        bytes::Bytes::from(bytes),
                        None,
                        1,
                        account.as_deref(),
                    )
                    .await
                }
                Err(e) => Err(conduit_daemon::protocol::error(
                    conduit_daemon::protocol::codes::INVALID_PARAMS,
                    e.to_string(),
                )),
            };
            let _ = tx.send(result);
        });
        Box::pin(async move {
            rx.await.map_err(|_| {
                conduit_daemon::protocol::error(
                    conduit_daemon::protocol::codes::INTERNAL,
                    "upload dropped",
                )
            })?
        })
    })
}
