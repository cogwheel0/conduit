//! Pictures that only this window has: a message just sent to a Direct model
//! shows them until its stored copy names its own. The message holds the
//! bytes ([`super::chat::PendingMessage::held`]); here they are found by name.

use std::sync::{Arc, Mutex, Weak};

use conduit_protocol::{ChatFileDto, ChatPictureDto};
use gpui_kit::App;

use super::files::{FileRef, retry_file_image};

/// Begins such a picture's name: none that the daemon gives has a colon.
const HELD: &str = "held:";

/// How many are remembered once their bytes are gone, for [`stood_for`].
const REMEMBERED: usize = 32;

struct Held {
    name: String,
    size: i64,
    bytes: Weak<Vec<u8>>,
    /// What its message shows once it is stored ([`stored`]).
    stored: Option<FileRef>,
}

impl Held {
    fn is_gone(&self) -> bool {
        self.bytes.strong_count() == 0
    }
}

#[cfg(not(test))]
static PICTURES: Mutex<Vec<Held>> = Mutex::new(Vec::new());

// One window's each: tests run side by side.
#[cfg(test)]
thread_local! {
    static PICTURES: Mutex<Vec<Held>> = const { Mutex::new(Vec::new()) };
}

fn pictures<T>(of: impl FnOnce(&mut Vec<Held>) -> T) -> T {
    let with = |all: &Mutex<Vec<Held>>| of(&mut all.lock().unwrap_or_else(|e| e.into_inner()));
    #[cfg(not(test))]
    return with(&PICTURES);
    #[cfg(test)]
    PICTURES.with(with)
}

/// A name for `bytes`, the same one as long as somebody holds them.
pub fn named(bytes: &Arc<Vec<u8>>) -> ChatPictureDto {
    static NEXT: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
    let size = bytes.len() as i64;
    let of = Arc::downgrade(bytes);
    pictures(|all| {
        if let Some(known) = all.iter().find(|p| p.bytes.ptr_eq(&of)) {
            let name = known.name.clone();
            return ChatPictureDto { name, size };
        }
        // One that is gone still stands for its stored copy, or for nothing.
        let mut left = all.iter().rev().filter(|p| p.is_gone()).count();
        all.retain(|p| {
            if !p.is_gone() {
                return true;
            }
            let newer = left <= REMEMBERED;
            left = left.saturating_sub(1);
            newer && p.stored.is_some()
        });
        let n = NEXT.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        let name = format!("{HELD}{n}");
        all.push(Held {
            name: name.clone(),
            size,
            bytes: of,
            stored: None,
        });
        ChatPictureDto { name, size }
    })
}

/// Where the picture `name` is read from, when it is one of these: in no chat,
/// so that it stays the same when a new chat gets its id.
pub fn file(name: &str) -> Option<FileRef> {
    name.starts_with(HELD).then(|| FileRef::in_chat("", name))
}

/// `file`'s bytes, when it is one of these and still held.
pub fn read(file: &FileRef) -> Option<Arc<Vec<u8>>> {
    pictures(|all| {
        let held = all.iter().find(|p| p.name == file.file_id)?;
        held.bytes.upgrade()
    })
}

/// A message that showed the files `sent` is stored in chat `chat` with
/// `files`: each picture's stored copy is known from here on, by its place.
pub fn stored(chat: &str, sent: &[ChatFileDto], files: &[ChatFileDto]) {
    let own = |files: &[ChatFileDto]| -> Vec<ChatPictureDto> {
        files.iter().filter_map(|f| f.in_chat.clone()).collect()
    };
    let (sent, files) = (own(sent), own(files));
    if sent.len() != files.len() {
        return;
    }
    pictures(|all| {
        for (shown, now) in sent.iter().zip(&files) {
            let held = all.iter_mut().find(|p| p.name == shown.name);
            if let Some(held) = held.filter(|p| p.size == now.size) {
                held.stored = Some(FileRef::in_chat(chat, &now.name));
            }
        }
    })
}

/// Chat `from` goes on as `to`.
pub fn moved(from: &str, to: &str) {
    pictures(|all| {
        for stored in all.iter_mut().filter_map(|p| p.stored.as_mut()) {
            if stored.chat() == Some(from) {
                *stored = FileRef::in_chat(to, &stored.file_id);
            }
        }
    })
}

/// The one that `file`, a chat's own picture, is the stored copy of.
pub fn stood_for(file: &FileRef) -> Option<FileRef> {
    pictures(|all| {
        let held = all.iter().rev().find(|p| p.stored.as_ref() == Some(file))?;
        self::file(&held.name)
    })
}

/// Another account is in charge: none stands for a stored picture any more, and
/// those that nobody holds are gone, as they were drawn, too.
pub fn let_go(cx: &mut App) {
    let gone = pictures(|all| {
        for held in all.iter_mut() {
            held.stored = None;
        }
        let gone: Vec<_> = all
            .iter()
            .filter(|p| p.is_gone())
            .filter_map(|p| file(&p.name))
            .collect();
        all.retain(|p| !p.is_gone());
        gone
    });
    for file in gone {
        retry_file_image(&file, cx);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn shown(picture: ChatPictureDto) -> ChatFileDto {
        ChatFileDto {
            id: None,
            name: "heron.png".into(),
            image: true,
            content_type: None,
            data_url: None,
            in_chat: Some(picture),
            library_kind: None,
            terminal: None,
        }
    }

    fn copy(name: &str, size: i64) -> ChatFileDto {
        shown(ChatPictureDto {
            name: name.into(),
            size,
        })
    }

    /// A picture stands in for its own stored copy, also once its bytes are gone
    /// (it was drawn by then): not for another as large, in its message, in
    /// another chat, or once the account changed.
    #[gpui_kit::test]
    fn a_picture_stands_for_its_own_stored_copy_alone(cx: &mut gpui_kit::TestAppContext) {
        let two = [Arc::new(vec![7u8; 90]), Arc::new(vec![8u8; 90])];
        let held = two.each_ref().map(named);
        assert_eq!(named(&two[0]), held[0], "another name for the same bytes");
        let sent = held.clone().map(shown);
        stored("pier", &sent, &[copy("90-0a", 90), copy("90-0b", 90)]);
        drop(two);
        let at = |chat, name| stood_for(&FileRef::in_chat(chat, name));
        assert_eq!(at("pier", "90-0a"), file(&held[0].name));
        assert_eq!(at("pier", "90-0b"), file(&held[1].name));
        assert_eq!(at("pier", "90-0c"), None, "another picture of the chat");
        assert_eq!(at("quay", "90-0a"), None, "another chat");
        moved("pier", "pier-9");
        assert_eq!(at("pier-9", "90-0a"), file(&held[0].name));
        cx.update(let_go);
        assert_eq!(at("pier-9", "90-0a"), None, "another account");
    }

    /// Those behind one that is held for long go, too, and one that was never
    /// stored at once.
    #[test]
    fn what_is_gone_is_not_kept_behind_one_that_is_held() {
        let long = Arc::new(vec![1u8; 9]);
        named(&long);
        for n in 0..3 * REMEMBERED {
            let bytes = Arc::new(vec![2u8; 9]);
            let sent = shown(named(&bytes));
            if n % 2 == 0 {
                stored("pier", &[sent], &[copy(&format!("9-{n}"), 9)]);
            }
        }
        named(&Arc::new(vec![3u8; 9]));
        assert!(pictures(|all| all.len()) <= REMEMBERED + 2);
        assert!(read(&file(&named(&long).name).unwrap()).is_some());
        let last = 3 * REMEMBERED - 2;
        assert!(stood_for(&FileRef::in_chat("pier", &format!("9-{last}"))).is_some());
    }
}
