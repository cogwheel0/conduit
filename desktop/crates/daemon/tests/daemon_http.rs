//! `/upload` and `/files` against a minimal fake HTTP server.

use std::sync::{Arc, Mutex};

use bytes::Bytes;
use conduit_daemon::http::HttpClient;
use tokio::io::{AsyncReadExt as _, AsyncWriteExt as _};
use tokio::net::TcpListener;

#[derive(Clone, Debug, Default)]
struct Received {
    head: String,
    body: Vec<u8>,
}

impl Received {
    fn header(&self, name: &str) -> Option<String> {
        self.head.lines().find_map(|l| {
            let (k, v) = l.split_once(':')?;
            k.eq_ignore_ascii_case(name).then(|| v.trim().to_string())
        })
    }
}

/// Answers every request with `status`, `content_type` and `reply`.
async fn serve(
    status: &'static str,
    content_type: &'static str,
    reply: &'static [u8],
) -> (u16, Arc<Mutex<Vec<Received>>>) {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let seen = Arc::new(Mutex::new(vec![]));
    let seen2 = seen.clone();
    tokio::spawn(async move {
        while let Ok((mut tcp, _)) = listener.accept().await {
            let mut buf = vec![];
            let mut chunk = [0u8; 8192];
            let head_end = loop {
                let n = tcp.read(&mut chunk).await.unwrap_or(0);
                if n == 0 {
                    break None;
                }
                buf.extend_from_slice(&chunk[..n]);
                if let Some(i) = buf.windows(4).position(|w| w == b"\r\n\r\n") {
                    break Some(i + 4);
                }
            };
            let Some(head_end) = head_end else { continue };
            let head = String::from_utf8_lossy(&buf[..head_end]).to_string();
            let received = Received { head, body: vec![] };
            let length: usize = received
                .header("content-length")
                .and_then(|v| v.parse().ok())
                .unwrap_or(0);
            let mut body = buf[head_end..].to_vec();
            while body.len() < length {
                let n = tcp.read(&mut chunk).await.unwrap_or(0);
                if n == 0 {
                    break;
                }
                body.extend_from_slice(&chunk[..n]);
            }
            seen2.lock().unwrap().push(Received { body, ..received });
            let head = format!(
                "HTTP/1.1 {status}\r\ncontent-type: {content_type}\r\ncontent-length: {}\r\nconnection: close\r\n\r\n",
                reply.len()
            );
            let _ = tcp.write_all(head.as_bytes()).await;
            let _ = tcp.write_all(reply).await;
            let _ = tcp.shutdown().await;
        }
    });
    (port, seen)
}

#[tokio::test]
async fn upload_streams_the_body_with_auth_name_and_progress() {
    let (port, seen) = serve(
        "200 OK",
        "application/json",
        br#"{"id":"f1","name":"cv.pdf","size":200000}"#,
    )
    .await;
    let client = HttpClient::new(port, "secret-token");
    let body = Bytes::from(vec![7u8; 200_000]);
    let progress: Arc<Mutex<Vec<(u64, u64)>>> = Arc::default();
    let p = progress.clone();
    let result = client
        .upload(
            "résumé.pdf",
            Some("application/pdf"),
            body.clone(),
            Some(Arc::new(move |sent, total| {
                p.lock().unwrap().push((sent, total))
            })),
            2,
            Some("librechat:tide pool"),
        )
        .await
        .unwrap();
    assert_eq!(result["id"], "f1");

    let req = seen.lock().unwrap()[0].clone();
    assert!(
        req.head.starts_with("POST /upload HTTP/1.1"),
        "{}",
        req.head
    );
    assert_eq!(
        req.header("authorization").as_deref(),
        Some("Bearer secret-token")
    );
    assert_eq!(
        req.header("x-conduit-filename").as_deref(),
        Some("r%C3%A9sum%C3%A9.pdf")
    );
    assert_eq!(
        req.header("content-type").as_deref(),
        Some("application/pdf")
    );
    assert_eq!(req.header("content-length").as_deref(), Some("200000"));
    // Whose server it is for.
    assert_eq!(
        req.header("x-conduit-account").as_deref(),
        Some("librechat%3Atide%20pool")
    );
    // Which try this is, for the daemon's retry advice.
    assert_eq!(req.header("x-conduit-attempt").as_deref(), Some("2"));
    assert_eq!(req.body, body.to_vec());

    let progress = progress.lock().unwrap().clone();
    assert!(progress.len() >= 3, "several chunks: {progress:?}");
    assert!(progress.windows(2).all(|w| w[0].0 < w[1].0));
    assert_eq!(progress.last(), Some(&(200_000, 200_000)));
}

/// Only a chat message's file is named one: the daemon refuses it where the
/// account may add none, but never a channel's, a note's or a knowledge
/// base's.
#[tokio::test]
async fn upload_names_a_chat_messages_file() {
    let (port, seen) = serve("200 OK", "application/json", br#"{"id":"f1"}"#).await;
    let client = HttpClient::new(port, "secret-token");
    let body = Bytes::from_static(b"Herons");
    let upload_to = |channel| client.upload_to("a.txt", None, body.clone(), None, 1, channel, None);
    upload_to(None).await.unwrap();
    upload_to(Some("marsh")).await.unwrap();
    client
        .upload("a.txt", None, body.clone(), None, 1, None)
        .await
        .unwrap();
    let named: Vec<Option<String>> = (seen.lock().unwrap().iter())
        .map(|req| req.header("x-conduit-message"))
        .collect();
    assert_eq!(named, [Some("1".into()), None, None]);
}

#[tokio::test]
async fn a_chats_recording_names_the_account_it_is_of() {
    let (port, seen) = serve("200 OK", "application/json", br#"{"text":"Tides"}"#).await;
    let heard = HttpClient::new(port, "t")
        .transcribe(
            Bytes::from_static(b"RIFF"),
            Some("server"),
            conduit_daemon::http::TranscribeFor::Chat {
                account: Some("librechat:a"),
                model: Some("m"),
                chat_id: None,
            },
        )
        .await
        .unwrap();
    assert_eq!(heard["text"], "Tides");
    let req = seen.lock().unwrap()[0].clone();
    assert_eq!(
        req.header("x-conduit-account").as_deref(),
        Some("librechat%3Aa")
    );
}

#[tokio::test]
async fn upload_surfaces_the_daemons_error_code() {
    let (port, _) = serve(
        "503 Service Unavailable",
        "application/json",
        br#"{"code":"rpc.daemonUnavailable","debugMessage":"core starting","retryable":false}"#,
    )
    .await;
    let client = HttpClient::new(port, "t");
    let e = client
        .upload("a.txt", None, Bytes::from_static(b"hi"), None, 1, None)
        .await
        .unwrap_err();
    assert_eq!(e.code.as_str(), "rpc.daemonUnavailable");
}

#[tokio::test]
async fn files_are_fetched_with_the_bearer_token() {
    let (port, seen) = serve("200 OK", "image/png", b"\x89PNG....").await;
    let client = HttpClient::new(port, "tok");
    let file = client.file("server 1", "abc/def").await.unwrap();
    assert_eq!(file.content_type, "image/png");
    assert_eq!(&file.bytes[..], b"\x89PNG....");
    let req = seen.lock().unwrap()[0].clone();
    assert!(
        req.head
            .starts_with("GET /files/server%201/abc%2Fdef HTTP/1.1"),
        "{}",
        req.head
    );
    assert_eq!(req.header("authorization").as_deref(), Some("Bearer tok"));
}

#[tokio::test]
async fn a_status_without_a_problem_body_keeps_the_status() {
    let (port, _) = serve("404 Not Found", "text/plain", b"no such endpoint").await;
    let e = HttpClient::new(port, "t").file("s", "x").await.unwrap_err();
    assert_eq!(e.code.as_str(), "transport.http");
    assert_eq!(e.args.get("status").map(String::as_str), Some("404"));
}

#[tokio::test]
async fn a_chats_own_picture_is_read_for_its_chat() {
    let (port, seen) = serve("200 OK", "image/png", b"heron").await;
    let picture = HttpClient::new(port, "t")
        .chat_picture("local:pier 1", "9-0a1b")
        .await
        .unwrap();
    assert_eq!(picture.bytes, "heron");
    let req = seen.lock().unwrap()[0].clone();
    let line = "GET /chat-pictures/9-0a1b HTTP/1.1";
    assert!(req.head.starts_with(line), "{}", req.head);
    let chat = req.header("x-conduit-chat");
    assert_eq!(chat.as_deref(), Some("local%3Apier%201"));
}

#[tokio::test]
async fn a_draft_file_is_kept_and_read_for_its_chat() {
    let (port, seen) = serve(
        "200 OK",
        "application/json",
        br#"{"name":"k1-tide pool.txt"}"#,
    )
    .await;
    let client = HttpClient::new(port, "t");
    let kept = client
        .keep_draft_file(None, Some("gar den"), "tide pool.txt", Bytes::from("High"))
        .await
        .unwrap();
    assert_eq!(kept, "k1-tide pool.txt");
    let req = seen.lock().unwrap()[0].clone();
    assert!(req.head.starts_with("POST /draft-files HTTP/1.1"));
    let header = |name| req.header(name);
    assert_eq!(header("x-conduit-folder").as_deref(), Some("gar%20den"));
    assert_eq!(header("x-conduit-chat"), None);
    assert_eq!(req.body, b"High");

    let (port, seen) = serve("200 OK", "application/octet-stream", b"High").await;
    let file = HttpClient::new(port, "t")
        .draft_file(Some("chat-1"), None, &kept)
        .await
        .unwrap();
    assert_eq!(file.bytes, "High");
    let req = seen.lock().unwrap()[0].clone();
    let line = "GET /draft-files/k1-tide%20pool.txt HTTP/1.1";
    assert!(req.head.starts_with(line), "{}", req.head);
    assert_eq!(req.header("x-conduit-chat").as_deref(), Some("chat-1"));
}
