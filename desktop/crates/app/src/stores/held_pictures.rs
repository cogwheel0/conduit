//! Pictures that only this window has: a message just sent to a Direct model
//! shows them until its stored copy names its own. The message holds the
//! bytes ([`super::chat::PendingMessage::held`]); here they are found by name.
//! Which stored picture one stands for, its chat knows
//! ([`super::chat::ChatStore::stand_in`]).

use std::sync::{Arc, Mutex, Weak};

use conduit_protocol::ChatPictureDto;

use super::files::FileRef;

/// Begins such a picture's name: none that the daemon gives has a colon.
const HELD: &str = "held:";

static PICTURES: Mutex<Vec<(String, Weak<Vec<u8>>)>> = Mutex::new(Vec::new());

/// A name for `bytes`, the same one as long as somebody holds them.
pub fn named(bytes: &Arc<Vec<u8>>) -> ChatPictureDto {
    static NEXT: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
    let size = bytes.len() as i64;
    let mut pictures = PICTURES.lock().unwrap_or_else(|e| e.into_inner());
    pictures.retain(|(_, held)| held.strong_count() > 0);
    let of = Arc::downgrade(bytes);
    if let Some((name, _)) = pictures.iter().find(|(_, held)| held.ptr_eq(&of)) {
        let name = name.clone();
        return ChatPictureDto { name, size };
    }
    let n = NEXT.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
    let name = format!("{HELD}{n}");
    pictures.push((name.clone(), of));
    ChatPictureDto { name, size }
}

/// Where the picture `name` is read from, when it is one of these: in no chat,
/// so that it stays the same when a new chat gets its id.
pub fn file(name: &str) -> Option<FileRef> {
    name.starts_with(HELD).then(|| FileRef::in_chat("", name))
}

/// `file`'s bytes, when it is one of these and still held.
pub fn read(file: &FileRef) -> Option<Arc<Vec<u8>>> {
    let pictures = PICTURES.lock().unwrap_or_else(|e| e.into_inner());
    let (_, held) = pictures.iter().find(|(name, _)| name == &file.file_id)?;
    held.upgrade()
}
