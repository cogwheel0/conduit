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

type Answer<T> = Pin<Box<dyn Future<Output = T> + Send>>;

type Keep = Box<dyn Fn(DraftKey, String, Arc<Vec<u8>>) -> Answer<Option<String>>>;
type Read = Box<dyn Fn(DraftKey, String) -> Answer<Result<Vec<u8>, NoCopy>>>;

/// The daemon's copies of files, by the draft they are for. `keep` gives none
/// where the file can't be kept.
pub struct Copies {
    pub keep: Keep,
    pub read: Read,
}

/// Why a copy could not be read.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum NoCopy {
    /// It is not there any more.
    Gone,
    /// It may be: the daemon did not say.
    NotNow,
}

type Making = futures::future::Shared<Answer<Option<String>>>;

/// A copy that is being made, and its file as it is stored then, but for the
/// copy's name.
type Coming = (Making, DraftFileDto);

/// Those of one file, the one that is wanted first.
type AllComing = Vec<Coming>;

enum FileCopy {
    /// Also waited for as the app quits.
    Making(Making),
    Kept(String),
    /// Not to be had: the next start says that the file is gone.
    None,
    /// It is gone, as is the file. What is stored of it stays until the file is
    /// taken out.
    Gone(DraftFileDto),
}

/// A picture that became a smaller JPEG, as it was added. A draft names it until
/// the JPEG has a copy of its own.
struct AsAdded {
    /// With its copy's name, once that is there.
    file: DraftFileDto,
    making: Option<Making>,
}

impl AsAdded {
    fn item(&self) -> DraftFileDto {
        let mut file = self.file.clone();
        if file.kept.is_none() {
            (file.failed, file.error) = (true, Some(NOT_COPIED.into()));
        }
        file
    }
}

/// Why a file that has no copy is said to be gone at the next start.
const NOT_COPIED: &str = "its copy was not finished";
/// Stored with a file whose upload the app's end may have cut short.
const CUT_SHORT: &str = "the app ended while it was sent";

#[derive(Default)]
pub(super) struct Lasting {
    /// None: this composer stores words alone.
    copies: Option<Copies>,
    /// By the file's id.
    of: HashMap<u64, FileCopy>,
    /// Beside those, of pictures that became JPEGs.
    as_added: HashMap<u64, AsAdded>,
    /// Copies that nothing here needs: given back once no draft names them.
    unneeded: Vec<String>,
    /// Files that are back, while their bytes are read: as they are stored.
    coming: HashMap<u64, DraftFileDto>,
    /// Those of them whose copy could not be read just now: the draft that
    /// names it, and its name.
    unread: HashMap<u64, (DraftKey, String)>,
    /// What is stored of the drafts read in this run.
    stored: HashMap<DraftKey, Vec<DraftItemDto>>,
    /// What was stored of them as another daemon came, which can have added more.
    more: HashMap<DraftKey, Vec<DraftItemDto>>,
    /// What was refused: not tried again as it is, until the daemon is back.
    refused: HashMap<DraftKey, Vec<DraftItemDto>>,
    saving: bool,
}

impl FileCopy {
    /// Whether `copy` is the one that is waited for.
    fn is_made_by(&self, copy: &Making) -> bool {
        matches!(self, Self::Making(now) if now.ptr_eq(copy))
    }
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

    pub(super) fn may_hold_more(&mut self) {
        self.more = self.stored.clone();
    }

    pub(super) fn is_saving(&self) -> bool {
        self.saving
    }

    pub(super) fn moved(&mut self, now: impl Fn(&DraftKey) -> DraftKey) {
        self.refused.clear();
        for drafts in [&mut self.stored, &mut self.more] {
            for (key, items) in std::mem::take(drafts) {
                drafts.insert(now(&key), items);
            }
        }
    }

    /// `copy`, of file `id`, was made as `name`, or could not be. Gives the copy
    /// that nothing needs from now on: the picture's as it was added once its
    /// JPEG has one, in whatever order they end, and one whose file was sent or
    /// taken out meanwhile.
    fn copied(&mut self, id: u64, copy: &Making, name: Option<String>) -> Option<String> {
        let as_added = self.as_added.get_mut(&id);
        match self.of.get_mut(&id) {
            Some(of @ FileCopy::Making(_)) if of.is_made_by(copy) => {
                let Some(name) = name else {
                    *of = FileCopy::None;
                    return None;
                };
                *of = FileCopy::Kept(name);
                as_added?.file.kept.clone()
            }
            of => match as_added {
                Some(first) if first.making.as_ref().is_some_and(|now| now.ptr_eq(copy)) => {
                    first.making = None;
                    first.file.kept = name.clone();
                    name.filter(|_| matches!(of, Some(FileCopy::Kept(_))))
                }
                _ => name,
            },
        }
    }

    pub(super) fn deleted(&mut self, of_it: impl Fn(&DraftKey) -> bool) {
        self.stored.retain(|key, _| !of_it(key));
        self.more.retain(|key, _| !of_it(key));
        self.refused.retain(|key, _| !of_it(key));
    }

    /// The daemon can have added to `key`'s draft since it was read.
    pub(super) fn can_hold_more(&mut self, key: &DraftKey) {
        if let Some(stored) = self.stored.get(key) {
            self.more.insert(key.clone(), stored.clone());
        }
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
    // One stored before its copy was made.
    let bare = |file: &DraftFileDto| file.kept.is_none() && file.file_id.is_none();
    match (&one.file, &other.file, &one.context, &other.context) {
        (Some(a), Some(b), ..) => {
            same(&a.kept, &b.kept)
                || same(&a.file_id, &b.file_id)
                || (bare(a) || bare(b)) && (&a.name, a.size) == (&b.name, b.size)
        }
        (None, None, Some(a), Some(b)) => (a.kind, &a.id) == (b.kind, &b.id),
        _ => false,
    }
}

/// `file` as it is while it has no copy.
fn as_not_copied(file: &DraftFileDto) -> DraftFileDto {
    DraftFileDto {
        kept: None,
        ..file.clone()
    }
}

fn of_file(file: DraftFileDto) -> DraftItemDto {
    DraftItemDto {
        file: Some(file),
        context: None,
    }
}

/// The id that `file` has on the server its message goes to.
fn on_its_server(file: &DraftFileDto) -> Option<String> {
    let to = file.destination.as_deref().and_then(destination);
    (file.file_id.clone()).filter(|_| to == Some(UploadTo::OpenWebUi) && !file.failed)
}

/// The copies that `items` name.
fn copies_of(items: &[DraftItemDto]) -> HashSet<String> {
    let files = items.iter().filter_map(|item| item.file.as_ref());
    files.filter_map(|file| file.kept.clone()).collect()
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
        cx.observe_self(|s, cx| {
            s.keep_new_chats_model(cx);
            s.store_items(cx);
        })
        .detach();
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
        let has = |item: DraftItemDto| stored.iter().any(|stored| same_thing(stored, &item));
        let gone = |file: &mut Attachment| self.stored_as(stored, self.by_now(file)).is_none();
        let files = used.attachments.extract_if(.., gone).collect();
        used.knowledge.retain(|base| has(knowledge_item(base)));
        used.context.retain(|context| has(of_context(context)));
        (used.mention, used.compare_with) = (None, vec![]);
        OneShot {
            scope: used.scope,
            attachments: files,
            ..OneShot::default()
        }
    }

    /// Whether what is stored of `key` can't be told or isn't known now.
    fn leaves_stored(&self, key: &DraftKey) -> bool {
        if self.owed.sending.contains_key(key) || self.owed.is_gone(key) {
            return true;
        }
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

    /// `file` as it is stored: also before it has a copy, and without one, so
    /// that the next start says at least what is missing.
    fn file_item(&self, file: &Attachment) -> DraftFileDto {
        if let Some(coming) = self.lasting.coming.get(&file.local_id) {
            return coming.clone();
        }
        match self.lasting.of.get(&file.local_id) {
            Some(FileCopy::Gone(stored)) => stored.clone(),
            Some(FileCopy::Kept(name)) => self.file_item_with(file, Some(name.clone())),
            _ => (self.lasting.as_added.get(&file.local_id))
                .map_or_else(|| self.file_item_with(file, None), AsAdded::item),
        }
    }

    /// What `stored` has of `file`, as it is by now. A JPEG can be there as the
    /// picture it was made of.
    fn stored_as(&self, stored: &[DraftItemDto], file: &Attachment) -> Option<DraftItemDto> {
        let as_added = self.lasting.as_added.get(&file.local_id);
        [Some(self.file_item(file)), as_added.map(AsAdded::item)]
            .into_iter()
            .flatten()
            .map(of_file)
            .find(|item| stored.iter().any(|stored| same_thing(stored, item)))
    }

    /// The copies of `file` that are still being made.
    fn coming(&self, file: &Attachment) -> AllComing {
        let of = self.lasting.of.get(&file.local_id);
        let mut coming = vec![];
        if let Some(FileCopy::Making(copy)) = of {
            coming.push((copy.clone(), self.file_item_with(file, Some(String::new()))));
        }
        if let Some(as_added) = self.lasting.as_added.get(&file.local_id)
            && let Some(copy) = &as_added.making
        {
            coming.push((copy.clone(), as_added.file.clone()));
        }
        coming
    }

    fn file_item_with(&self, file: &Attachment, kept: Option<String>) -> DraftFileDto {
        // Another backend's id is only this daemon's.
        let file_id = match (&file.to, &file.state) {
            (Some(UploadTo::OpenWebUi), UploadState::Done { file_id }) => Some(file_id.clone()),
            (Some(UploadTo::OpenWebUi), _) => file.kept_file_id.clone(),
            _ => None,
        };
        let error = match &file.state {
            _ if file_id.is_some() => None,
            _ if kept.is_none() => Some(NOT_COPIED.into()),
            // Its model may be the next one again, or after the next start.
            UploadState::Failed { .. } if file.left_out => None,
            UploadState::Failed { error, .. } => Some(error.clone()),
            // May be on the server when the app ends: never sent again by itself.
            // LibreChat's deletes what isn't sent within the hour.
            UploadState::Uploading { .. } | UploadState::Done { .. }
                if file.to == Some(UploadTo::OpenWebUi) =>
            {
                Some(CUT_SHORT.into())
            }
            _ => None,
        };
        DraftFileDto {
            name: file.name.clone(),
            size: file.size as i64,
            kept,
            file_id,
            destination: file.to.map(|to| wire(to).to_string()),
            account: file.to.and_then(|to| self.accounts.of(to)),
            failed: error.is_some(),
            error,
        }
    }

    fn items(&self, key: &DraftKey) -> Vec<DraftItemDto> {
        let items = self.items_with_copies(key).into_iter();
        items.map(|(item, _)| item).collect()
    }

    /// What is to be stored of `key`; with a file whose copy is still being made
    /// that, and the file as it is stored then.
    fn items_with_copies(&self, key: &DraftKey) -> Vec<(DraftItemDto, AllComing)> {
        let stored = self.lasting.stored.get(key).map_or(&[][..], |items| items);
        let mut items = vec![];
        for message in self.unsent_messages() {
            if message.key != key {
                continue;
            }
            let held = message.held;
            // Nothing of a temporary chat is stored. Where the account's rule
            // alone made it one, what was before stays until it is sent or taken
            // out, as its words do.
            let temporary = message.temporary;
            items.extend(held.files.iter().filter_map(|file| {
                let file = self.by_now(file);
                if !temporary {
                    // A JPEG that has its copy waits for no other.
                    let kept = self.lasting.of.get(&file.local_id);
                    let coming = match kept {
                        Some(FileCopy::Kept(_)) => vec![],
                        _ => self.coming(file),
                    };
                    return Some((of_file(self.file_item(file)), coming));
                }
                let item = self.stored_as(stored, file)?;
                // What it is stored as, and nothing that wasn't.
                let coming = self.coming(file).into_iter();
                let same = |(_, file): &Coming| same_thing(&item, &of_file(as_not_copied(file)));
                let coming = coming.filter(same).collect();
                Some((item, coming))
            }));
            let knowledge = held.knowledge.iter().map(knowledge_item);
            let beside = knowledge.chain(held.context.iter().map(of_context));
            let has = |item: &DraftItemDto| stored.iter().any(|stored| same_thing(stored, item));
            let beside = beside.filter(|item| !temporary || has(item));
            items.extend(beside.map(|item| (item, vec![])));
        }
        items
    }

    pub(super) fn store_items(&mut self, cx: &mut Context<Self>) {
        if self.lasting.copies.is_none() || self.is_unsure_of_drafts() {
            return;
        }
        self.copy_files(cx);
        if self.lasting.saving {
            return;
        }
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
            // one first, and by the old one until that is stored: a copy no
            // draft names is deleted.
            let (now, before) = (copies_of(&items), copies_of(stored));
            if self.needed_elsewhere(key, before.difference(&now)) {
                continue;
            }
            let names_more = !now.is_subset(&before);
            if next.is_none() || names_more {
                next = Some((key.clone(), items));
            }
            if names_more {
                break;
            }
        }
        let Some((key, items)) = next else {
            self.give_back_unneeded(cx);
            return;
        };
        self.lasting.saving = true;
        // Taken out of these, what came back would be there again.
        let returned = self.owed.came_back_into(&key);
        let model = self.draft_model(&key, !items.is_empty());
        let call = self.rpc.call::<methods::DraftsSave>(&DraftSave {
            chat_id: key.chat_id.clone(),
            folder_id: key.folder_id.clone(),
            text: None,
            mentions: None,
            items: Some(items.clone()),
            model,
            account: self.accounts.in_charge.clone(),
            returned: returned.clone(),
            ..Default::default()
        });
        let (scope, hermes) = (self.scope, self.hermes_of(&key));
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            let result = call.await;
            let _ = this.update(cx, |s, cx| {
                if s.scope != scope {
                    return;
                }
                s.lasting.saving = false;
                // It says nothing of what is stored under another connection.
                if s.hermes_of(&key) != hermes {
                    return s.store_items(cx);
                }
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
                } else {
                    // Refused once, a list can be stored later all the same.
                    s.lasting.refused.remove(&key);
                    if let Some(returned) = returned {
                        s.owed.knows_what_came_back(&key, &returned);
                    }
                    if let Some(stored) = s.lasting.stored.get_mut(&key) {
                        *stored = items;
                    }
                }
                s.store_items(cx);
            });
        })
        .detach();
    }

    /// Gives back what is not needed and no draft names, as it is stored or as it
    /// is to be. Not before: a save under way may still store its name, and the
    /// one that leaves it out may fail. One that was refused is tried again as the
    /// app quits.
    fn give_back_unneeded(&mut self, cx: &mut Context<Self>) {
        if self.lasting.unneeded.is_empty() {
            return;
        }
        let drafts = self.lasting.stored.iter();
        let named: HashSet<String> = drafts
            .flat_map(|(key, stored)| [copies_of(stored), copies_of(&self.items(key))])
            .flatten()
            .collect();
        let free = self
            .lasting
            .unneeded
            .extract_if(.., |name| !named.contains(name));
        let free: Vec<String> = free.collect();
        if !free.is_empty() {
            self.release_held_ids(free, cx);
        }
    }

    /// Whether another draft than `key`'s holds one of `copies`, and is not
    /// stored with it yet.
    fn needed_elsewhere<'a>(
        &self,
        key: &DraftKey,
        mut copies: impl Iterator<Item = &'a String>,
    ) -> bool {
        let others: HashSet<_> = (self.unsent_messages().iter())
            .map(|message| message.key.clone())
            .filter(|other| other != key)
            .collect();
        let mut needed = HashSet::new();
        for other in others {
            let stored = self.lasting.stored.get(&other);
            let stored = stored.map(|items| copies_of(items)).unwrap_or_default();
            let wanted = copies_of(&self.items(&other));
            needed.extend(wanted.difference(&stored).cloned());
        }
        copies.any(|name| needed.contains(name))
    }

    /// The app quits: what the drafts hold is stored as it is, at once, and
    /// again with every copy that is made while the quit waits. A file whose copy
    /// is not is said to be gone at the next start. All of it runs in what is
    /// given back: the store's own tasks have ended by then.
    pub(super) fn store_items_on_quit(
        &self,
    ) -> Option<futures::future::BoxFuture<'static, Result<(), RpcError>>> {
        use futures::FutureExt as _;
        self.lasting.copies.as_ref()?;
        let mut drafts = vec![];
        for (key, stored) in &self.lasting.stored {
            if self.leaves_stored(key) {
                continue;
            }
            let items = self.items_with_copies(key);
            let now: Vec<_> = items.iter().map(|(item, _)| item.clone()).collect();
            if now != *stored || items.iter().any(|(_, coming)| !coming.is_empty()) {
                let names_more = !copies_of(&now).is_subset(&copies_of(stored));
                let returned = self.owed.came_back_into(key);
                drafts.push(((key.clone(), returned), names_more, now, items));
            }
        }
        if drafts.is_empty() {
            return None;
        }
        // As ever: what names a copy anew comes first. When that fails, the
        // others stay as they are stored.
        drafts.sort_by_key(|(_, names_more, ..)| !names_more);
        let (rpc, account) = (self.rpc.clone(), self.accounts.in_charge.clone());
        type Of = (DraftKey, Option<Vec<String>>);
        let save = move |(key, returned): &Of, items: Vec<DraftItemDto>| {
            let saved = rpc.call::<methods::DraftsSave>(&DraftSave {
                chat_id: key.chat_id.clone(),
                folder_id: key.folder_id.clone(),
                text: None,
                mentions: None,
                items: Some(items),
                model: None,
                account: account.clone(),
                returned: returned.clone(),
                ..Default::default()
            });
            async move {
                match saved.await?.stored {
                    true => Ok(()),
                    false => Err(conduit_daemon::protocol::error("drafts.notStored", "")),
                }
            }
        };
        let work = async move {
            for (of, _, now, _) in &drafts {
                save(of, now.clone()).await?;
            }
            for (of, _, _, items) in drafts {
                if items.iter().all(|(_, coming)| coming.is_empty()) {
                    continue;
                }
                let made = items.into_iter().map(|(item, coming)| async move {
                    for (copy, mut file) in coming {
                        file.kept = copy.await;
                        if file.kept.is_some() {
                            return of_file(file);
                        }
                    }
                    item
                });
                save(&of, futures::future::join_all(made).await).await?;
            }
            Ok(())
        };
        Some(work.boxed())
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
        // A JPEG's copy may not be named by any draft yet, nor its picture's.
        let gone = self
            .lasting
            .as_added
            .extract_if(|id, _| !there.contains(id));
        let gone: Vec<String> = gone
            .flat_map(|(id, as_added)| {
                let jpeg = match self.lasting.of.get(&id) {
                    Some(FileCopy::Kept(name)) => Some(name.clone()),
                    _ => None,
                };
                [as_added.file.kept, jpeg].into_iter().flatten()
            })
            .collect();
        self.lasting.unneeded.extend(gone);
        self.lasting.of.retain(|id, _| there.contains(id));
        self.lasting.coming.retain(|id, _| there.contains(id));
        self.lasting.unread.retain(|id, _| there.contains(id));
        let Some(copies) = &self.lasting.copies else {
            return;
        };
        for (key, id, name, bytes) in copied {
            use futures::FutureExt as _;
            let copy = (copies.keep)(key, name, bytes).shared();
            self.lasting.of.insert(id, FileCopy::Making(copy.clone()));
            cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
                let name = copy.clone().await;
                let _ = this.update(cx, |s, cx| {
                    let unneeded = s.lasting.copied(id, &copy, name);
                    s.lasting.unneeded.extend(unneeded);
                    s.store_items(cx);
                });
            })
            .detach();
        }
    }

    /// Picture `id` is about to become a smaller JPEG, which gets a copy of its
    /// own.
    pub(super) fn becomes_jpeg(&mut self, id: u64) {
        if self.lasting.copies.is_none() {
            return;
        }
        let Some(file) = self.attachments.iter().find(|a| a.local_id == id) else {
            return;
        };
        let mut file = self.file_item_with(file, Some(String::new()));
        let making;
        (file.kept, making) = match self.lasting.of.remove(&id) {
            Some(FileCopy::Kept(name)) => (Some(name), None),
            Some(FileCopy::Making(copy)) => (None, Some(copy)),
            _ => (None, None),
        };
        (self.lasting.as_added).insert(id, AsAdded { file, making });
    }

    /// `key`'s draft was read, and holds `items`: back they are, the first time.
    /// After another daemon ([`Lasting::may_hold_more`]) those that it added are.
    pub(super) fn items_read(
        &mut self,
        key: &DraftKey,
        items: Option<Vec<DraftItemDto>>,
        cx: &mut Context<Self>,
    ) {
        let Some(items) = items.filter(|_| self.lasting.copies.is_some()) else {
            return;
        };
        let before = self.lasting.more.remove(key);
        let now = self.lasting.stored.get(key);
        if now.is_some() && before.is_none() {
            return;
        }
        let known: Vec<_> = before.iter().chain(now).flatten().collect();
        let is_known = |item: &DraftItemDto| known.iter().any(|other| same_thing(item, other));
        let added: Vec<_> = (items.iter().filter(|item| !is_known(item)))
            .cloned()
            .collect();
        self.items_back(key, &added, cx);
        self.lasting.stored.insert(key.clone(), items);
    }

    /// `items` are in the box of `key`'s chat again.
    pub(super) fn items_back(
        &mut self,
        key: &DraftKey,
        items: &[DraftItemDto],
        cx: &mut Context<Self>,
    ) {
        if items.is_empty() {
            return;
        }
        let mut used = OneShot {
            scope: self.scope,
            ..OneShot::default()
        };
        for item in items {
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
        self.hold_stored(key, used, cx);
    }

    /// A stored file as its message shows it again. What may be on a server for
    /// good is not sent again by itself, nor one for another account.
    fn file_back(
        &mut self,
        key: &DraftKey,
        file: &DraftFileDto,
        cx: &mut Context<Self>,
    ) -> Attachment {
        let to = file.destination.as_deref().and_then(destination);
        let account = to.and_then(|to| self.accounts.of(to));
        let elsewhere = account.is_some() && file.account.is_some() && account != file.account;
        let mut stored = file.clone();
        // As earlier versions stored one that no try had failed.
        if to == Some(UploadTo::LibreChat) && stored.error.as_deref() == Some(CUT_SHORT) {
            (stored.failed, stored.error) = (false, None);
        }
        stored.failed |= elsewhere;
        let mut back = self.new_attachment(
            file.name.clone(),
            file.size.max(0) as u64,
            content_type_for(&file.name),
        );
        (back.to, back.added_for) = (to, None);
        let uploaded = on_its_server(&stored);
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
        self.lasting.coming.insert(id, stored);
        if uploaded.is_none() {
            self.parked.push(back.clone());
        }
        self.read_copy(id, key.clone(), name, cx);
        back
    }

    fn read_copy(&mut self, id: u64, key: DraftKey, name: String, cx: &mut Context<Self>) {
        let Some(copies) = &self.lasting.copies else {
            return;
        };
        let copy = (copies.read)(key.clone(), name.clone());
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            let bytes = copy.await;
            let _ = this.update(cx, |s, cx| {
                if bytes != Err(NoCopy::NotNow) {
                    s.copy_read(id, bytes.ok(), cx);
                } else if s.lasting.coming.contains_key(&id) {
                    let uploaded = (s.lasting.coming.get(&id)).and_then(on_its_server);
                    s.lasting.unread.insert(id, (key, name));
                    // One on its server only has no picture for now.
                    if uploaded.is_none() {
                        s.fail(id, "its copy could not be read".into(), true, cx);
                    }
                }
            });
        })
        .detach();
    }

    /// Reads the copy of file `id` again, if it could not be read before.
    pub(super) fn read_copy_again(&mut self, id: u64, cx: &mut Context<Self>) -> bool {
        let Some((key, name)) = self.lasting.unread.remove(&id) else {
            return false;
        };
        let uploaded = (self.lasting.coming.get(&id)).and_then(on_its_server);
        if let Some(file) = self.get(id).filter(|_| uploaded.is_none()) {
            file.state = UploadState::Reading;
        }
        // What was said about it no longer holds.
        cx.emit(ComposerEvent::FileGone { id });
        self.read_copy(id, self.owed.now(&key), name, cx);
        cx.notify();
        true
    }

    /// The daemon is back, or the account's session: what was refused, or not said, is
    /// asked again.
    pub(super) fn ask_copies_again(&mut self, cx: &mut Context<Self>) {
        self.lasting.refused.clear();
        (self.lasting.of).retain(|_, copy| !matches!(copy, FileCopy::None));
        for id in self.lasting.unread.keys().copied().collect::<Vec<_>>() {
            self.read_copy_again(id, cx);
        }
    }

    fn copy_read(&mut self, id: u64, bytes: Option<Vec<u8>>, cx: &mut Context<Self>) {
        let Some(stored) = self.lasting.coming.remove(&id) else {
            return;
        };
        let Some(file) = self.get(id) else {
            return;
        };
        let uploaded = on_its_server(&stored).is_some();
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
