//! Pictures that only this window has: a message just sent to a Direct model
//! shows them until its stored copy names its own. The message holds the
//! bytes ([`super::chat::PendingMessage::held`]); here they are found by name.

use std::sync::{Arc, Mutex, Weak};

use conduit_protocol::ChatPictureDto;

use super::files::FileRef;

/// Begins such a picture's name: none that the daemon gives has a colon.
const HELD: &str = "held:";

/// How many are remembered once their bytes are gone, for [`like`].
const REMEMBERED: usize = 32;

struct Held {
    name: String,
    size: i64,
    bytes: Weak<Vec<u8>>,
}

static PICTURES: Mutex<Vec<Held>> = Mutex::new(Vec::new());

/// A name for `bytes`, the same one as long as somebody holds them.
pub fn named(bytes: &Arc<Vec<u8>>) -> ChatPictureDto {
    static NEXT: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
    let size = bytes.len() as i64;
    let mut pictures = PICTURES.lock().unwrap_or_else(|e| e.into_inner());
    let of = Arc::downgrade(bytes);
    if let Some(known) = pictures.iter().find(|p| p.bytes.ptr_eq(&of)) {
        let name = known.name.clone();
        return ChatPictureDto { name, size };
    }
    while pictures.len() >= REMEMBERED && pictures[0].bytes.strong_count() == 0 {
        pictures.remove(0);
    }
    let n = NEXT.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
    let name = format!("{HELD}{n}");
    pictures.push(Held {
        name: name.clone(),
        size,
        bytes: of,
    });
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
    let held = pictures.iter().find(|p| p.name == file.file_id)?;
    held.bytes.upgrade()
}

/// The newest of these that `stored`, a chat's own picture, can be.
pub fn like(stored: &ChatPictureDto) -> Option<FileRef> {
    let pictures = PICTURES.lock().unwrap_or_else(|e| e.into_inner());
    let held = pictures.iter().rev().find(|p| p.size == stored.size)?;
    file(&held.name)
}

#[cfg(test)]
mod tests {
    use super::*;

    /// What a message showed stands in for its stored copy, also once the bytes
    /// are gone (it was drawn by then), and for no other picture.
    #[test]
    fn a_stored_picture_is_known_by_its_size() {
        let bytes = Arc::new(vec![7u8; 90_001]);
        let held = named(&bytes);
        assert_eq!(named(&bytes), held, "another name for the same bytes");
        drop(bytes);
        let stored = |size| ChatPictureDto {
            name: "90001-0a".into(),
            size,
        };
        assert_eq!(like(&stored(90_001)), file(&held.name));
        assert_eq!(like(&stored(90_002)), None);
        assert_eq!(file("90001-0a"), None, "a chat's own");
    }
}
