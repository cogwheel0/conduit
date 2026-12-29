//! The WebSockets to `conduitd`: how much one message of it may be.

use tokio::net::TcpStream;
use tokio_tungstenite::tungstenite::Error;
use tokio_tungstenite::tungstenite::handshake::client::{Request, Response};
use tokio_tungstenite::tungstenite::protocol::WebSocketConfig;
use tokio_tungstenite::{MaybeTlsStream, WebSocketStream, connect_async_with_config};

/// The daemon is this app's own process, and answers in one frame: a chat with
/// every picture in it. So this bounds the memory a broken one could take, no
/// more. It is above what the daemon sends at most (`kLongestRpcMessage`, in
/// characters of up to three bytes): a longer frame can't be skipped, and ends
/// the connection. tungstenite's own bound is 16 MiB for a frame.
const LONGEST_MESSAGE: usize = 1 << 30;

pub(crate) async fn connect(
    request: Request,
) -> Result<(WebSocketStream<MaybeTlsStream<TcpStream>>, Response), Error> {
    let config = WebSocketConfig::default()
        .max_message_size(Some(LONGEST_MESSAGE))
        .max_frame_size(Some(LONGEST_MESSAGE));
    connect_async_with_config(request, Some(config), false).await
}
