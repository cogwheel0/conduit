//! What unsent messages hold beside their words is stored with their drafts, so
//! that it is there again after a restart: files (the daemon keeps a copy of
//! each), pages, notes and knowledge. A chat's draft gives it back the first
//! time it is read in a run; from then on this app knows better.
//!
//! Nothing is noted down as files come and go: after every change what each
//! draft holds is compared with what is stored of it.

use std::collections::{HashMap, HashSet};

use conduit_protocol::{ContextAttachmentKind, DraftFileDto, DraftItemDto, methods};

use super::*;

type Answer<T> = Pin<Box<dyn Future<Output = Option<T>> + Send>>;

type Keep = Box<dyn Fn(DraftKey, String, Arc<Vec<u8>>) -> Answer<String>>;
type Read = Box<dyn Fn(DraftKey, String) -> Answer<Vec<u8>>>;

/// The daemon's copies of files, by the draft they are for. None: the file
/// can't be kept, or is gone.
pub struct Copies {
    pub keep: Keep,
    pub read: Read,
}

enum FileCopy {
    Making,
    Kept(String),
    /// Not to be had: the file lasts as long as the app runs.
    None,
    /// It is gone, as is the file. What is stored of it stays until the file is
    /// taken out.
    Gone(DraftFileDto),
}

#[derive(Default)]
pub(super) struct Lasting {
    /// None: this composer stores words alone.
    copies: Option<Copies>,
    /// By the file's id.
    of: HashMap<u64, FileCopy>,
    /// Files that are back, while their bytes are read: as they are stored.
    coming: HashMap<u64, DraftFileDto>,
    /// What is stored of the drafts read in this run.
    stored: HashMap<DraftKey, Vec<DraftItemDto>>,
    /// What was refused: not tried again as it is, until the daemon is back.
    refused: HashMap<DraftKey, Vec<DraftItemDto>>,
    saving: bool,
}

impl Lasting {
    /// Another account.
    pub(super) fn forget(&mut self) {
        let copies = self.copies.take();
        *self = Self {
            copies,
            ..Self::default()
        };
    }

    pub(super) fn try_again(&mut self) {
        self.refused.clear();
    }

    pub(super) fn moved(&mut self, now: impl Fn(&DraftKey) -> DraftKey) {
        self.refused.clear();
        for (key, items) in std::mem::take(&mut self.stored) {
            self.stored.insert(now(&key), items);
        }
    }

    pub(super) fn deleted(&mut self, of_it: impl Fn(&DraftKey) -> bool) {
        self.stored.retain(|key, _| !of_it(key));
    }

    /// `key`'s chat was just made: nothing is stored of it.
    pub(super) fn begun(&mut self, key: &DraftKey) {
        if self.copies.is_some() {
            self.stored.entry(key.clone()).or_default();
        }
    }
}

/// What one message holds, wherever it waits.
#[derive(Clone, Copy)]
pub(super) struct Held<'a> {
    files: &'a [Attachment],
    knowledge: &'a [KnowledgeSummary],
    context: &'a [ContextAttachmentDto],
}

impl<'a> From<&'a OneShot> for Held<'a> {
    fn from(used: &'a OneShot) -> Self {
        Self {
            files: &used.attachments,
            knowledge: &used.knowledge,
            context: &used.context,
        }
    }
}

/// A message that is not sent, and the draft it is stored in.
struct Message<'a> {
    key: &'a DraftKey,
    held: Held<'a>,
    /// Of a temporary chat: nothing more of it is stored.
    temporary: bool,
}

/// Whether both are the same file, page, note or knowledge base, whatever has
/// become of its upload.
fn same_thing(one: &DraftItemDto, other: &DraftItemDto) -> bool {
    let same = |a: &Option<String>, b: &Option<String>| a.is_some() && a == b;
    match (&one.file, &other.file, &one.context, &other.context) {
        (Some(a), Some(b), ..) => same(&a.kept, &b.kept) || same(&a.file_id, &b.file_id),
        (None, None, Some(a), Some(b)) => (a.kind, &a.id) == (b.kind, &b.id),
        _ => false,
    }
}

fn of_file(file: DraftFileDto) -> DraftItemDto {
    DraftItemDto {
        file: Some(file),
        context: None,
    }
}

fn of_context(context: &ContextAttachmentDto) -> DraftItemDto {
    DraftItemDto {
        file: None,
        context: Some(context.clone()),
    }
}

fn knowledge_item(base: &KnowledgeSummary) -> DraftItemDto {
    DraftItemDto {
        file: None,
        context: Some(ContextAttachmentDto {
            id: base.id.clone(),
            kind: ContextAttachmentKind::Knowledge,
            name: base.name.clone(),
            url: None,
            content: None,
            collection_name: None,
            file_id: None,
        }),
    }
}

fn wire(to: UploadTo) -> &'static str {
    match to {
        UploadTo::OpenWebUi => "openWebUi",
        UploadTo::HermesGateway => "hermes",
        UploadTo::Device => "device",
        UploadTo::LibreChat => "libreChat",
    }
}

fn destination(wire: &str) -> Option<UploadTo> {
    use UploadTo::*;
    [OpenWebUi, HermesGateway, Device, LibreChat]
        .into_iter()
        .find(|to| self::wire(*to) == wire)
}

impl ComposerStore {
    /// Stores what this composer's messages hold with their drafts, and gives
    /// it back after a restart.
    pub fn keep_items(&mut self, copies: Copies, cx: &mut Context<Self>) {
        self.lasting.copies = Some(copies);
        cx.observe_self(Self::store_items).detach();
    }

    /// Every message that is not sent, with the draft it is stored in, those
    /// from outside in front of the draft put aside. What a temporary chat holds
    /// is there too, but only what was stored before may stay stored
    /// ([`Message::temporary`]).
    fn unsent_messages(&self) -> Vec<Message<'_>> {
        let shown = Held {
            files: &self.attachments,
            knowledge: &self.knowledge,
            context: &self.context,
        };
        let of = |temporary: bool| {
            move |(key, held)| Message {
                key,
                held,
                temporary,
            }
        };
        let outside = self.from_outside();
        let mut all: Vec<Message> = vec![];
        if !outside || self.outside_is_stored() {
            let shown = self.draft.iter().map(|key| (key, shown));
            all.extend(shown.map(of(self.temporary)));
        }
        if self.outside_is_stored() {
            all.extend(self.unsent_held(true).map(of(self.outside_was_temporary())));
        }
        all.extend((self.aside_held().into_iter()).map(of(self.aside_was_temporary())));
        all.extend(self.unsent_held(false).map(of(false)));
        all
    }

    /// Of `used`, which leaves the box of the new chat `key`, temporary by the
    /// account's rule: what is stored since before that stays with it, as the
    /// stored words do. The rest is given back.
    pub(super) fn part_unstored(&self, key: &DraftKey, used: &mut OneShot) -> OneShot {
        let stored = self.lasting.stored.get(key).map_or(&[][..], |items| items);
        let has = |item: Option<DraftItemDto>| {
            item.is_some_and(|item| stored.iter().any(|stored| same_thing(stored, &item)))
        };
        let gone = |file: &mut Attachment| !has(self.file_item(self.by_now(file)).map(of_file));
        let files = used.attachments.extract_if(.., gone).collect();
        used.knowledge
            .retain(|base| has(Some(knowledge_item(base))));
        (used.context).retain(|context| has(Some(of_context(context))));
        (used.mention, used.compare_with) = (None, vec![]);
        OneShot {
            scope: used.scope,
            attachments: files,
            ..OneShot::default()
        }
    }

    /// Whether what is stored of `key` can't be told or isn't known now.
    fn leaves_stored(&self, key: &DraftKey) -> bool {
        let new_chat = key.chat_id.is_none() && key.folder_id.is_none();
        if new_chat && self.has_aside() {
            return !self.aside_is_read();
        }
        self.draft.as_ref() == Some(key) && (self.draft_unknown || self.draft_reading.is_some())
    }

    /// `file` as it is by now: its upload goes on while its draft is not shown.
    fn by_now<'a>(&'a self, file: &'a Attachment) -> &'a Attachment {
        let parked = self.parked.iter().find(|p| p.local_id == file.local_id);
        parked.unwrap_or(file)
    }

    fn file_item(&self, file: &Attachment) -> Option<DraftFileDto> {
        if let Some(coming) = self.lasting.coming.get(&file.local_id) {
            return Some(coming.clone());
        }
        if let Some(FileCopy::Gone(stored)) = self.lasting.of.get(&file.local_id) {
            return Some(stored.clone());
        }
        let kept = match self.lasting.of.get(&file.local_id) {
            Some(FileCopy::Kept(name)) => Some(name.clone()),
            _ => None,
        };
        // Another backend's id is only this daemon's.
        let file_id = match (&file.to, &file.state) {
            (Some(UploadTo::OpenWebUi), UploadState::Done { file_id }) => Some(file_id.clone()),
            (Some(UploadTo::OpenWebUi), _) => file.kept_file_id.clone(),
            _ => None,
        };
        if kept.is_none() && file_id.is_none() {
            return None;
        }
        let on_a_server = matches!(file.to, Some(UploadTo::OpenWebUi | UploadTo::LibreChat));
        let error = match &file.state {
            _ if file_id.is_some() => None,
            UploadState::Failed { error, .. } => Some(error.clone()),
            // May be on the server when the app ends: never sent again by itself.
            UploadState::Uploading { .. } | UploadState::Done { .. } if on_a_server => {
                Some("the app ended while it was sent".into())
            }
            _ => None,
        };
        Some(DraftFileDto {
            name: file.name.clone(),
            size: file.size as i64,
            kept,
            file_id,
            destination: file.to.map(|to| wire(to).to_string()),
            account: file.to.and_then(|to| self.accounts.of(to)),
            failed: error.is_some(),
            error,
        })
    }

    fn items(&self, key: &DraftKey) -> Vec<DraftItemDto> {
        let stored = self.lasting.stored.get(key).map_or(&[][..], |items| items);
        let mut items: Vec<DraftItemDto> = vec![];
        for message in self.unsent_messages() {
            if message.key != key {
                continue;
            }
            let held = message.held;
            let files = held.files.iter().map(|file| self.by_now(file));
            let files = files.filter_map(|file| self.file_item(file));
            let its = (files.map(of_file))
                .chain(held.knowledge.iter().map(knowledge_item))
                .chain(held.context.iter().map(of_context));
            // Nothing of a temporary chat is stored. Where the account's rule
            // alone made it one, what was before stays until it is sent or taken
            // out, as its words do.
            items.extend(its.filter(|item| {
                !message.temporary || stored.iter().any(|stored| same_thing(stored, item))
            }));
        }
        items
    }

    fn store_items(&mut self, cx: &mut Context<Self>) {
        if self.lasting.copies.is_none() {
            return;
        }
        self.copy_files(cx);
        if self.lasting.saving {
            return;
        }
        let kept = |items: &[DraftItemDto]| -> HashSet<String> {
            let files = items.iter().filter_map(|item| item.file.as_ref());
            files.filter_map(|file| file.kept.clone()).collect()
        };
        let mut next: Option<(DraftKey, Vec<DraftItemDto>)> = None;
        for (key, stored) in &self.lasting.stored {
            if self.leaves_stored(key) {
                continue;
            }
            let items = self.items(key);
            if items == *stored || self.lasting.refused.get(key) == Some(&items) {
                continue;
            }
            // A file that moves from one draft to another is named by the new
            // one first: a copy no draft names is deleted.
            let names_more = !kept(&items).is_subset(&kept(stored));
            if next.is_none() || names_more {
                next = Some((key.clone(), items));
            }
            if names_more {
                break;
            }
        }
        let Some((key, items)) = next else {
            return;
        };
        self.lasting.saving = true;
        let call = self.rpc.call::<methods::DraftsSave>(&DraftSave {
            chat_id: key.chat_id.clone(),
            folder_id: key.folder_id.clone(),
            text: None,
            items: Some(items.clone()),
            account: self.accounts.in_charge.clone(),
        });
        let scope = self.scope;
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            let result = call.await;
            let _ = this.update(cx, |s, cx| {
                if s.scope != scope {
                    return;
                }
                s.lasting.saving = false;
                let key = s.owed.now(&key);
                let kept = match result {
                    Ok(draft) => draft.stored,
                    Err(e) => {
                        log::warn!("drafts.save: {e}");
                        false
                    }
                };
                if !kept {
                    s.lasting.refused.insert(key, items);
                } else if let Some(stored) = s.lasting.stored.get_mut(&key) {
                    *stored = items;
                }
                s.store_items(cx);
            });
        })
        .detach();
    }

    /// Asks for a copy of every file that a draft can name and that has none,
    /// and forgets those of files that are gone.
    fn copy_files(&mut self, cx: &mut Context<Self>) {
        let mut copied = vec![];
        let mut there: HashSet<u64> = self.parked.iter().map(|file| file.local_id).collect();
        for message in self.unsent_messages() {
            let key = message.key;
            let stores = !message.temporary && self.lasting.stored.contains_key(key);
            for file in message.held.files {
                there.insert(file.local_id);
                if let Some(bytes) = &self.by_now(file).bytes
                    && stores
                    && !self.lasting.of.contains_key(&file.local_id)
                {
                    copied.push((key.clone(), file.local_id, file.name.clone(), bytes.clone()));
                }
            }
        }
        self.lasting.of.retain(|id, _| there.contains(id));
        self.lasting.coming.retain(|id, _| there.contains(id));
        let Some(copies) = &self.lasting.copies else {
            return;
        };
        for (key, id, name, bytes) in copied {
            self.lasting.of.insert(id, FileCopy::Making);
            let copy = (copies.keep)(key, name, bytes);
            cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
                let name = copy.await;
                let _ = this.update(cx, |s, cx| {
                    match (s.lasting.of.get_mut(&id), name) {
                        (Some(copy @ FileCopy::Making), Some(name)) => *copy = FileCopy::Kept(name),
                        (Some(copy), None) => *copy = FileCopy::None,
                        // The file was sent or taken out meanwhile.
                        (_, Some(name)) => s.release_held_ids(vec![name], cx),
                        (None, None) => {}
                    }
                    s.store_items(cx);
                });
            })
            .detach();
        }
    }

    /// `key`'s draft was read, and holds `items`: back they are, the first time.
    pub(super) fn items_read(
        &mut self,
        key: &DraftKey,
        items: Option<Vec<DraftItemDto>>,
        cx: &mut Context<Self>,
    ) {
        let Some(items) = items.filter(|_| self.lasting.copies.is_some()) else {
            return;
        };
        if self.lasting.stored.contains_key(key) {
            return;
        }
        let mut used = OneShot {
            scope: self.scope,
            ..OneShot::default()
        };
        for item in &items {
            if let Some(file) = &item.file {
                used.attachments.push(self.file_back(key, file, cx));
            } else if let Some(context) = &item.context {
                if context.kind == ContextAttachmentKind::Knowledge && context.file_id.is_none() {
                    used.knowledge.push(KnowledgeSummary {
                        id: context.id.clone(),
                        name: context.name.clone(),
                        description: None,
                    });
                } else {
                    used.context.push(context.clone());
                }
            }
        }
        let some = !items.is_empty();
        self.lasting.stored.insert(key.clone(), items);
        if some {
            self.hold_stored(key, used, cx);
        }
    }

    /// A stored file as its message shows it again. What may be on a server
    /// already is not sent again by itself, nor one for another account.
    fn file_back(
        &mut self,
        key: &DraftKey,
        file: &DraftFileDto,
        cx: &mut Context<Self>,
    ) -> Attachment {
        let to = file.destination.as_deref().and_then(destination);
        let account = to.and_then(|to| self.accounts.of(to));
        let elsewhere = account.is_some() && file.account.is_some() && account != file.account;
        let mut back = self.new_attachment(
            file.name.clone(),
            file.size.max(0) as u64,
            content_type_for(&file.name),
        );
        (back.to, back.added_for) = (to, None);
        let uploaded =
            (file.file_id.clone()).filter(|_| to == Some(UploadTo::OpenWebUi) && !elsewhere);
        if let Some(file_id) = &uploaded {
            back.state = UploadState::Done {
                file_id: file_id.clone(),
            };
        } else if file.kept.is_none() {
            back.state = UploadState::Failed {
                error: "its copy is gone".into(),
                retry: false,
            };
        }
        let picture = (back.content_type.as_deref())
            .and_then(format_for_mime)
            .is_some();
        let id = back.local_id;
        let Some(name) = file.kept.clone() else {
            if uploaded.is_none() {
                self.lasting.of.insert(id, FileCopy::Gone(file.clone()));
            }
            return back;
        };
        self.lasting.of.insert(id, FileCopy::Kept(name.clone()));
        if uploaded.is_some() && !picture {
            return back;
        }
        let mut stored = file.clone();
        stored.failed |= elsewhere;
        self.lasting.coming.insert(id, stored);
        if uploaded.is_none() {
            self.parked.push(back.clone());
        }
        if let Some(copies) = &self.lasting.copies {
            let copy = (copies.read)(key.clone(), name);
            cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
                let bytes = copy.await;
                let _ = this.update(cx, |s, cx| s.copy_read(id, bytes, cx));
            })
            .detach();
        }
        back
    }

    fn copy_read(&mut self, id: u64, bytes: Option<Vec<u8>>, cx: &mut Context<Self>) {
        let Some(stored) = self.lasting.coming.remove(&id) else {
            return;
        };
        let Some(file) = self.get(id) else {
            return;
        };
        let uploaded = matches!(file.state, UploadState::Done { .. });
        let Some(bytes) = bytes else {
            let copy = if uploaded {
                FileCopy::None
            } else {
                FileCopy::Gone(stored)
            };
            self.lasting.of.insert(id, copy);
            if !uploaded {
                self.fail(id, "its copy is gone".into(), false, cx);
            }
            return;
        };
        if let Some(format) = file.content_type.as_deref().and_then(format_for_mime) {
            file.image = Some(Arc::new(Image::from_bytes(format, bytes.clone())));
        }
        if uploaded {
            cx.notify();
        } else if stored.failed {
            file.bytes = Some(Arc::new(bytes));
            file.state = UploadState::Failed {
                error: stored.error.unwrap_or_else(|| "not sent".into()),
                retry: true,
            };
            cx.notify();
        } else {
            self.upload(id, Arc::new(bytes), cx);
        }
    }
}
