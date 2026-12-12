//! The sidebar's chats: `chats.list` and its paging, the folders' open
//! state and contents, the sync indicator, and sidebar search.
//!
//! * **List.** `chats.list` (and `chats.loadMore`), refetched on
//!   `chats.changed`, after a reconnect or an event gap, and when the
//!   account changes ([`wire`]). Every change the user makes goes through
//!   the daemon (`chats.rename/setPinned/setArchived/delete/move/bulk/
//!   setArchivedVisible`), whose answer is the new list; nothing is patched
//!   locally. Answers that arrive after a newer fetch or change are dropped.
//! * **Folders.** Which folders are open is seeded once per account from
//!   each folder's `expanded` flag (where the account last left it), then
//!   belongs to this window. An open folder's chats come from
//!   `chats.folder`, which reaches past the loaded page.
//! * **Sync.** `sync.get`, then the `sync.status` event.
//! * **Search.** `chats.search`, 200 ms after the last keystroke; re-run
//!   when the list or the sync moves, because the index fills during the
//!   first sync. The previous answer stays up while the next one runs.
//!
//! * **Pinned models.** `models.list` for a new chat, refetched on
//!   `models.changed`: the models pinned in the picker, which the sidebar
//!   lists above the chats (Open WebUI's pinned models).
//!
//! `chats.tree` is here too ([`ChatListStore::tree`]): the chat view's
//! branch overview asks for it.

use std::cell::Cell;
use std::collections::{BTreeSet, HashMap, HashSet};
use std::rc::Rc;
use std::time::Duration;

use conduit_daemon::{RpcError, RpcMethod};
use conduit_protocol::{
    ArchivedVisibility, BulkChatAction, BulkChats, ChatList, ChatRef, ChatSearchHit,
    ChatSearchQuery, ChatSearchResults, ChatShare, ChatSummary, ChatTree, ChatView, CreateFolder,
    Event, FolderRef, FolderSummary, HermesSessionSearch, HermesSessionSearchResults,
    ModelListQuery, ModelSummary, MoveChat, NoParams, RenameChat, RenameFolder, SetChatFlag,
    SharedChatList, ShownChat, SyncState, TagList, events, methods,
};
use gpui_kit::{App, AppContext as _, AsyncApp, Context, EventEmitter, Task, WeakEntity};

use super::Stores;
use super::connection::ConnectionEvent;
use super::rpc::Rpc;
use super::session::Route;
use super::toasts::Retry;
use crate::views::sidebar_model::{
    SidebarSections, build_sidebar, more_archived, with_folder_contents,
};

/// How long sidebar search waits after the last keystroke.
pub const SEARCH_DEBOUNCE: Duration = Duration::from_millis(200);
/// How many hits sidebar search asks for.
pub const SEARCH_LIMIT: i64 = 50;

/// The most Hermes sessions a search lists (the gateway's own default).
pub const HERMES_SEARCH_LIMIT: i64 = 20;

/// What a search shows of the parts that have answered: the account's
/// hits, then the Hermes sessions found, as chats to open
/// (`local:hermes_<session>`). Nothing until the account has answered;
/// with its search failed, the sessions found still show.
fn merged_search(
    account: &Option<Result<ChatSearchResults, RpcError>>,
    hermes: &Option<Result<HermesSessionSearchResults, RpcError>>,
) -> Option<Result<ChatSearchResults, RpcError>> {
    let hits: Vec<ChatSearchHit> = match hermes {
        Some(Ok(found)) if found.offered => hermes_hits(found),
        _ => vec![],
    };
    match account.as_ref()? {
        Ok(results) => {
            let mut results = results.clone();
            results.hits.extend(hits);
            Some(Ok(results))
        }
        Err(_) if !hits.is_empty() => Some(Ok(ChatSearchResults {
            hits,
            complete: false,
        })),
        Err(_) if hermes.is_none() => None,
        Err(e) => Some(Err(e.clone())),
    }
}

/// The Hermes sessions found, as chats to open (`local:hermes_<session>`).
fn hermes_hits(found: &HermesSessionSearchResults) -> Vec<ChatSearchHit> {
    found
        .hits
        .iter()
        .map(|hit| ChatSearchHit {
            chat_id: hit.chat_id.clone(),
            title: hit.title.clone(),
            snippet: hit.snippet.clone(),
            updated_at_ms: hit.updated_at_ms.unwrap_or(0),
            summary: None,
        })
        .collect()
}

/// One history's own part of a search, with Hermes beside the account
/// ([`ChatListStore::side_search`]): each side says what is true of its
/// own search, whatever the other's did.
#[derive(Clone, Debug, PartialEq)]
pub enum SideSearch {
    /// Its part has not answered yet.
    Waiting,
    /// Its part failed (for Hermes: also no search offered).
    Failed,
    /// Its hits; `complete` is false while the account's index is still
    /// being built (Hermes's answer is whole).
    Found {
        hits: Vec<ChatSearchHit>,
        complete: bool,
    },
}

/// A chat's read as the app quits ([`ChatListStore::mark_left_on_quit`]).
pub type QuitRead = futures::future::BoxFuture<'static, Result<(), RpcError>>;

/// A change the user asked for, for the failure notice.
#[derive(Clone, Debug, PartialEq)]
pub enum ChatAction {
    Rename,
    Pin,
    Unpin,
    Archive,
    Unarchive,
    Delete,
    Move,
    Bulk(BulkChatAction),
    ShowArchived,
    LoadMore,
    Share,
    NewFolder,
    RenameFolder,
    DeleteFolder,
    /// Mark as Unread (or read, `false`).
    MarkUnread(bool),
    /// Mark All as Read.
    MarkAllRead,
    GenerateTitle,
    Export,
    /// Tagging a chat, or taking a tag off.
    Tag,
}

#[derive(Clone, Debug, PartialEq)]
pub enum ChatListEvent {
    /// A change failed; say so. `retry` sends it again, when the daemon
    /// says that could work (the toast's "Try Again").
    Failed {
        action: ChatAction,
        error: RpcError,
        retry: Option<Retry>,
    },
    /// A bulk change failed for some of the chats.
    PartlyFailed {
        action: BulkChatAction,
        failed: Vec<String>,
    },
}

/// A page of the list being loaded, or not.
#[derive(Default)]
pub struct Paging {
    pub loading: bool,
    /// The last page request failed.
    pub failed: bool,
    /// The last page added nothing to its section.
    pub stalled: bool,
    task: Option<Task<()>>,
}

impl Paging {
    /// Whether reaching the end of the section asks for its next page:
    /// not while one is out, and not after one failed or added nothing
    /// (only Load More, or a new list, asks again).
    pub fn loads_on_reach(&self) -> bool {
        !self.loading && !self.failed && !self.stalled
    }
}

/// One call for the list out (a change, or a refresh), counted until it
/// ends or its task is let go of: a caller that drops the task (its view
/// closed) leaves no page waiting for an answer that will never be shown.
struct ChangeOut(Rc<Cell<usize>>);

impl ChangeOut {
    fn begin(out: &Rc<Cell<usize>>) -> Self {
        out.set(out.get() + 1);
        Self(out.clone())
    }
}

impl Drop for ChangeOut {
    fn drop(&mut self) {
        self.0.set(self.0.get().saturating_sub(1));
    }
}

/// The chats of `list` a page of its section adds to (`archived`: the
/// archived ones its count counts), by id, in the list's order.
fn listed(list: &ChatList, archived: bool) -> impl Iterator<Item = &str> {
    list.chats
        .iter()
        .filter(move |c| {
            if archived {
                c.archived && !c.pinned
            } else {
                !c.archived
            }
        })
        .map(|c| c.id.as_str())
}

pub struct ChatListStore {
    /// Chats marked unread here while they were open: leaving them, from
    /// any view, keeps the dot until they are shown again
    /// ([`Self::mark_read`]).
    pub marked_unread_here: std::collections::HashSet<String>,
    /// When each of [`Self::marked_unread_here`] was marked, by
    /// [`Self::unread_marks`]: Mark All as Read ends only the marks from
    /// before it was pressed.
    unread_marked_at: HashMap<String, u64>,
    /// Counts the marks of unread made here ([`Self::note_marked_unread_here`]).
    unread_marks: u64,
    /// A Mark All as Read is out for this list: it is not offered again
    /// until it is answered.
    marking_all: bool,
    /// [`Self::note_answered`].
    answered_here: std::collections::HashSet<String>,
    /// Reads on leaving still on their way for chats answered here, by each
    /// read's number: a failed one leaves its chat to read on the next
    /// leave, unless a later read was sent, the chat was marked unread or
    /// another account came in between.
    answered_reads: HashMap<String, u64>,
    reads_sent: u64,
    rpc: Rpc,
    /// `None` until the daemon has answered once (for this account).
    pub list: Option<ChatList>,
    pub load_error: Option<RpcError>,
    /// The list's next page (`chats.loadMore`).
    pub more: Paging,
    /// The archived chats' next page (`chats.loadMoreArchived`).
    pub more_archived: Paging,
    /// Other calls for the list still out (a refresh, `mutate`, `bulk`, a
    /// new folder): a page asked meanwhile would drop the answer they show.
    changes_out: Rc<Cell<usize>>,
    /// Open folders; `None` until seeded from the first list with folders.
    expanded: Option<BTreeSet<String>>,
    /// `chats.folder` answers for the open folders.
    folder_contents: HashMap<String, Vec<ChatSummary>>,
    pub sync: Option<SyncState>,
    query: String,
    /// The last search answer, for [`Self::searched`].
    pub results: Option<ChatSearchResults>,
    pub search_error: Option<RpcError>,
    searched: String,
    pub searching: bool,
    /// The search in progress, part by part as each answers: the
    /// account's chats, and the Hermes connection's sessions.
    search_account: Option<Result<ChatSearchResults, RpcError>>,
    search_hermes: Option<Result<HermesSessionSearchResults, RpcError>>,
    /// The Hermes sessions could not be searched (the account's hits still
    /// show).
    pub hermes_search_failed: bool,
    /// The Hermes connection the shown Hermes hits came from
    /// (`hermes.changed`): another one searches again.
    hermes_connection: Option<String>,
    /// Bumped whenever anything the sidebar draws from changes.
    revision: u64,
    generation: u64,
    /// Bumped by [`Self::reset`] (another account): answers and Try Again
    /// from before it are dropped.
    account: u64,
    search_generation: u64,
    _fetch: Option<Task<()>>,
    _sync: Option<Task<()>>,
    _search: Option<Task<()>>,
    folder_fetches: HashMap<String, Task<()>>,
    /// The models pinned in the picker, in its order.
    pub pinned_models: Vec<ModelSummary>,
    _pinned_models: Option<Task<()>>,
    /// The last pinned-models read failed (what shows is kept): it is read
    /// again when the network comes back.
    pinned_failed: bool,
    /// The generation of the `chats.list` read out, if any: while it is the
    /// current one, a failed list is not asked twice.
    list_out: Option<u64>,
}

impl EventEmitter<ChatListEvent> for ChatListStore {}

impl ChatListStore {
    pub fn new(rpc: Rpc) -> Self {
        Self {
            marked_unread_here: Default::default(),
            unread_marked_at: Default::default(),
            unread_marks: 0,
            marking_all: false,
            answered_here: Default::default(),
            answered_reads: Default::default(),
            reads_sent: 0,
            rpc,
            list: None,
            load_error: None,
            more: Paging::default(),
            more_archived: Paging::default(),
            changes_out: Rc::default(),
            expanded: None,
            folder_contents: HashMap::new(),
            sync: None,
            query: String::new(),
            results: None,
            search_error: None,
            searched: String::new(),
            searching: false,
            search_account: None,
            search_hermes: None,
            hermes_search_failed: false,
            hermes_connection: None,
            revision: 0,
            generation: 0,
            account: 0,
            search_generation: 0,
            _fetch: None,
            _sync: None,
            _search: None,
            folder_fetches: HashMap::new(),
            pinned_models: vec![],
            _pinned_models: None,
            pinned_failed: false,
            list_out: None,
        }
    }

    /// The network came back, or the machine woke: the list and the pinned
    /// models are read once more if their last read failed (and none is
    /// out).
    pub fn read_failed_again(&mut self, cx: &mut Context<Self>) {
        if self.load_error.is_some() && self.list_out != Some(self.generation) {
            self.refresh(cx);
        }
        if self.pinned_failed {
            self.refresh_pinned_models(cx);
        }
    }

    /// `models.list` for a new chat: the pinned ones. An answer from before
    /// another account came in is dropped; a failure keeps what shows.
    pub fn refresh_pinned_models(&mut self, cx: &mut Context<Self>) {
        let call = self.rpc.call::<methods::ModelsList>(&ModelListQuery {
            chat_id: None,
            temporary: false,
        });
        let account = self.account;
        self.pinned_failed = false;
        self._pinned_models = Some(cx.spawn(
            async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
                let result = call.await;
                this.update(cx, |s, cx| {
                    if s.account != account {
                        return;
                    }
                    match result {
                        Ok(list) => {
                            let pinned = pinned_in_picker_order(list);
                            if pinned != s.pinned_models {
                                s.pinned_models = pinned;
                                s.changed(cx);
                            }
                        }
                        Err(e) => {
                            log::warn!("models.list (pinned): {e}");
                            s.pinned_failed = true;
                        }
                    }
                })
                .ok();
            },
        ));
    }

    /// Changes with each [`Self::reset`]: the list now is another one.
    pub fn account(&self) -> u64 {
        self.account
    }

    /// Changes whenever anything the sidebar draws from changes.
    pub fn revision(&self) -> u64 {
        self.revision
    }

    fn changed(&mut self, cx: &mut Context<Self>) {
        self.revision += 1;
        cx.notify();
    }

    /// Forgets everything: another account (or none) is in use.
    pub fn reset(&mut self, cx: &mut Context<Self>) {
        self.account += 1;
        self.answered_here.clear();
        self.answered_reads.clear();
        self.marked_unread_here.clear();
        self.unread_marked_at.clear();
        self.marking_all = false;
        self._sync = None;
        self.generation += 1;
        self.search_generation += 1;
        self.list = None;
        self.load_error = None;
        self.more = Paging::default();
        self.more_archived = Paging::default();
        // A count of its own: a change still out from the account before
        // holds none of this one's pages back.
        self.changes_out = Rc::default();
        self.expanded = None;
        self.folder_contents.clear();
        self.folder_fetches.clear();
        self.sync = None;
        self.query.clear();
        self.results = None;
        self.search_error = None;
        self.searched.clear();
        self.searching = false;
        self._fetch = None;
        self._search = None;
        self.pinned_models.clear();
        self._pinned_models = None;
        self.pinned_failed = false;
        self.list_out = None;
        self.changed(cx);
    }

    /// Refetches the list (and the open folders' contents).
    pub fn refresh(&mut self, cx: &mut Context<Self>) {
        self.generation += 1;
        let generation = self.generation;
        let call = self.rpc.call::<methods::ChatsList>(&NoParams);
        // No page starts under it: a page would drop this answer, and one
        // that then failed would leave the list as it was before both.
        let out = ChangeOut::begin(&self.changes_out);
        self.list_out = Some(generation);
        self._fetch = Some(
            cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
                let result = call.await;
                this.update(cx, |s, cx| {
                    // Shown or not, its end is told: a row this held back
                    // gets to ask.
                    drop(out);
                    cx.notify();
                    if s.generation != generation {
                        return;
                    }
                    s.list_out = None;
                    match result {
                        Ok(list) => s.adopt(list, cx),
                        Err(e) => {
                            log::warn!("chats.list: {e}");
                            s.load_error = Some(e);
                            s.changed(cx);
                        }
                    }
                })
                .ok();
            }),
        );
    }

    /// `sync.get`.
    pub fn refresh_sync(&mut self, cx: &mut Context<Self>) {
        let call = self.rpc.call::<methods::SyncGet>(&NoParams);
        let account = self.account;
        self._sync =
            Some(cx.spawn(
                async move |this: WeakEntity<Self>, cx: &mut AsyncApp| match call.await {
                    Ok(state) => {
                        this.update(cx, |s, cx| {
                            if s.account == account {
                                s.on_sync_status(state, cx)
                            }
                        })
                        .ok();
                    }
                    Err(e) => log::debug!("sync.get: {e}"),
                },
            ));
    }

    /// `sync.status`.
    pub fn on_sync_status(&mut self, state: SyncState, cx: &mut Context<Self>) {
        if self.sync.as_ref() == Some(&state) {
            return;
        }
        let index_moved = self.sync.as_ref().is_none_or(|old| {
            old.running != state.running || old.ever_completed != state.ever_completed
        });
        self.sync = Some(state);
        // The index fills during a sync: a search typed meanwhile looks again.
        if index_moved {
            self.search_again(cx);
        }
        self.changed(cx);
    }

    /// `chats.changed`: the list, the open folders and the search.
    pub fn on_chats_changed(&mut self, cx: &mut Context<Self>) {
        self.refresh(cx);
        self.search_again(cx);
    }

    fn adopt(&mut self, list: ChatList, cx: &mut Context<Self>) {
        self.load_error = None;
        // A row's wait ends only when its own chats change: the list coming
        // back the same (the other row's page, a refresh) leaves it waiting.
        for archived in [false, true] {
            let same = self
                .list
                .as_ref()
                .is_some_and(|old| listed(old, archived).eq(listed(&list, archived)));
            if !same {
                self.paging(archived).stalled = false;
            }
        }
        if self.expanded.is_none() && !list.folders.is_empty() {
            self.expanded = Some(
                list.folders
                    .iter()
                    .filter(|f| f.expanded)
                    .map(|f| f.id.clone())
                    .collect(),
            );
        }
        // Contents for the open folders that still exist; drop the rest.
        let open: Vec<String> = self
            .expanded
            .iter()
            .flatten()
            .filter(|id| list.folders.iter().any(|f| &f.id == *id))
            .cloned()
            .collect();
        self.folder_contents.retain(|id, _| open.contains(id));
        self.list = Some(list);
        for id in open {
            self.fetch_folder(id, cx);
        }
        self.changed(cx);
    }

    /// `chats.loadMore`: the next page, appended.
    pub fn load_more(&mut self, cx: &mut Context<Self>) {
        self.load_page::<methods::ChatsLoadMore>(false, cx);
    }

    /// `chats.loadMoreArchived`: the next page of archived chats, while
    /// the open section has more ([`more_archived`]).
    pub fn load_more_archived(&mut self, cx: &mut Context<Self>) {
        self.load_page::<methods::ChatsLoadMoreArchived>(true, cx);
    }

    fn paging(&mut self, archived: bool) -> &mut Paging {
        if archived {
            &mut self.more_archived
        } else {
            &mut self.more
        }
    }

    /// The next page of the list (`archived`: of its archived chats), one
    /// at a time for both rows, while there is more and no other call for
    /// the list is out.
    fn load_page<M>(&mut self, archived: bool, cx: &mut Context<Self>)
    where
        M: RpcMethod<Params = NoParams, Result = ChatList> + 'static,
    {
        let Some(list) = self.list.as_ref() else {
            return;
        };
        let more = if archived {
            list.archived_visible && more_archived(list)
        } else {
            list.has_more
        };
        // One page at a time, for both rows: a second would drop the first.
        if !more || self.changes_out.get() > 0 || self.more.loading || self.more_archived.loading {
            return;
        }
        let paging = self.paging(archived);
        paging.loading = true;
        paging.failed = false;
        paging.stalled = false;
        self.generation += 1;
        let generation = self.generation;
        let call = self.rpc.call::<M>(&NoParams);
        self.paging(archived).task = Some(cx.spawn(
            async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
                let result = call.await;
                this.update(cx, |s, cx| {
                    s.paging(archived).loading = false;
                    // Another list since: this page says nothing.
                    if s.generation != generation {
                        s.changed(cx);
                        return;
                    }
                    match result {
                        Ok(list) => {
                            let before: std::collections::HashSet<&str> =
                                s.list.iter().flat_map(|l| listed(l, archived)).collect();
                            let added = listed(&list, archived).any(|id| !before.contains(id));
                            s.adopt(list, cx);
                            // A page that added nothing waits for the user,
                            // as a failed one does, rather than asking again.
                            s.paging(archived).stalled = !added;
                        }
                        Err(error) => {
                            s.paging(archived).failed = true;
                            cx.emit(ChatListEvent::Failed {
                                action: ChatAction::LoadMore,
                                error,
                                retry: None,
                            });
                            s.changed(cx);
                        }
                    }
                })
                .ok();
            },
        ));
        cx.notify();
    }

    // Folders.

    pub fn is_expanded(&self, folder_id: &str) -> bool {
        self.expanded
            .as_ref()
            .is_some_and(|e| e.contains(folder_id))
    }

    pub fn expanded(&self) -> BTreeSet<String> {
        self.expanded.clone().unwrap_or_default()
    }

    pub fn toggle_folder(&mut self, folder_id: &str, cx: &mut Context<Self>) {
        let expanded = self.expanded.get_or_insert_with(BTreeSet::new);
        if expanded.remove(folder_id) {
            self.folder_contents.remove(folder_id);
            self.folder_fetches.remove(folder_id);
        } else {
            expanded.insert(folder_id.to_string());
            self.fetch_folder(folder_id.to_string(), cx);
        }
        self.changed(cx);
    }

    /// Opens every folder in `ids`, leaving the rest as they are.
    pub fn reveal_folders(&mut self, ids: &[String], cx: &mut Context<Self>) {
        let expanded = self.expanded.get_or_insert_with(BTreeSet::new);
        let new: Vec<String> = ids
            .iter()
            .filter(|id| !expanded.contains(*id))
            .cloned()
            .collect();
        if new.is_empty() {
            return;
        }
        expanded.extend(new.iter().cloned());
        for id in new {
            self.fetch_folder(id, cx);
        }
        self.changed(cx);
    }

    fn fetch_folder(&mut self, folder_id: String, cx: &mut Context<Self>) {
        let call = self.rpc.call::<methods::ChatsFolder>(&FolderRef {
            folder_id: folder_id.clone(),
        });
        let generation = self.generation;
        let key = folder_id.clone();
        let task = cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            let result = call.await;
            this.update(cx, |s, cx| {
                s.folder_fetches.remove(&folder_id);
                // Another account, or the folder was closed meanwhile.
                if s.generation < generation || !s.is_expanded(&folder_id) {
                    return;
                }
                match result {
                    Ok(contents) => {
                        s.folder_contents.insert(folder_id, contents.chats);
                        s.changed(cx);
                    }
                    Err(e) => {
                        log::debug!("chats.folder {folder_id}: {e}");
                        // An earlier "no chats" may no longer hold; its
                        // chats, if it had some, stay readable.
                        if s.folder_contents.get(&folder_id).is_some_and(Vec::is_empty) {
                            s.folder_contents.remove(&folder_id);
                            s.changed(cx);
                        }
                    }
                }
            })
            .ok();
        });
        self.folder_fetches.insert(key, task);
    }

    /// Whether `chats.folder` has answered for the open folder `folder_id`.
    pub fn has_folder_contents(&self, folder_id: &str) -> bool {
        self.folder_contents.contains_key(folder_id)
    }

    /// `chats.folder`'s answers for the open folders, as they came.
    pub fn folder_contents(&self) -> &HashMap<String, Vec<ChatSummary>> {
        &self.folder_contents
    }

    /// The list with the open folders' contents merged in.
    pub fn merged(&self) -> Option<ChatList> {
        self.list
            .as_ref()
            .map(|l| with_folder_contents(l, &self.folder_contents))
    }

    /// The search's part for one history (`hermes`: Hermes's sessions,
    /// else the account's chats), as that part answered.
    pub fn side_search(&self, hermes: bool) -> SideSearch {
        if hermes {
            match &self.search_hermes {
                None => SideSearch::Waiting,
                Some(Ok(found)) if found.offered => SideSearch::Found {
                    hits: hermes_hits(found),
                    complete: true,
                },
                Some(_) => SideSearch::Failed,
            }
        } else {
            match &self.search_account {
                None => SideSearch::Waiting,
                Some(Ok(results)) => SideSearch::Found {
                    hits: results.hits.clone(),
                    complete: results.complete,
                },
                Some(Err(_)) => SideSearch::Failed,
            }
        }
    }

    /// Every chat the list's rows are drawn from, as [`Self::merged`] puts
    /// them together (the page, what open folders hold beyond it; archived
    /// chats while they show), without copying the list: what the rows
    /// mark, read where nothing is drawn (the history switcher's dot).
    pub fn row_chats(&self) -> impl Iterator<Item = &ChatSummary> {
        let list = self.list.as_ref();
        let archived = list.is_some_and(|l| l.archived_visible);
        // The page's copy of a chat wins over an open folder's, as in
        // [`with_folder_contents`]: the folder adds the chats past the page.
        let on_page: std::collections::HashSet<&str> = list
            .iter()
            .flat_map(|l| l.chats.iter().map(|c| c.id.as_str()))
            .collect();
        list.into_iter()
            .flat_map(|l| l.chats.iter())
            .chain(
                self.folder_contents
                    .iter()
                    .flat_map(move |(folder, chats)| {
                        let on_page = on_page.clone();
                        chats.iter().filter(move |c| {
                            !c.archived
                                && !c.pinned
                                && c.folder_id.as_deref() == Some(folder.as_str())
                                && !on_page.contains(c.id.as_str())
                        })
                    }),
            )
            // A pinned chat is listed whatever the page and drawn under
            // Pinned, archived or not ([`build_sidebar`]).
            .filter(move |c| archived || !c.archived || c.pinned)
    }

    /// The list sorted into sections, as of `now`.
    pub fn sections<Tz: chrono::TimeZone>(
        &self,
        now: chrono::DateTime<Tz>,
    ) -> Option<SidebarSections> {
        self.merged().map(|l| build_sidebar(&l, &now))
    }

    /// A chat the list (or an open folder) holds.
    pub fn find(&self, chat_id: &str) -> Option<&ChatSummary> {
        self.list
            .iter()
            .flat_map(|l| l.chats.iter())
            .chain(self.folder_contents.values().flatten())
            .find(|c| c.id == chat_id)
    }

    /// The most recently touched chats, newest first, archived ones left
    /// out (the palette's recent list).
    pub fn recent(&self, n: usize) -> Vec<ChatSummary> {
        let mut chats: Vec<ChatSummary> = self
            .list
            .iter()
            .flat_map(|l| l.chats.iter())
            .filter(|c| !c.archived)
            .cloned()
            .collect();
        chats.sort_by_key(|c| std::cmp::Reverse(c.updated_at_ms));
        chats.truncate(n);
        chats
    }

    // Search.

    pub fn query(&self) -> &str {
        &self.query
    }

    /// Sets the query and the query answered, without searching.
    #[cfg(test)]
    pub fn set_query_for_test(&mut self, searched: &str, query: &str) {
        self.searched = searched.into();
        self.query = query.into();
    }

    /// The query whose answer [`Self::results`] holds.
    pub fn searched(&self) -> &str {
        &self.searched
    }

    /// Whether the sidebar shows search results rather than the list.
    pub fn is_searching(&self) -> bool {
        !self.query.trim().is_empty()
    }

    /// Sets the search text; searches [`SEARCH_DEBOUNCE`] after the last
    /// change. An empty query shows the list again at once.
    pub fn set_query(&mut self, query: impl Into<String>, cx: &mut Context<Self>) {
        let query = query.into();
        if query == self.query {
            return;
        }
        self.query = query;
        self.search_generation += 1;
        let trimmed = self.query.trim().to_string();
        if trimmed.is_empty() {
            self._search = None;
            self.results = None;
            self.search_error = None;
            self.hermes_search_failed = false;
            self.searched.clear();
            self.searching = false;
        } else {
            self.searching = true;
            self._search = Some(self.spawn_search(trimmed, Some(SEARCH_DEBOUNCE), cx));
        }
        self.changed(cx);
    }

    fn search_again(&mut self, cx: &mut Context<Self>) {
        let trimmed = self.query.trim().to_string();
        if trimmed.is_empty() {
            return;
        }
        // Out again: "No results" waits for its answer.
        self.searching = true;
        self.search_generation += 1;
        self._search = Some(self.spawn_search(trimmed, None, cx));
    }

    /// `hermes.changed`: another Hermes connection in use searches again,
    /// so no hit names the last one's session.
    pub fn on_hermes_changed(&mut self, connection: Option<String>, cx: &mut Context<Self>) {
        if connection != self.hermes_connection {
            self.hermes_connection = connection;
            if let Some(results) = &mut self.results {
                results
                    .hits
                    .retain(|hit| !crate::stores::areas::is_hermes_chat(&hit.chat_id));
            }
        }
        // Any change of the sessions (a title, a rename) shows in a search
        // that is up.
        self.search_again(cx);
        self.changed(cx);
    }

    fn spawn_search(
        &mut self,
        query: String,
        delay: Option<Duration>,
        cx: &mut Context<Self>,
    ) -> Task<()> {
        let generation = self.search_generation;
        self.search_account = None;
        self.search_hermes = None;
        let rpc = self.rpc.clone();
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            if let Some(delay) = delay {
                cx.background_executor().timer(delay).await;
            }
            // The Hermes connection's sessions in the same list: asked at
            // once, under the same pause, and shown after the account's own
            // hits; each part shows as it answers, so a slow gateway holds
            // nothing back.
            let chats = rpc.call::<methods::ChatsSearch>(&ChatSearchQuery {
                query: query.clone(),
                limit: SEARCH_LIMIT,
            });
            let hermes = rpc.call::<methods::HermesSessionsSearch>(&HermesSessionSearch {
                query: query.clone(),
                limit: HERMES_SEARCH_LIMIT,
                match_titles: false,
            });
            let account = {
                let (this, query) = (this.clone(), query.clone());
                cx.spawn(async move |cx: &mut AsyncApp| {
                    let result = chats.await;
                    this.update(cx, |s, cx| {
                        s.search_part(generation, &query, Some(result), None, cx)
                    })
                    .ok();
                })
            };
            let sessions = cx.spawn(async move |cx: &mut AsyncApp| {
                let result = hermes.await;
                this.update(cx, |s, cx| {
                    s.search_part(generation, &query, None, Some(result), cx)
                })
                .ok();
            });
            account.await;
            sessions.await;
        })
    }

    /// One part of search `generation` answered: what the sidebar shows is
    /// what has answered so far.
    fn search_part(
        &mut self,
        generation: u64,
        query: &str,
        account: Option<Result<ChatSearchResults, RpcError>>,
        hermes: Option<Result<HermesSessionSearchResults, RpcError>>,
        cx: &mut Context<Self>,
    ) {
        if self.search_generation != generation {
            return;
        }
        if let Some(account) = account {
            if let Err(e) = &account {
                log::warn!("chats.search: {e}");
            }
            self.search_account = Some(account);
        }
        if let Some(hermes) = hermes {
            if let Err(e) = &hermes {
                log::warn!("hermes.sessions.search: {e}");
            }
            self.search_hermes = Some(hermes);
        }
        self.searching = self.search_account.is_none() || self.search_hermes.is_none();
        self.hermes_search_failed = matches!(self.search_hermes, Some(Err(_)));
        match merged_search(&self.search_account, &self.search_hermes) {
            Some(Ok(results)) => {
                self.results = Some(results);
                self.search_error = None;
                self.searched = query.to_string();
            }
            Some(Err(e)) => self.search_error = Some(e),
            None => {}
        }
        self.changed(cx);
    }

    // Changes.

    fn mutate<M>(
        &mut self,
        params: &M::Params,
        action: ChatAction,
        cx: &mut Context<Self>,
    ) -> Task<Result<(), RpcError>>
    where
        M: RpcMethod<Result = ChatList> + 'static,
        M::Params: Clone + 'static,
    {
        let call = self.rpc.call::<M>(params);
        let again = params.clone();
        let account = self.account;
        self.generation += 1;
        let generation = self.generation;
        let out = ChangeOut::begin(&self.changes_out);
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            let result = call.await;
            this.update(cx, |s, cx| {
                drop(out);
                cx.notify();
                match &result {
                    // Another account since: nothing of this one's to show.
                    _ if s.account != account => {}
                    Ok(list) if s.generation == generation => s.adopt(list.clone(), cx),
                    Ok(_) => {}
                    Err(error) => {
                        log::warn!("{}: {error}", M::NAME);
                        // The same request again, if it could go through now,
                        // and only for the account it was made in.
                        let retry = error.retryable.then(|| {
                            let store = cx.weak_entity();
                            let action = action.clone();
                            Retry::new(move |cx: &mut App| {
                                let _ = store.update(cx, |s, cx| {
                                    if s.account == account {
                                        s.mutate::<M>(&again, action.clone(), cx).detach()
                                    }
                                });
                            })
                        });
                        cx.emit(ChatListEvent::Failed {
                            action,
                            error: error.clone(),
                            retry,
                        });
                        // Whatever happened, show what the daemon has now.
                        s.refresh(cx);
                    }
                }
            })
            .ok();
            result.map(|_| ())
        })
    }

    pub fn rename(
        &mut self,
        id: &str,
        title: &str,
        cx: &mut Context<Self>,
    ) -> Task<Result<(), RpcError>> {
        self.mutate::<methods::ChatsRename>(
            &RenameChat {
                id: id.into(),
                title: title.trim().into(),
            },
            ChatAction::Rename,
            cx,
        )
    }

    pub fn set_pinned(
        &mut self,
        id: &str,
        pinned: bool,
        cx: &mut Context<Self>,
    ) -> Task<Result<(), RpcError>> {
        self.mutate::<methods::ChatsSetPinned>(
            &SetChatFlag {
                id: id.into(),
                value: pinned,
            },
            if pinned {
                ChatAction::Pin
            } else {
                ChatAction::Unpin
            },
            cx,
        )
    }

    pub fn set_archived(
        &mut self,
        id: &str,
        archived: bool,
        cx: &mut Context<Self>,
    ) -> Task<Result<(), RpcError>> {
        self.mutate::<methods::ChatsSetArchived>(
            &SetChatFlag {
                id: id.into(),
                value: archived,
            },
            if archived {
                ChatAction::Archive
            } else {
                ChatAction::Unarchive
            },
            cx,
        )
    }

    pub fn delete(&mut self, id: &str, cx: &mut Context<Self>) -> Task<Result<(), RpcError>> {
        self.mutate::<methods::ChatsDelete>(&ChatRef { id: id.into() }, ChatAction::Delete, cx)
    }

    /// Files `id` in `folder_id`, or takes it out of any folder (`None`).
    pub fn move_to(
        &mut self,
        id: &str,
        folder_id: Option<&str>,
        cx: &mut Context<Self>,
    ) -> Task<Result<(), RpcError>> {
        self.mutate::<methods::ChatsMove>(
            &MoveChat {
                chat_id: id.into(),
                folder_id: folder_id.map(Into::into),
            },
            ChatAction::Move,
            cx,
        )
    }

    pub fn set_archived_visible(
        &mut self,
        visible: bool,
        cx: &mut Context<Self>,
    ) -> Task<Result<(), RpcError>> {
        self.mutate::<methods::ChatsSetArchivedVisible>(
            &ArchivedVisibility { visible },
            ChatAction::ShowArchived,
            cx,
        )
    }

    /// `chats.bulk`; resolves with the ids it failed for.
    pub fn bulk(
        &mut self,
        ids: Vec<String>,
        action: BulkChatAction,
        folder_id: Option<String>,
        cx: &mut Context<Self>,
    ) -> Task<Result<Vec<String>, RpcError>> {
        let call = self.rpc.call::<methods::ChatsBulk>(&BulkChats {
            chat_ids: ids,
            action,
            folder_id,
        });
        let account = self.account;
        self.generation += 1;
        let generation = self.generation;
        let out = ChangeOut::begin(&self.changes_out);
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            let result = call.await;
            this.update(cx, |s, cx| {
                drop(out);
                cx.notify();
                match &result {
                    // Another account since: nothing of this one's to show.
                    _ if s.account != account => {}
                    Ok(done) => {
                        if s.generation == generation {
                            s.adopt(done.list.clone(), cx);
                        }
                        if !done.failed.is_empty() {
                            cx.emit(ChatListEvent::PartlyFailed {
                                action,
                                failed: done.failed.clone(),
                            });
                        }
                    }
                    Err(error) => {
                        cx.emit(ChatListEvent::Failed {
                            action: ChatAction::Bulk(action),
                            error: error.clone(),
                            retry: None,
                        });
                        s.refresh(cx);
                    }
                }
            })
            .ok();
            result.map(|r| r.failed)
        })
    }

    // Folders.

    /// A folder of the list, by id.
    pub fn folder(&self, folder_id: &str) -> Option<&FolderSummary> {
        self.list
            .iter()
            .flat_map(|l| l.folders.iter())
            .find(|f| f.id == folder_id)
    }

    /// Whether the account can make folders (an Open WebUI server with the
    /// feature on).
    pub fn folders_enabled(&self) -> bool {
        self.list.as_ref().is_some_and(|l| l.folders_enabled)
    }

    /// `folders.create`: `name` at the top level, or in `parent_id` (which
    /// opens, so the new folder shows). Resolves with the folder made.
    pub fn create_folder(
        &mut self,
        name: &str,
        parent_id: Option<&str>,
        cx: &mut Context<Self>,
    ) -> Task<Result<FolderSummary, RpcError>> {
        let call = self.rpc.call::<methods::FoldersCreate>(&CreateFolder {
            name: name.trim().into(),
            parent_id: parent_id.map(Into::into),
        });
        if let Some(parent) = parent_id {
            self.reveal_folders(&[parent.to_string()], cx);
        }
        let account = self.account;
        self.generation += 1;
        let generation = self.generation;
        let out = ChangeOut::begin(&self.changes_out);
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            let result = call.await;
            this.update(cx, |s, cx| {
                drop(out);
                cx.notify();
                match &result {
                    // Another account since: nothing of this one's to show.
                    _ if s.account != account => {}
                    Ok(made) if s.generation == generation => s.adopt(made.list.clone(), cx),
                    Ok(_) => {}
                    Err(error) => {
                        log::warn!("folders.create: {error}");
                        cx.emit(ChatListEvent::Failed {
                            action: ChatAction::NewFolder,
                            error: error.clone(),
                            retry: None,
                        });
                        s.refresh(cx);
                    }
                }
            })
            .ok();
            result.map(|made| made.folder)
        })
    }

    /// `folders.rename`.
    pub fn rename_folder(
        &mut self,
        folder_id: &str,
        name: &str,
        cx: &mut Context<Self>,
    ) -> Task<Result<(), RpcError>> {
        self.mutate::<methods::FoldersRename>(
            &RenameFolder {
                id: folder_id.into(),
                name: name.trim().into(),
            },
            ChatAction::RenameFolder,
            cx,
        )
    }

    /// `folders.delete`: the folder and its subfolders; their chats stay,
    /// out of any folder.
    pub fn delete_folder(
        &mut self,
        folder_id: &str,
        cx: &mut Context<Self>,
    ) -> Task<Result<(), RpcError>> {
        let was_open = self
            .expanded
            .as_mut()
            .is_some_and(|expanded| expanded.remove(folder_id));
        let task = self.mutate::<methods::FoldersDelete>(
            &FolderRef {
                folder_id: folder_id.into(),
            },
            ChatAction::DeleteFolder,
            cx,
        );
        // A refused delete leaves the folder open as it was, in the account
        // it was deleted in.
        let folder = folder_id.to_string();
        let account = self.account;
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            let result = task.await;
            if result.is_err() && was_open {
                let _ = this.update(cx, |s, cx| {
                    if s.account != account {
                        return;
                    }
                    if let Some(expanded) = s.expanded.as_mut() {
                        expanded.insert(folder);
                    }
                    s.changed(cx);
                });
            }
            result
        })
    }

    /// `chats.share`: makes or updates the link (`publish`), or reads it,
    /// and sets who may open it when `audience` is given. A publish after a
    /// read the server did not confirm sends that read's share id
    /// (`unconfirmed_share_id`). Share Chat says why one failed, in place.
    pub fn share(
        &mut self,
        id: &str,
        publish: bool,
        audience: Option<conduit_protocol::ShareAudience>,
        unconfirmed_share_id: Option<String>,
        cx: &mut Context<Self>,
    ) -> Task<Result<ChatShare, RpcError>> {
        let call = self
            .rpc
            .call::<methods::ChatsShare>(&conduit_protocol::ShareChat {
                id: id.into(),
                publish,
                audience,
                unconfirmed_share_id,
            });
        cx.spawn(async move |_, _| call.await)
    }

    /// `id`'s answer is running in a window. The list holds its dot back
    /// while it answers, so until it is read, leaving it reads it whatever
    /// the list shows.
    pub fn note_answered(&mut self, id: &str) {
        if !self.answered_here.contains(id) {
            self.answered_here.insert(id.into());
        }
    }

    /// Leaving a chat reads it (what arrived while it was open), when it
    /// may not be read already ([`Self::reads_on_leaving`]). Nobody asked
    /// for this read: the dot goes at once, and a failure shows nothing but
    /// asks for the list again, which brings back what the daemon holds; a
    /// chat answered here stays to read on the next leave.
    pub fn mark_left(&mut self, id: &str, cx: &mut Context<Self>) {
        let answered = self.answered_here.contains(id);
        if !self.reads_on_leaving(id) {
            return;
        }
        if let Some(list) = &mut self.list
            && let Some(chat) = list.chats.iter_mut().find(|c| c.id == id)
            && chat.unread
        {
            chat.unread = false;
            self.changed(cx);
        }
        self.reads_sent += 1;
        let read = self.reads_sent;
        if answered {
            self.answered_reads.insert(id.into(), read);
        } else {
            self.answered_reads.remove(id);
        }
        let call = self.read_call(id);
        let id = id.to_string();
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            let result = call.await;
            this.update(cx, |s, cx| {
                let ours = s.answered_reads.get(&id) == Some(&read);
                if ours {
                    s.answered_reads.remove(&id);
                }
                if let Err(error) = result {
                    log::warn!("a chat left could not be read: {error}");
                    if ours {
                        s.answered_here.insert(id);
                    }
                    s.refresh(cx);
                }
            })
            .ok();
        })
        .detach();
    }

    /// [`Self::mark_left`] as the app quits: the daemon's answer, which the
    /// quit waits for before it stops the daemon.
    pub fn mark_left_on_quit(&mut self, id: &str) -> Option<QuitRead> {
        self.reads_on_leaving(id).then(|| self.read_call(id))
    }

    /// Whether leaving `id` reads it: listed with a dot, not listed yet
    /// (just made, or older and opened from search), or answered in a
    /// window since it was last read. Never one marked unread here, nor a
    /// chat kept only on this device's daemon (`local:`), which has no read
    /// state.
    fn reads_on_leaving(&mut self, id: &str) -> bool {
        let answered = self.answered_here.remove(id);
        if self.marked_unread_here.contains(id) || id.starts_with("local:") {
            return false;
        }
        answered || self.find(id).is_none_or(|c| c.unread)
    }

    fn read_call(&self, id: &str) -> QuitRead {
        let call = self
            .rpc
            .call::<methods::ChatsMarkUnread>(&conduit_protocol::MarkUnread {
                chat_id: id.into(),
                unread: false,
                explicit: false,
            });
        Box::pin(async move { call.await.map(|_| ()) })
    }

    /// `chats.unshare`: deletes the chat's link; a failure is said as the
    /// list's other changes are (`report`), or by the caller.
    pub fn unshare(
        &mut self,
        id: &str,
        report: bool,
        cx: &mut Context<Self>,
    ) -> Task<Result<ChatShare, RpcError>> {
        let call = self
            .rpc
            .call::<methods::ChatsUnshare>(&ChatRef { id: id.into() });
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            let result = call.await;
            if report && let Err(error) = &result {
                this.update(cx, |_, cx| {
                    cx.emit(ChatListEvent::Failed {
                        action: ChatAction::Share,
                        error: error.clone(),
                        retry: None,
                    })
                })
                .ok();
            }
            result
        })
    }

    /// The user's Mark as Unread (a dot in the sidebar), or Mark as Read
    /// (`unread` false), which also ends a hold on the chat for the server's
    /// text not stored yet: the reads made on opening or leaving a chat
    /// leave that hold.
    /// Chat `id` was marked unread while it shows here: it keeps its dot
    /// until it is read here again.
    pub fn note_marked_unread_here(&mut self, id: &str) {
        self.unread_marks += 1;
        self.marked_unread_here.insert(id.to_string());
        self.unread_marked_at
            .insert(id.to_string(), self.unread_marks);
    }

    /// Whether Mark All as Read is offered: the account can
    /// (`ChatList::mark_all_read`), a row it reads is unread
    /// ([`Self::read_by_mark_all`]), and none is out. `reads_on_device`:
    /// no account is in charge, so it reads the chats kept on this device.
    pub fn offers_mark_all_read(&self, reads_on_device: bool) -> bool {
        !self.marking_all
            && self.list.as_ref().is_some_and(|l| l.mark_all_read)
            && self
                .row_chats()
                .any(|c| c.unread && Self::read_by_mark_all(c, reads_on_device))
    }

    /// Chat `id` as the account's search last found it, when the hit
    /// carried the chat's summary.
    fn searched_summary(&self, id: &str) -> Option<&ChatSummary> {
        self.search_account
            .as_ref()?
            .as_ref()
            .ok()?
            .hits
            .iter()
            .find(|h| h.chat_id == id)?
            .summary
            .as_ref()
    }

    /// Whether Mark All as Read reads `chat`: the account's own and not
    /// archived, as Open WebUI's own command reads; a chat kept on this
    /// device only while no account is in charge (`reads_on_device`), the
    /// command then reading that store alone.
    fn read_by_mark_all(chat: &ChatSummary, reads_on_device: bool) -> bool {
        !chat.archived && !chat.read_only && (reads_on_device || !chat.on_device)
    }

    /// Mark All as Read (`chats.markAllRead`), for this list only: the list
    /// it answers with is shown, and the marks of unread made here before
    /// it was pressed end (one made since stays). Answered after another
    /// account came into use, it changes nothing here. A refused one says
    /// so as the list's other changes do; its Try Again is the same command
    /// again, clean-up and all.
    pub fn mark_all_read(&mut self, reads_on_device: bool, cx: &mut Context<Self>) {
        if self.marking_all {
            return;
        }
        self.marking_all = true;
        let (account, pressed) = (self.account, self.unread_marks);
        let call = self.rpc.call::<methods::ChatsMarkAllRead>(&NoParams);
        self.generation += 1;
        let generation = self.generation;
        let out = ChangeOut::begin(&self.changes_out);
        cx.notify();
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            let result = call.await;
            let _ = this.update(cx, |s, cx| {
                drop(out);
                // Another account since: nothing of this one's to show.
                if s.account != account {
                    return;
                }
                s.marking_all = false;
                match result {
                    Ok(list) => {
                        // A mark ends only for a chat known to be one the
                        // command read (the account's own, not archived):
                        // by the answered list, the copy here, or a search
                        // hit. One whose state isn't known keeps its mark.
                        let read: HashSet<String> = s
                            .marked_unread_here
                            .iter()
                            .filter(|id| {
                                list.chats
                                    .iter()
                                    .find(|c| &c.id == *id)
                                    .or_else(|| s.find(id))
                                    .or_else(|| s.searched_summary(id))
                                    .is_some_and(|c| Self::read_by_mark_all(c, reads_on_device))
                            })
                            .cloned()
                            .collect();
                        if s.generation == generation {
                            s.adopt(list, cx);
                        }
                        s.end_unread_marks_before(pressed, &read);
                    }
                    Err(error) => {
                        log::warn!("{}: {error}", methods::ChatsMarkAllRead::NAME);
                        let retry = error.retryable.then(|| {
                            let store = cx.weak_entity();
                            Retry::new(move |cx: &mut App| {
                                let _ = store.update(cx, |s, cx| {
                                    if s.account == account {
                                        s.mark_all_read(reads_on_device, cx);
                                    }
                                });
                            })
                        });
                        cx.emit(ChatListEvent::Failed {
                            action: ChatAction::MarkAllRead,
                            error,
                            retry,
                        });
                    }
                }
                cx.notify();
            });
        })
        .detach();
    }

    /// Ends the marks of unread made here up to `pressed`
    /// ([`Self::unread_marks`]; a mark with no count is older than any) of
    /// the chats in `read`, the ones the command read.
    fn end_unread_marks_before(&mut self, pressed: u64, read: &HashSet<String>) {
        let marked_at = &self.unread_marked_at;
        self.marked_unread_here
            .retain(|id| !read.contains(id) || marked_at.get(id).is_some_and(|at| *at > pressed));
        let kept = &self.marked_unread_here;
        self.unread_marked_at.retain(|id, _| kept.contains(id));
    }

    pub fn mark_unread(
        &mut self,
        id: &str,
        unread: bool,
        cx: &mut Context<Self>,
    ) -> Task<Result<(), RpcError>> {
        self.set_unread(id, unread, !unread, cx)
    }

    fn set_unread(
        &mut self,
        id: &str,
        unread: bool,
        explicit: bool,
        cx: &mut Context<Self>,
    ) -> Task<Result<(), RpcError>> {
        self.answered_reads.remove(id);
        // The dot follows at once; the list the daemon answers with confirms.
        if let Some(list) = &mut self.list
            && let Some(chat) = list.chats.iter_mut().find(|c| c.id == id)
            && chat.unread != unread
        {
            chat.unread = unread;
            self.changed(cx);
        }
        self.mutate::<methods::ChatsMarkUnread>(
            &conduit_protocol::MarkUnread {
                chat_id: id.into(),
                unread,
                explicit,
            },
            ChatAction::MarkUnread(unread),
            cx,
        )
    }

    /// Opening `id`, or showing it again, reads it: its dot goes, here and
    /// on the server, and a mark of unread made here before ends. Nothing
    /// is asked of the daemon for a chat that has no dot.
    pub fn mark_read(&mut self, id: &str, cx: &mut Context<Self>) {
        self.unread_marked_at.remove(id);
        self.marked_unread_here.remove(id);
        if self.find(id).is_some_and(|c| c.unread) {
            self.set_unread(id, false, false, cx).detach();
        }
    }

    /// Generate Title: the server's model titles the chat.
    pub fn generate_title(
        &mut self,
        id: &str,
        cx: &mut Context<Self>,
    ) -> Task<Result<conduit_protocol::GeneratedTitle, RpcError>> {
        let call = self
            .rpc
            .call::<methods::ChatsGenerateTitle>(&ChatRef { id: id.into() });
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            let result = call.await;
            this.update(cx, |s, cx| match &result {
                Ok(_) => s.refresh(cx),
                Err(error) => log::warn!("chats.generateTitle: {error}"),
            })
            .ok();
            result
        })
    }

    /// Export: the chat as a file to save, read from its stored copy.
    pub fn export(
        &self,
        id: &str,
        format: conduit_protocol::ChatExportFormat,
        cx: &App,
    ) -> Task<Result<conduit_protocol::ChatExportFile, RpcError>> {
        let call = self
            .rpc
            .call::<methods::ChatsExport>(&conduit_protocol::ExportChat {
                chat_id: id.into(),
                format,
            });
        cx.background_spawn(call)
    }

    /// `chats.tags.all`: every tag the account has, by name.
    pub fn all_tags(&self, cx: &App) -> Task<Result<TagList, RpcError>> {
        let call = self.rpc.call::<methods::ChatsTagsAll>(&NoParams);
        cx.background_spawn(call)
    }

    /// `chats.tags.get`: the chat's tags as its server keeps them.
    pub fn chat_tags(&self, id: &str, cx: &App) -> Task<Result<TagList, RpcError>> {
        let call = self
            .rpc
            .call::<methods::ChatsTagsGet>(&ChatRef { id: id.into() });
        cx.background_spawn(call)
    }

    /// Tags `id` with `name` (`add`), or takes that tag off. The answer is
    /// the chat's tags; the daemon says `chats.changed`, so the list
    /// follows. A failure is reported ([`ChatAction::Tag`]).
    pub fn tag(
        &mut self,
        id: &str,
        name: &str,
        add: bool,
        cx: &mut Context<Self>,
    ) -> Task<Result<TagList, RpcError>> {
        let edit = conduit_protocol::ChatTagEdit {
            chat_id: id.into(),
            name: name.into(),
        };
        let call: futures::future::BoxFuture<'static, Result<TagList, RpcError>> = if add {
            Box::pin(self.rpc.call::<methods::ChatsTagsAdd>(&edit))
        } else {
            Box::pin(self.rpc.call::<methods::ChatsTagsRemove>(&edit))
        };
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            let result = call.await;
            if let Err(error) = &result {
                log::warn!("chats.tags: {error}");
                this.update(cx, |_, cx| {
                    cx.emit(ChatListEvent::Failed {
                        action: ChatAction::Tag,
                        error: error.clone(),
                        retry: None,
                    })
                })
                .ok();
            }
            result
        })
    }

    /// `chats.shared`: the chats the account has made a link for.
    pub fn shared(&self, cx: &App) -> Task<Result<SharedChatList, RpcError>> {
        let call = self.rpc.call::<methods::ChatsShared>(&NoParams);
        cx.background_spawn(call)
    }

    /// `chats.tree`: every branch of a chat (the chat view's overview).
    pub fn tree(&self, chat_id: &str, cx: &App) -> Task<Result<ChatTree, RpcError>> {
        let call = self
            .rpc
            .call::<methods::ChatsTree>(&ChatRef { id: chat_id.into() });
        cx.background_executor().spawn(call)
    }
}

/// The pinned models and coding agents of `list`, in the picker's order
/// (its first list), then any it leaves out, in the list's.
fn pinned_in_picker_order(list: conduit_protocol::ModelList) -> Vec<ModelSummary> {
    let mut pinned: Vec<ModelSummary> = list
        .models
        .into_iter()
        .chain(list.agents)
        .filter(|m| m.pinned)
        .collect();
    let place = |m: &ModelSummary| {
        list.featured_ids
            .iter()
            .position(|id| *id == m.id)
            .unwrap_or(usize::MAX)
    };
    pinned.sort_by_key(place);
    pinned.dedup_by(|a, b| a.id == b.id);
    pinned
}

/// What the list is scoped to: the account in use, and whether the window
/// shows the main frame.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Scope {
    pub account: Option<String>,
    pub main: bool,
}

/// What a scope change asks of the list and the navigation.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct ScopeChange {
    /// Forget the list and the selection: another account.
    pub reset: bool,
    /// Fetch the list and the sync state.
    pub refresh: bool,
}

/// What a view has told the daemon it shows on screen (`chats.setShown`),
/// so each change of that chat's stored copy is read while it shows.
pub struct ShownReport {
    view: ChatView,
    /// The chat last sent (`Some(None)`: none). `None` once the daemon
    /// refused it: the next report is sent whatever it holds.
    sent: Option<Option<String>>,
    /// Counts the reports sent, so only a refusal of the last one counts.
    sends: u64,
}

impl ShownReport {
    /// A view whose daemon knows of no chat it shows.
    pub fn new(view: ChatView) -> Self {
        Self {
            view,
            sent: Some(None),
            sends: 0,
        }
    }

    /// A new daemon session knows of no chat on screen.
    pub fn reconnected(&mut self) {
        self.sent = Some(None);
        self.sends += 1;
    }

    /// Tells the daemon the view shows `shown`, unless it was the last chat
    /// told. `of` finds this report in the view, for the daemon's answer.
    pub fn report<V: 'static>(
        &mut self,
        shown: Option<String>,
        rpc: &Rpc,
        cx: &mut Context<V>,
        of: fn(&mut V) -> &mut ShownReport,
    ) {
        if self.sent.as_ref() == Some(&shown) {
            return;
        }
        self.sent = Some(shown.clone());
        self.sends += 1;
        let send = self.sends;
        let call = rpc.call::<methods::ChatsSetShown>(&ShownChat {
            view: self.view,
            chat_id: shown,
        });
        cx.spawn(async move |this: WeakEntity<V>, cx: &mut AsyncApp| {
            if let Err(e) = call.await {
                log::warn!("chats.setShown: {e}");
                this.update(cx, |view, _| {
                    let report = of(view);
                    if report.sends == send {
                        report.sent = None;
                    }
                })
                .ok();
            }
        })
        .detach();
    }
}

/// The change between the scope last seen and `next`.
pub fn scope_change(last: Option<&Scope>, next: &Scope) -> ScopeChange {
    let Some(last) = last else {
        return ScopeChange {
            reset: false,
            refresh: next.main,
        };
    };
    let reset = last.account != next.account;
    ScopeChange {
        reset,
        refresh: next.main && (reset || !last.main),
    }
}

/// Wires the list to the daemon's events and to account and route changes.
pub fn wire(stores: &Stores, cx: &mut App) {
    stores.connection.update(cx, |c, _| {
        c.subscribe(
            "chat-list",
            &[
                events::CHATS_CHANGED,
                events::SYNC_STATUS,
                events::MODELS_CHANGED,
                events::HERMES_CHANGED,
            ],
            vec![],
        )
    });
    let main = |stores: &Stores, cx: &App| stores.session.read(cx).route(cx) == Route::Main;
    {
        let s = stores.clone();
        cx.subscribe(&stores.connection, move |_, event, cx| match event {
            ConnectionEvent::Connected { .. } | ConnectionEvent::Gap if main(&s, cx) => {
                s.chat_list.update(cx, |c, cx| {
                    c.refresh(cx);
                    c.refresh_sync(cx);
                    c.refresh_pinned_models(cx);
                });
            }
            ConnectionEvent::Daemon(event) => match event.as_ref() {
                Event::ModelsChanged if main(&s, cx) => {
                    s.chat_list.update(cx, |c, cx| c.refresh_pinned_models(cx))
                }
                Event::ChatsChanged(_) if main(&s, cx) => {
                    s.chat_list.update(cx, |c, cx| c.on_chats_changed(cx))
                }
                Event::HermesChanged(changed) if main(&s, cx) => {
                    let connection = changed.connection.clone();
                    s.chat_list
                        .update(cx, |c, cx| c.on_hermes_changed(connection, cx))
                }
                Event::SyncStatus(state) => {
                    let state = state.clone();
                    s.chat_list.update(cx, |c, cx| c.on_sync_status(state, cx));
                }
                _ => {}
            },
            _ => {}
        })
        .detach();
    }
    let last: std::rc::Rc<std::cell::RefCell<Option<Scope>>> = Default::default();
    let check = {
        let s = stores.clone();
        move |cx: &mut App| {
            let next = Scope {
                account: s.accounts.read(cx).scope_key(),
                main: main(&s, cx),
            };
            let change = scope_change(last.borrow().as_ref(), &next);
            *last.borrow_mut() = Some(next);
            if change.reset {
                s.navigation.update(cx, |n, cx| n.reset(cx));
                s.chat_list.update(cx, |c, cx| c.reset(cx));
            }
            if change.refresh {
                s.chat_list.update(cx, |c, cx| {
                    c.refresh(cx);
                    c.refresh_sync(cx);
                    c.refresh_pinned_models(cx);
                });
            }
        }
    };
    let check = std::rc::Rc::new(check);
    {
        let check = check.clone();
        cx.observe(&stores.session, move |_, cx| check(cx)).detach();
    }
    cx.observe(&stores.accounts, move |_, cx| check(cx))
        .detach();
}

#[cfg(test)]
mod tests {
    use std::cell::RefCell;
    use std::rc::Rc;

    use conduit_protocol::{BulkChatsResult, ChatSearchHit, FolderContents, FolderSummary};
    use gpui_kit::{Entity, TestAppContext};
    use serde_json::json;

    use super::*;
    use crate::stores::rpc::fake::FakeDaemon;

    fn chat(id: &str, folder: Option<&str>) -> ChatSummary {
        ChatSummary {
            unread: false,
            on_device: false,
            answering: false,
            awaiting_approval: false,
            read_only: false,
            id: id.into(),
            title: format!("Chat {id}"),
            updated_at_ms: 1_000,
            pinned: false,
            archived: false,
            folder_id: folder.map(Into::into),
            model: None,
            tags: vec![],
            shared: false,
            menu: Default::default(),
        }
    }

    fn list(chats: Vec<ChatSummary>, folders: Vec<FolderSummary>) -> ChatList {
        ChatList {
            chats,
            has_more: false,
            archived_count: 0,
            archived_visible: false,
            mark_all_read: false,
            folders,
            folders_enabled: true,
        }
    }

    fn folder(id: &str, expanded: bool) -> FolderSummary {
        FolderSummary {
            id: id.into(),
            name: id.to_uppercase(),
            parent_id: None,
            expanded,
            shared: false,
            owner_name: None,
            can_write: true,
            icon: None,
        }
    }

    fn events(
        store: &Entity<ChatListStore>,
        cx: &mut TestAppContext,
    ) -> Rc<RefCell<Vec<ChatListEvent>>> {
        let seen = Rc::new(RefCell::new(vec![]));
        cx.update(|cx| {
            let seen = seen.clone();
            cx.subscribe(store, move |_, e: &ChatListEvent, _| {
                seen.borrow_mut().push(e.clone())
            })
            .detach();
        });
        seen
    }

    #[gpui_kit::test]
    fn folders_open_as_the_account_left_them_and_load_past_the_page(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ChatsList>(list(
            vec![chat("a", Some("work"))],
            vec![folder("work", true), folder("home", false)],
        ));
        daemon.on::<methods::ChatsFolder>(|p| {
            let id = p["folderId"].as_str().unwrap().to_string();
            Ok(serde_json::to_value(FolderContents {
                folder: folder(&id, true),
                chats: vec![chat("a", Some(&id)), chat(&format!("{id}-2"), Some(&id))],
            })
            .unwrap())
        });
        let store = cx.new(|_| ChatListStore::new(daemon.rpc()));
        store.update(cx, |s, cx| s.refresh(cx));
        cx.run_until_parked();
        store.read_with(cx, |s, _| {
            assert!(s.is_expanded("work"));
            assert!(!s.is_expanded("home"));
            let ids: Vec<String> = s
                .merged()
                .unwrap()
                .chats
                .into_iter()
                .map(|c| c.id)
                .collect();
            assert_eq!(ids, ["a", "work-2"]);
        });
        assert_eq!(
            daemon.calls::<methods::ChatsFolder>(),
            vec![json!({"folderId": "work"})]
        );

        // Seeded once: a later list does not reopen what the user closed.
        store.update(cx, |s, cx| s.toggle_folder("work", cx));
        store.update(cx, |s, cx| s.refresh(cx));
        cx.run_until_parked();
        store.read_with(cx, |s, _| {
            assert!(!s.is_expanded("work"));
            assert_eq!(s.merged().unwrap().chats.len(), 1);
        });

        store.update(cx, |s, cx| s.toggle_folder("home", cx));
        cx.run_until_parked();
        assert_eq!(daemon.calls::<methods::ChatsFolder>().len(), 2);
        store.read_with(cx, |s, _| assert!(s.is_expanded("home")));

        // Another account starts over.
        store.update(cx, |s, cx| s.reset(cx));
        store.read_with(cx, |s, _| {
            assert!(s.list.is_none());
            assert!(!s.is_expanded("home"));
        });
    }

    /// The sidebar's pinned models are the picker's pinned ones, in its
    /// order; a list asked for before another account came in is dropped.
    #[gpui_kit::test]
    fn pinned_models_are_the_pickers_pins_for_this_account(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let store = cx.new(|_| ChatListStore::new(daemon.rpc()));
        let model =
            |id: &str, pinned: bool| serde_json::json!({"id": id, "name": id, "pinned": pinned});
        // The picker lists heron's pin first; an agent is pinned too.
        let list = serde_json::json!({"models": [
            model("kestrel", true), model("wren", false), model("heron", true),
        ], "agents": [model("agent:scout", true)],
           "featuredIds": ["heron", "agent:scout", "kestrel"]});
        daemon.on::<methods::ModelsList>(move |_| Ok(list.clone()));
        store.update(cx, |s, cx| s.refresh_pinned_models(cx));
        cx.run_until_parked();
        store.read_with(cx, |s, _| {
            let ids: Vec<&str> = s.pinned_models.iter().map(|m| m.id.as_str()).collect();
            assert_eq!(ids, ["heron", "agent:scout", "kestrel"]);
        });
        let held = daemon.hold::<methods::ModelsList>();
        store.update(cx, |s, cx| s.refresh_pinned_models(cx));
        cx.run_until_parked();
        store.update(cx, |s, cx| s.reset(cx));
        held.release();
        cx.run_until_parked();
        store.read_with(cx, |s, _| assert!(s.pinned_models.is_empty()));
    }

    #[gpui_kit::test]
    fn search_waits_for_typing_to_pause(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.on::<methods::ChatsSearch>(|p| {
            Ok(json!({
                "hits": [{"chatId": "c1", "title": p["query"], "updatedAtMs": 5}],
                "complete": true,
            }))
        });
        let store = cx.new(|_| ChatListStore::new(daemon.rpc()));
        for q in ["s", "st", "sta"] {
            store.update(cx, |s, cx| s.set_query(q, cx));
            cx.executor().advance_clock(Duration::from_millis(100));
            cx.run_until_parked();
        }
        assert!(daemon.calls::<methods::ChatsSearch>().is_empty());
        store.read_with(cx, |s, _| assert!(s.searching && s.is_searching()));
        cx.executor().advance_clock(SEARCH_DEBOUNCE);
        cx.run_until_parked();
        assert_eq!(
            daemon.calls::<methods::ChatsSearch>(),
            vec![json!({"query": "sta", "limit": SEARCH_LIMIT})]
        );
        store.read_with(cx, |s, _| {
            assert!(!s.searching);
            assert_eq!(s.searched(), "sta");
            assert_eq!(
                s.results.as_ref().unwrap().hits,
                vec![ChatSearchHit {
                    chat_id: "c1".into(),
                    title: "sta".into(),
                    snippet: None,
                    updated_at_ms: 5,
                    summary: None,
                }]
            );
        });

        // A list change looks again at once; the old answer stays up.
        daemon.returns::<methods::ChatsList>(list(vec![], vec![]));
        store.update(cx, |s, cx| s.on_chats_changed(cx));
        cx.run_until_parked();
        assert_eq!(daemon.calls::<methods::ChatsSearch>().len(), 2);

        // Clearing the field shows the list again, without a call.
        store.update(cx, |s, cx| s.set_query("  ", cx));
        cx.executor().advance_clock(SEARCH_DEBOUNCE);
        cx.run_until_parked();
        assert_eq!(daemon.calls::<methods::ChatsSearch>().len(), 2);
        store.read_with(cx, |s, _| {
            assert!(!s.is_searching());
            assert!(s.results.is_none());
        });
    }

    #[gpui_kit::test]
    fn search_lists_the_hermes_sessions_found_after_the_accounts_chats(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.on::<methods::ChatsSearch>(|_| {
            Ok(json!({
                "hits": [{"chatId": "c1", "title": "Ferry notes", "updatedAtMs": 9}],
                "complete": true,
            }))
        });
        daemon.on::<methods::HermesSessionsSearch>(|p| {
            assert_eq!(p["query"], "ferry");
            Ok(json!({
                "offered": true,
                "hits": [{
                    "sessionId": "s2",
                    "chatId": "local:hermes_s2",
                    "title": "Ferry times",
                    "snippet": "the \u{2068}ferry\u{2069} leaves at nine",
                    "updatedAtMs": 7,
                }],
            }))
        });
        let store = cx.new(|_| ChatListStore::new(daemon.rpc()));
        store.update(cx, |s, cx| s.set_query("ferry", cx));
        cx.executor().advance_clock(SEARCH_DEBOUNCE);
        cx.run_until_parked();

        assert_eq!(daemon.calls::<methods::HermesSessionsSearch>().len(), 1);
        store.read_with(cx, |s, _| {
            let hits = &s.results.as_ref().unwrap().hits;
            assert_eq!(
                hits.iter().map(|h| h.chat_id.as_str()).collect::<Vec<_>>(),
                ["c1", "local:hermes_s2"]
            );
            assert_eq!(hits[1].updated_at_ms, 7);
        });

        // A gateway that cannot search adds nothing.
        daemon.on::<methods::HermesSessionsSearch>(|_| Ok(json!({"offered": false})));
        store.update(cx, |s, cx| s.set_query("ferries", cx));
        cx.executor().advance_clock(SEARCH_DEBOUNCE);
        cx.run_until_parked();
        store.read_with(cx, |s, _| {
            let hits = &s.results.as_ref().unwrap().hits;
            assert_eq!(hits.len(), 1);
            assert_eq!(hits[0].chat_id, "c1");
        });
    }

    /// The account's hits show while the Hermes sessions are still being
    /// searched; a failed Hermes search is said, not taken for "nothing";
    /// another Hermes connection searches again, without the last one's
    /// sessions.
    #[gpui_kit::test]
    fn each_part_of_a_search_shows_as_it_answers(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.on::<methods::ChatsSearch>(|_| Ok(json!({"hits": [], "complete": true})));
        daemon.on::<methods::HermesSessionsSearch>(|_| {
            Ok(json!({
                "offered": true,
                "hits": [{"sessionId": "s2", "chatId": "local:hermes_s2", "title": "Ferry times"}],
            }))
        });
        let held = daemon.hold::<methods::HermesSessionsSearch>();
        let store = cx.new(|_| ChatListStore::new(daemon.rpc()));
        store.update(cx, |s, cx| s.set_query("ferry", cx));
        cx.executor().advance_clock(SEARCH_DEBOUNCE);
        cx.run_until_parked();
        store.read_with(cx, |s, _| {
            assert!(
                s.results.is_some(),
                "the account's answer waited for Hermes"
            );
            assert!(s.searching, "the search ended with Hermes still out");
        });
        held.release();
        cx.run_until_parked();
        store.read_with(cx, |s, _| {
            assert!(!s.searching);
            assert_eq!(s.results.as_ref().unwrap().hits.len(), 1);
        });

        // A change on the same connection (a session renamed) searches
        // again too, and "No results" waits for it.
        store.update(cx, |s, cx| s.on_hermes_changed(None, cx));
        store.read_with(cx, |s, _| assert!(s.searching));
        cx.run_until_parked();
        assert_eq!(daemon.calls::<methods::HermesSessionsSearch>().len(), 2);

        // Another Hermes connection: its sessions are searched anew.
        store.update(cx, |s, cx| s.on_hermes_changed(Some("run:1".into()), cx));
        cx.run_until_parked();
        let asked = daemon.calls::<methods::HermesSessionsSearch>().len();
        daemon.on::<methods::HermesSessionsSearch>(|_| {
            Err(conduit_daemon::protocol::error(
                "rpc.connectionFailed",
                "away",
            ))
        });
        store.update(cx, |s, cx| s.on_hermes_changed(Some("run:2".into()), cx));
        store.read_with(cx, |s, _| {
            assert!(
                s.results.as_ref().unwrap().hits.is_empty(),
                "the last connection's sessions stayed"
            );
        });
        cx.run_until_parked();
        assert_eq!(
            daemon.calls::<methods::HermesSessionsSearch>().len(),
            asked + 1
        );
        store.read_with(cx, |s, _| {
            assert!(
                s.hermes_search_failed,
                "a failed Hermes search read as none"
            );
            assert!(s.results.as_ref().unwrap().hits.is_empty());
        });
    }

    #[gpui_kit::test]
    fn changes_go_through_the_daemon_and_adopt_its_list(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let renamed = list(vec![chat("a", None)], vec![]);
        daemon.returns::<methods::ChatsRename>(renamed.clone());
        daemon.returns::<methods::ChatsSetPinned>(renamed.clone());
        daemon.returns::<methods::ChatsSetArchived>(renamed.clone());
        daemon.returns::<methods::ChatsDelete>(list(vec![], vec![]));
        daemon.returns::<methods::ChatsMove>(renamed.clone());
        daemon.returns::<methods::ChatsSetArchivedVisible>(renamed.clone());
        daemon.returns::<methods::ChatsBulk>(BulkChatsResult {
            list: renamed.clone(),
            failed: vec!["b".into()],
        });
        let store = cx.new(|_| ChatListStore::new(daemon.rpc()));
        let seen = events(&store, cx);

        store
            .update(cx, |s, cx| s.rename("a", "  New title ", cx))
            .detach();
        store
            .update(cx, |s, cx| s.set_pinned("a", true, cx))
            .detach();
        store
            .update(cx, |s, cx| s.set_archived("a", false, cx))
            .detach();
        store
            .update(cx, |s, cx| s.move_to("a", Some("f"), cx))
            .detach();
        store.update(cx, |s, cx| s.move_to("a", None, cx)).detach();
        store
            .update(cx, |s, cx| s.set_archived_visible(true, cx))
            .detach();
        store
            .update(cx, |s, cx| {
                s.bulk(
                    vec!["a".into(), "b".into()],
                    BulkChatAction::Archive,
                    None,
                    cx,
                )
            })
            .detach();
        cx.run_until_parked();
        store.read_with(cx, |s, _| assert_eq!(s.list.as_ref(), Some(&renamed)));
        let delete = store.update(cx, |s, cx| s.delete("a", cx));
        cx.run_until_parked();
        cx.foreground_executor().block_test(delete).unwrap();
        store.read_with(cx, |s, _| {
            assert!(s.list.as_ref().unwrap().chats.is_empty())
        });

        assert_eq!(
            daemon.calls::<methods::ChatsRename>(),
            vec![json!({"id": "a", "title": "New title"})]
        );
        assert_eq!(
            daemon.calls::<methods::ChatsSetPinned>(),
            vec![json!({"id": "a", "value": true})]
        );
        assert_eq!(
            daemon.calls::<methods::ChatsMove>(),
            vec![
                json!({"chatId": "a", "folderId": "f"}),
                json!({"chatId": "a"})
            ]
        );
        assert_eq!(
            daemon.calls::<methods::ChatsSetArchivedVisible>(),
            vec![json!({"visible": true})]
        );
        assert_eq!(
            daemon.calls::<methods::ChatsBulk>(),
            vec![json!({"chatIds": ["a", "b"], "action": "archive"})]
        );
        assert_eq!(
            daemon.calls::<methods::ChatsDelete>(),
            vec![json!({"id": "a"})]
        );
        assert_eq!(
            seen.borrow().as_slice(),
            &[ChatListEvent::PartlyFailed {
                action: BulkChatAction::Archive,
                failed: vec!["b".into()],
            }]
        );
    }

    /// Leaving a chat whose answer ran in a window reads it even while
    /// this list shows it without a dot: the list holds the dot back while
    /// a chat answers, and may not have caught up since. A chat marked
    /// unread while it was open keeps its dot.
    #[gpui_kit::test]
    fn leaving_a_chat_that_answered_here_reads_it_unless_marked_unread(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let listed = list(vec![chat("a", None), chat("b", None)], vec![]);
        daemon.returns::<methods::ChatsList>(listed.clone());
        daemon.returns::<methods::ChatsMarkUnread>(listed);
        let store = cx.new(|_| ChatListStore::new(daemon.rpc()));
        store.update(cx, |s, cx| s.refresh(cx));
        cx.run_until_parked();

        store.update(cx, |s, cx| {
            s.note_answered("a");
            s.mark_left("a", cx)
        });
        cx.run_until_parked();
        assert_eq!(
            daemon.calls::<methods::ChatsMarkUnread>(),
            vec![json!({"chatId": "a", "unread": false, "explicit": false})],
            "leaving the chat did not read it"
        );

        store.update(cx, |s, cx| {
            s.note_answered("b");
            s.marked_unread_here.insert("b".into());
            s.mark_left("b", cx)
        });
        cx.run_until_parked();
        assert_eq!(
            daemon.calls::<methods::ChatsMarkUnread>().len(),
            1,
            "a chat marked unread while it was open was read on leaving"
        );
    }

    /// Leaving reads a chat only when it may not be read: listed with a
    /// dot, or not listed yet (one just made, an older one opened from
    /// search). Leaving one the list shows read asks nothing of the daemon.
    #[gpui_kit::test]
    fn leaving_reads_only_a_chat_not_known_to_be_read(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let dotted = ChatSummary {
            unread: true,
            ..chat("b", None)
        };
        let listed = list(vec![chat("a", None), dotted], vec![]);
        daemon.returns::<methods::ChatsList>(listed.clone());
        daemon.returns::<methods::ChatsMarkUnread>(listed);
        let store = cx.new(|_| ChatListStore::new(daemon.rpc()));
        store.update(cx, |s, cx| s.refresh(cx));
        cx.run_until_parked();

        store.update(cx, |s, cx| s.mark_left("a", cx));
        cx.run_until_parked();
        assert!(
            daemon.calls::<methods::ChatsMarkUnread>().is_empty(),
            "leaving a read chat asked the daemon"
        );
        assert_eq!(daemon.calls::<methods::ChatsList>().len(), 1);

        store.update(cx, |s, cx| {
            s.mark_left("b", cx);
            s.mark_left("from-search", cx);
        });
        cx.run_until_parked();
        assert_eq!(
            daemon.calls::<methods::ChatsMarkUnread>(),
            vec![
                json!({"chatId": "b", "unread": false, "explicit": false}),
                json!({"chatId": "from-search", "unread": false, "explicit": false}),
            ]
        );
    }

    /// The read leaving a chat sends is nobody's request: a failure shows
    /// no notice, but brings the daemon's list back, and a list on its way
    /// is still taken. A chat answered here stays to read on the next leave.
    #[gpui_kit::test]
    fn a_read_on_leaving_shows_no_failure_and_drops_no_list(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let dotted = |id: &str| ChatSummary {
            unread: true,
            ..chat(id, None)
        };
        let first = list(vec![dotted("a"), dotted("b")], vec![]);
        daemon.returns::<methods::ChatsList>(first.clone());
        daemon.once::<methods::ChatsMarkUnread>(Err(conduit_daemon::protocol::error(
            "rpc.internal",
            "disk full",
        )));
        daemon.returns::<methods::ChatsMarkUnread>(first);
        let store = cx.new(|_| ChatListStore::new(daemon.rpc()));
        let seen = events(&store, cx);
        store.update(cx, |s, cx| s.refresh(cx));
        cx.run_until_parked();

        store.update(cx, |s, cx| s.mark_left("a", cx));
        cx.run_until_parked();
        assert!(
            seen.borrow().is_empty(),
            "a failed read on leaving was shown"
        );
        // The daemon stored nothing: the list is asked again, and the chat
        // keeps its dot.
        assert_eq!(daemon.calls::<methods::ChatsList>().len(), 2);
        assert!(
            store.read_with(cx, |s, _| s.find("a").is_some_and(|c| c.unread)),
            "a failed read on leaving left the chat shown read"
        );

        let newer = list(
            vec![chat("a", None), chat("b", None), chat("c", None)],
            vec![],
        );
        daemon.returns::<methods::ChatsList>(newer.clone());
        let held = daemon.hold::<methods::ChatsList>();
        store.update(cx, |s, cx| {
            s.refresh(cx);
            s.mark_left("b", cx);
        });
        cx.run_until_parked();
        drop(held);
        cx.run_until_parked();
        store.read_with(cx, |s, _| {
            assert_eq!(
                s.list.as_ref(),
                Some(&newer),
                "the list on its way was dropped"
            )
        });

        // A chat with no dot while its answer runs here: a failed read
        // leaves it to read on the next leave.
        daemon.once::<methods::ChatsMarkUnread>(Err(conduit_daemon::protocol::error(
            "rpc.internal",
            "disk full",
        )));
        store.update(cx, |s, cx| {
            s.note_answered("c");
            s.mark_left("c", cx);
        });
        cx.run_until_parked();
        store.update(cx, |s, cx| s.mark_left("c", cx));
        cx.run_until_parked();
        let reads_of_c = daemon
            .calls::<methods::ChatsMarkUnread>()
            .iter()
            .filter(|call| call["chatId"] == "c")
            .count();
        assert_eq!(
            reads_of_c, 2,
            "the next leave did not read a chat whose read failed"
        );

        // Opened again while the list shows it read, it sends no read of its
        // own: the held one failing still leaves it to the next leave.
        daemon.once::<methods::ChatsMarkUnread>(Err(conduit_daemon::protocol::error(
            "rpc.internal",
            "disk full",
        )));
        let held = daemon.hold::<methods::ChatsMarkUnread>();
        store.update(cx, |s, cx| {
            s.note_answered("c");
            s.mark_left("c", cx);
            s.mark_read("c", cx);
        });
        cx.run_until_parked();
        drop(held);
        cx.run_until_parked();
        store.update(cx, |s, cx| s.mark_left("c", cx));
        cx.run_until_parked();
        let reads_of_c = daemon
            .calls::<methods::ChatsMarkUnread>()
            .iter()
            .filter(|call| call["chatId"] == "c")
            .count();
        assert_eq!(
            reads_of_c, 4,
            "a chat opened again lost the read its failed leave owed"
        );
    }

    /// A mark of unread made here holds for every view that shows the
    /// chat (the main window and Quick Ask): no leaving reads it until the
    /// chat is shown again.
    #[gpui_kit::test]
    fn a_mark_of_unread_holds_for_every_view_that_leaves(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let dotted = ChatSummary {
            unread: true,
            ..chat("a", None)
        };
        let listed = list(vec![dotted], vec![]);
        daemon.returns::<methods::ChatsList>(listed.clone());
        daemon.returns::<methods::ChatsMarkUnread>(listed);
        let store = cx.new(|_| ChatListStore::new(daemon.rpc()));
        store.update(cx, |s, cx| s.refresh(cx));
        cx.run_until_parked();

        store.update(cx, |s, cx| {
            s.marked_unread_here.insert("a".into());
            s.mark_left("a", cx);
        });
        cx.run_until_parked();
        assert!(
            store.update(cx, |s, _| s.mark_left_on_quit("a")).is_none(),
            "the second view to leave read a chat marked unread"
        );
        assert!(daemon.calls::<methods::ChatsMarkUnread>().is_empty());

        // Shown again: read as an opened chat is.
        store.update(cx, |s, cx| s.mark_read("a", cx));
        cx.run_until_parked();
        assert_eq!(
            daemon.calls::<methods::ChatsMarkUnread>(),
            vec![json!({"chatId": "a", "unread": false, "explicit": false})]
        );
    }

    #[gpui_kit::test]
    fn a_failed_change_is_reported_and_the_list_refetched(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.once::<methods::ChatsRename>(Err(conduit_daemon::protocol::error(
            "rpc.internal",
            "boom",
        )));
        daemon.returns::<methods::ChatsList>(list(vec![chat("a", None)], vec![]));
        let store = cx.new(|_| ChatListStore::new(daemon.rpc()));
        let seen = events(&store, cx);
        let task = store.update(cx, |s, cx| s.rename("a", "x", cx));
        cx.run_until_parked();
        assert!(cx.foreground_executor().block_test(task).is_err());
        assert!(matches!(
            seen.borrow().as_slice(),
            [ChatListEvent::Failed {
                action: ChatAction::Rename,
                ..
            }]
        ));
        assert_eq!(daemon.calls::<methods::ChatsList>().len(), 1);
        store.read_with(cx, |s, _| {
            assert_eq!(s.list.as_ref().unwrap().chats.len(), 1)
        });

        // Failing after another account took over, a bulk change and a new
        // folder say nothing in it and ask for no list of it.
        let boom = || conduit_daemon::protocol::error("rpc.internal", "boom");
        let bulk = daemon.hold::<methods::ChatsBulk>();
        daemon.once::<methods::ChatsBulk>(Err(boom()));
        let folder = daemon.hold::<methods::FoldersCreate>();
        daemon.once::<methods::FoldersCreate>(Err(boom()));
        store.update(cx, |s, cx| {
            s.bulk(vec!["a".into()], BulkChatAction::Archive, None, cx)
                .detach();
            s.create_folder("New", None, cx).detach();
            s.reset(cx);
        });
        cx.run_until_parked();
        seen.borrow_mut().clear();
        bulk.release();
        folder.release();
        cx.run_until_parked();
        assert!(seen.borrow().is_empty(), "{:?}", seen.borrow());
        assert_eq!(daemon.calls::<methods::ChatsList>().len(), 1);
    }

    #[gpui_kit::test]
    fn a_failed_page_is_not_asked_for_again_until_the_user_does(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let mut first = list(vec![chat("a", None)], vec![]);
        first.has_more = true;
        daemon.returns::<methods::ChatsList>(first);
        daemon.once::<methods::ChatsLoadMore>(Err(conduit_daemon::protocol::error(
            "net.offline",
            "offline",
        )));
        let store = cx.new(|_| ChatListStore::new(daemon.rpc()));
        store.update(cx, |s, cx| s.refresh(cx));
        cx.run_until_parked();
        store.update(cx, |s, cx| s.load_more(cx));
        cx.run_until_parked();
        assert!(store.read_with(cx, |s, _| s.more.failed && !s.more.loading));

        // A page that fails after a newer list came does not stop its paging.
        let held = daemon.hold::<methods::ChatsLoadMore>();
        daemon.once::<methods::ChatsLoadMore>(Err(conduit_daemon::protocol::error(
            "net.offline",
            "offline",
        )));
        store.update(cx, |s, cx| s.load_more(cx));
        store.update(cx, |s, cx| s.refresh(cx));
        cx.run_until_parked();
        held.release();
        cx.run_until_parked();
        assert!(store.read_with(cx, |s, _| !s.more.failed));
    }

    /// Archived pages go one at a time, only while the open section has
    /// more; an answer after the section closed is dropped, and a failure
    /// waits for the user.
    #[gpui_kit::test]
    fn archived_pages_load_one_at_a_time_and_only_for_the_list_they_extend(
        cx: &mut TestAppContext,
    ) {
        let archived = |id: &str| ChatSummary {
            archived: true,
            ..chat(id, None)
        };
        let shown = |chats: Vec<ChatSummary>, visible: bool| ChatList {
            archived_count: 3,
            archived_visible: visible,
            mark_all_read: false,
            ..list(chats, vec![])
        };
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ChatsList>(shown(vec![archived("a1")], false));
        let store = cx.new(|_| ChatListStore::new(daemon.rpc()));
        store.update(cx, |s, cx| s.refresh(cx));
        cx.run_until_parked();
        // The section is closed: nothing to page.
        store.update(cx, |s, cx| s.load_more_archived(cx));
        assert!(daemon.calls::<methods::ChatsLoadMoreArchived>().is_empty());

        daemon.returns::<methods::ChatsSetArchivedVisible>(shown(vec![archived("a1")], true));
        store
            .update(cx, |s, cx| s.set_archived_visible(true, cx))
            .detach();
        cx.run_until_parked();
        let held = daemon.hold::<methods::ChatsLoadMoreArchived>();
        daemon.once::<methods::ChatsLoadMoreArchived>(Ok(shown(
            vec![archived("a1"), archived("a2"), archived("a3")],
            true,
        )));
        store.update(cx, |s, cx| {
            s.load_more_archived(cx);
            // A second press while the first is out does nothing.
            s.load_more_archived(cx);
        });
        cx.run_until_parked();
        assert_eq!(daemon.calls::<methods::ChatsLoadMoreArchived>().len(), 1);
        assert!(store.read_with(cx, |s, _| s.more_archived.loading));
        // Closed before the page came: the page is not shown.
        daemon.returns::<methods::ChatsSetArchivedVisible>(shown(vec![], false));
        store
            .update(cx, |s, cx| s.set_archived_visible(false, cx))
            .detach();
        cx.run_until_parked();
        held.release();
        cx.run_until_parked();
        store.read_with(cx, |s, _| {
            assert!(!s.more_archived.loading);
            let list = s.list.as_ref().unwrap();
            assert!(!list.archived_visible && list.chats.is_empty());
        });

        daemon.returns::<methods::ChatsSetArchivedVisible>(shown(vec![archived("a1")], true));
        store
            .update(cx, |s, cx| s.set_archived_visible(true, cx))
            .detach();
        cx.run_until_parked();
        // A page that lands with the section open is shown, and the next
        // is offered only while the count says more remain.
        daemon.once::<methods::ChatsLoadMoreArchived>(Ok(shown(
            vec![archived("a1"), archived("a2")],
            true,
        )));
        store.update(cx, |s, cx| s.load_more_archived(cx));
        cx.run_until_parked();
        store.read_with(cx, |s, _| {
            assert!(!s.more_archived.loading);
            let list = s.list.as_ref().unwrap();
            assert_eq!(list.chats.len(), 2);
            assert!(more_archived(list));
        });

        daemon.once::<methods::ChatsLoadMoreArchived>(Err(conduit_daemon::protocol::error(
            "net.offline",
            "offline",
        )));
        store.update(cx, |s, cx| s.load_more_archived(cx));
        cx.run_until_parked();
        assert!(store.read_with(cx, |s, _| s.more_archived.failed
            && !s.more_archived.loading));
        store.update(cx, |s, cx| s.reset(cx));
        assert!(store.read_with(cx, |s, _| !s.more_archived.failed));

        // The two rows page the one list: neither asks while the other's
        // page is out, nor while the list itself is being read again.
        let both = ChatList {
            has_more: true,
            ..shown(vec![archived("a1")], true)
        };
        daemon.returns::<methods::ChatsList>(both.clone());
        store.update(cx, |s, cx| s.refresh(cx));
        cx.run_until_parked();
        let pages = || {
            (
                daemon.calls::<methods::ChatsLoadMore>().len(),
                daemon.calls::<methods::ChatsLoadMoreArchived>().len(),
            )
        };
        let (list_pages, archived_pages) = pages();
        let held = daemon.hold::<methods::ChatsLoadMore>();
        daemon.once::<methods::ChatsLoadMore>(Ok(both.clone()));
        store.update(cx, |s, cx| {
            s.load_more(cx);
            s.load_more_archived(cx);
        });
        cx.run_until_parked();
        assert_eq!(pages(), (list_pages + 1, archived_pages));
        held.release();
        cx.run_until_parked();
        let held = daemon.hold::<methods::ChatsLoadMoreArchived>();
        daemon.once::<methods::ChatsLoadMoreArchived>(Ok(both.clone()));
        store.update(cx, |s, cx| {
            s.load_more_archived(cx);
            s.load_more(cx);
        });
        cx.run_until_parked();
        assert_eq!(pages(), (list_pages + 1, archived_pages + 1));
        held.release();
        cx.run_until_parked();
        let reading = daemon.hold::<methods::ChatsList>();
        store.update(cx, |s, cx| {
            s.refresh(cx);
            s.load_more(cx);
            s.load_more_archived(cx);
        });
        cx.run_until_parked();
        assert_eq!(pages(), (list_pages + 1, archived_pages + 1));
        reading.release();
        cx.run_until_parked();
        // Read again, the list lets a row ask.
        daemon.once::<methods::ChatsLoadMore>(Ok(both));
        store.update(cx, |s, cx| s.load_more(cx));
        cx.run_until_parked();
        assert_eq!(pages(), (list_pages + 2, archived_pages + 1));

        // A refresh that ends after a newer list came (its own answer is
        // dropped) still tells the sidebar: a row it held back asks then.
        let told = Rc::new(Cell::new(0));
        let _watch = cx.update(|cx| {
            let told = told.clone();
            cx.observe(&store, move |_, _| told.set(told.get() + 1))
        });
        let reading = daemon.hold::<methods::ChatsList>();
        store.update(cx, |s, cx| s.refresh(cx));
        store
            .update(cx, |s, cx| s.set_archived_visible(true, cx))
            .detach();
        cx.run_until_parked();
        let before = told.get();
        reading.release();
        cx.run_until_parked();
        assert!(told.get() > before);
    }

    /// A page that adds nothing is not asked for again by reaching the row
    /// (only by Load More); none is asked while a close of the section is
    /// out; and one that ends after the close says nothing.
    #[gpui_kit::test]
    fn an_archived_page_that_adds_nothing_or_ends_after_a_close_asks_and_says_nothing(
        cx: &mut TestAppContext,
    ) {
        let archived = |id: &str| ChatSummary {
            archived: true,
            ..chat(id, None)
        };
        let shown = |chats: Vec<ChatSummary>, visible: bool| ChatList {
            has_more: true,
            archived_count: 3,
            archived_visible: visible,
            mark_all_read: false,
            ..list(chats, vec![])
        };
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ChatsList>(shown(vec![archived("a1")], true));
        let store = cx.new(|_| ChatListStore::new(daemon.rpc()));
        let seen = events(&store, cx);
        store.update(cx, |s, cx| s.refresh(cx));
        cx.run_until_parked();
        let calls = || daemon.calls::<methods::ChatsLoadMoreArchived>().len();

        // The same chats again: reaching the row asks nothing more; Load
        // More does.
        daemon.once::<methods::ChatsLoadMoreArchived>(Ok(shown(vec![archived("a1")], true)));
        store.update(cx, |s, cx| s.load_more_archived(cx));
        cx.run_until_parked();
        assert_eq!(calls(), 1);
        assert!(store.read_with(cx, |s, _| !s.more_archived.loads_on_reach()));
        daemon.once::<methods::ChatsLoadMoreArchived>(Ok(shown(vec![archived("a1")], true)));
        store.update(cx, |s, cx| s.load_more_archived(cx));
        cx.run_until_parked();
        assert_eq!(calls(), 2);
        // The other row's page coming back the same ends neither wait: two
        // rows with nothing new never set each other off.
        daemon.once::<methods::ChatsLoadMore>(Ok(shown(vec![archived("a1")], true)));
        store.update(cx, |s, cx| s.load_more(cx));
        cx.run_until_parked();
        assert!(store.read_with(cx, |s, _| {
            !s.more.loads_on_reach() && !s.more_archived.loads_on_reach()
        }));
        // Nor does the list read again and found the same. One whose
        // archived chats changed (another chat in place of one, as many as
        // before) lets reaching their row ask again.
        store.update(cx, |s, cx| s.refresh(cx));
        cx.run_until_parked();
        assert!(store.read_with(cx, |s, _| !s.more_archived.loads_on_reach()));
        daemon.returns::<methods::ChatsList>(shown(vec![archived("a2")], true));
        store.update(cx, |s, cx| s.refresh(cx));
        cx.run_until_parked();
        assert!(store.read_with(cx, |s, _| {
            s.more_archived.loads_on_reach() && !s.more.loads_on_reach()
        }));
        daemon.returns::<methods::ChatsList>(shown(vec![archived("a1"), archived("a2")], true));
        store.update(cx, |s, cx| s.refresh(cx));
        cx.run_until_parked();
        assert!(store.read_with(cx, |s, _| {
            s.more_archived.loads_on_reach() && !s.more.loads_on_reach()
        }));

        // A page out as the section closes: once the page ends, none is
        // asked while the close is out, and the close shows.
        let page = daemon.hold::<methods::ChatsLoadMoreArchived>();
        daemon.once::<methods::ChatsLoadMoreArchived>(Ok(shown(
            vec![archived("a1"), archived("a2")],
            true,
        )));
        store.update(cx, |s, cx| s.load_more_archived(cx));
        let closing = daemon.hold::<methods::ChatsSetArchivedVisible>();
        daemon.returns::<methods::ChatsSetArchivedVisible>(shown(vec![], false));
        store
            .update(cx, |s, cx| s.set_archived_visible(false, cx))
            .detach();
        cx.run_until_parked();
        page.release();
        cx.run_until_parked();
        store.update(cx, |s, cx| s.load_more_archived(cx));
        cx.run_until_parked();
        assert_eq!(calls(), 3);
        closing.release();
        cx.run_until_parked();
        store.read_with(cx, |s, _| {
            assert!(!s.more_archived.loading);
            assert!(!s.list.as_ref().unwrap().archived_visible);
        });

        // A page that fails after the section closed says nothing.
        daemon.returns::<methods::ChatsSetArchivedVisible>(shown(vec![archived("a1")], true));
        store
            .update(cx, |s, cx| s.set_archived_visible(true, cx))
            .detach();
        cx.run_until_parked();
        let page = daemon.hold::<methods::ChatsLoadMoreArchived>();
        daemon.once::<methods::ChatsLoadMoreArchived>(Err(conduit_daemon::protocol::error(
            "net.offline",
            "offline",
        )));
        store.update(cx, |s, cx| s.load_more_archived(cx));
        daemon.returns::<methods::ChatsSetArchivedVisible>(shown(vec![], false));
        store
            .update(cx, |s, cx| s.set_archived_visible(false, cx))
            .detach();
        cx.run_until_parked();
        page.release();
        cx.run_until_parked();
        assert!(store.read_with(cx, |s, _| !s.more_archived.failed));
        assert!(seen.borrow().is_empty(), "{:?}", seen.borrow());

        // A change whose caller let go of it (its view closed, say) never
        // ends: it holds no page back.
        daemon.returns::<methods::ChatsSetArchivedVisible>(shown(vec![archived("a1")], true));
        store
            .update(cx, |s, cx| s.set_archived_visible(true, cx))
            .detach();
        cx.run_until_parked();
        let unanswered = daemon.hold::<methods::ChatsSetArchivedVisible>();
        drop(store.update(cx, |s, cx| s.set_archived_visible(true, cx)));
        cx.run_until_parked();
        let before = calls();
        daemon.once::<methods::ChatsLoadMoreArchived>(Ok(shown(
            vec![archived("a1"), archived("a2")],
            true,
        )));
        store.update(cx, |s, cx| s.load_more_archived(cx));
        cx.run_until_parked();
        assert_eq!(calls(), before + 1);

        // Nor does one still out from the account before hold back the
        // next account's pages.
        store
            .update(cx, |s, cx| s.set_archived_visible(true, cx))
            .detach();
        cx.run_until_parked();
        store.update(cx, |s, cx| {
            s.reset(cx);
            s.refresh(cx);
        });
        cx.run_until_parked();
        let before = calls();
        daemon.once::<methods::ChatsLoadMoreArchived>(Ok(shown(
            vec![archived("a1"), archived("a2")],
            true,
        )));
        store.update(cx, |s, cx| s.load_more_archived(cx));
        cx.run_until_parked();
        assert_eq!(calls(), before + 1);
        unanswered.release();
    }

    /// A folder that answered with no chat, then fails to answer again,
    /// stops claiming to be empty (nothing says what it holds now); one that
    /// answered with chats keeps them, readable as before.
    #[gpui_kit::test]
    fn a_failed_refetch_forgets_an_empty_answer_but_keeps_chats(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ChatsList>(list(
            vec![],
            vec![folder("empty", true), folder("full", true)],
        ));
        daemon.on::<methods::ChatsFolder>(|p| {
            let id = p["folderId"].as_str().unwrap().to_string();
            let chats = if id == "full" {
                vec![chat("x", Some("full"))]
            } else {
                vec![]
            };
            Ok(serde_json::to_value(FolderContents {
                folder: folder(&id, true),
                chats,
            })
            .unwrap())
        });
        let store = cx.new(|_| ChatListStore::new(daemon.rpc()));
        store.update(cx, |s, cx| s.refresh(cx));
        cx.run_until_parked();
        store.read_with(cx, |s, _| {
            assert_eq!(s.folder_contents().get("empty").map(Vec::len), Some(0));
        });

        daemon.on::<methods::ChatsFolder>(|_| {
            Err(conduit_daemon::protocol::error("rpc.internal", "no"))
        });
        store.update(cx, |s, cx| s.refresh(cx));
        cx.run_until_parked();
        store.read_with(cx, |s, _| {
            assert_eq!(s.folder_contents().get("empty"), None);
            assert_eq!(s.folder_contents().get("full").map(Vec::len), Some(1));
        });
    }

    #[gpui_kit::test]
    fn a_refused_folder_delete_leaves_it_open(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ChatsList>(list(vec![], vec![folder("f1", true)]));
        daemon.on::<methods::ChatsFolder>(|_| Ok(json!({"chats": []})));
        daemon.once::<methods::FoldersDelete>(Err(conduit_daemon::protocol::error(
            "rpc.internal",
            "no",
        )));
        let store = cx.new(|_| ChatListStore::new(daemon.rpc()));
        store.update(cx, |s, cx| s.refresh(cx));
        cx.run_until_parked();
        assert!(store.read_with(cx, |s, _| s.expanded().contains("f1")));
        let task = store.update(cx, |s, cx| s.delete_folder("f1", cx));
        cx.run_until_parked();
        assert!(cx.foreground_executor().block_test(task).is_err());
        assert!(store.read_with(cx, |s, _| s.expanded().contains("f1")));

        // Refused after another account's list came: that list is left alone.
        let held = daemon.hold::<methods::FoldersDelete>();
        daemon.once::<methods::FoldersDelete>(Err(conduit_daemon::protocol::error(
            "rpc.internal",
            "no",
        )));
        let task = store.update(cx, |s, cx| s.delete_folder("f1", cx));
        store.update(cx, |s, cx| {
            s.reset(cx);
            s.refresh(cx);
        });
        cx.run_until_parked();
        store.update(cx, |s, cx| s.toggle_folder("f1", cx));
        let open_after_reset = store.read_with(cx, |s, _| s.expanded().contains("f1"));
        held.release();
        cx.run_until_parked();
        assert!(cx.foreground_executor().block_test(task).is_err());
        assert_eq!(
            store.read_with(cx, |s, _| s.expanded().contains("f1")),
            open_after_reset
        );
    }

    /// The account's list for the Mark All as Read tests: "a" and "b",
    /// each `unread`, with the account able to.
    fn mark_all_list(unread: bool) -> ChatList {
        let dotted = |id: &str| ChatSummary {
            unread,
            ..chat(id, None)
        };
        ChatList {
            mark_all_read: true,
            ..list(vec![dotted("a"), dotted("b")], vec![])
        }
    }

    /// Mark All as Read is offered while the account can and some row is
    /// unread, and not again while one is out; it asks once, and its
    /// answer clears every dot, and the marks of unread made here before
    /// it.
    #[gpui_kit::test]
    fn mark_all_as_read_asks_once_and_clears_every_mark(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ChatsList>(mark_all_list(true));
        daemon.returns::<methods::ChatsMarkAllRead>(mark_all_list(false));
        let store = cx.new(|_| ChatListStore::new(daemon.rpc()));
        store.update(cx, |s, cx| s.refresh(cx));
        cx.run_until_parked();
        store.update(cx, |s, _| {
            s.note_marked_unread_here("a");
            assert!(s.offers_mark_all_read(false));
        });

        let held = daemon.hold::<methods::ChatsMarkAllRead>();
        store.update(cx, |s, cx| {
            s.mark_all_read(false, cx);
            assert!(!s.offers_mark_all_read(false), "one is out");
            s.mark_all_read(false, cx);
        });
        cx.run_until_parked();
        held.release();
        cx.run_until_parked();

        assert_eq!(daemon.calls::<methods::ChatsMarkAllRead>().len(), 1);
        store.read_with(cx, |s, _| {
            assert!(!s.row_chats().any(|c| c.unread));
            assert!(s.marked_unread_here.is_empty());
            assert!(!s.offers_mark_all_read(false), "nothing unread");
        });
        // An account that cannot: not offered, whatever is unread.
        daemon.returns::<methods::ChatsList>(ChatList {
            mark_all_read: false,
            ..mark_all_list(true)
        });
        store.update(cx, |s, cx| s.refresh(cx));
        cx.run_until_parked();
        store.read_with(cx, |s, _| assert!(!s.offers_mark_all_read(false)));
    }

    /// Mark All as Read ends only the marks of chats it reads: an archived
    /// chat's mark, or another person's chat's, stays, and leaving it sends
    /// no read (Capy 4860150258).
    #[gpui_kit::test]
    fn mark_all_as_read_keeps_the_marks_of_chats_it_leaves(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let archived = ChatSummary {
            unread: true,
            archived: true,
            ..chat("old", None)
        };
        let theirs = ChatSummary {
            unread: true,
            read_only: true,
            ..chat("theirs", None)
        };
        let listed = |unread: bool| ChatList {
            mark_all_read: true,
            archived_visible: true,
            ..list(
                vec![
                    ChatSummary {
                        unread,
                        ..chat("a", None)
                    },
                    archived.clone(),
                    theirs.clone(),
                ],
                vec![],
            )
        };
        daemon.returns::<methods::ChatsList>(listed(true));
        daemon.returns::<methods::ChatsMarkAllRead>(listed(false));
        daemon.returns::<methods::ChatsMarkUnread>(listed(false));
        let store = cx.new(|_| ChatListStore::new(daemon.rpc()));
        store.update(cx, |s, cx| s.refresh(cx));
        cx.run_until_parked();
        store.update(cx, |s, _| {
            for id in ["a", "old", "theirs"] {
                s.note_marked_unread_here(id);
            }
        });

        store.update(cx, |s, cx| s.mark_all_read(false, cx));
        cx.run_until_parked();

        store.read_with(cx, |s, _| {
            assert!(!s.marked_unread_here.contains("a"));
            assert!(s.marked_unread_here.contains("old"));
            assert!(s.marked_unread_here.contains("theirs"));
        });
        store.update(cx, |s, cx| s.mark_left("old", cx));
        cx.run_until_parked();
        assert!(daemon.calls::<methods::ChatsMarkUnread>().is_empty());
    }

    /// An archived chat opened from search while the archived chats are
    /// not read in, and marked unread: the command's answer doesn't hold
    /// it, so it isn't known to be one the command read, and its mark stays
    /// (Capy 4861236514). Leaving it sends no read.
    #[gpui_kit::test]
    fn mark_all_as_read_keeps_the_mark_of_a_chat_from_search(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let listed = ChatList {
            mark_all_read: true,
            ..list(
                vec![ChatSummary {
                    unread: true,
                    ..chat("a", None)
                }],
                vec![],
            )
        };
        daemon.returns::<methods::ChatsList>(listed.clone());
        daemon.returns::<methods::ChatsMarkAllRead>(listed);
        daemon.returns::<methods::ChatsMarkUnread>(list(vec![], vec![]));
        let store = cx.new(|_| ChatListStore::new(daemon.rpc()));
        store.update(cx, |s, cx| s.refresh(cx));
        cx.run_until_parked();
        let archived = ChatSummary {
            unread: true,
            archived: true,
            ..chat("old", None)
        };
        store.update(cx, |s, _| {
            s.search_account = Some(Ok(ChatSearchResults {
                hits: vec![ChatSearchHit {
                    chat_id: "old".into(),
                    title: archived.title.clone(),
                    snippet: None,
                    updated_at_ms: archived.updated_at_ms,
                    summary: Some(archived.clone()),
                }],
                ..Default::default()
            }));
            s.note_marked_unread_here("old");
        });

        store.update(cx, |s, cx| s.mark_all_read(false, cx));
        cx.run_until_parked();

        store.read_with(cx, |s, _| assert!(s.marked_unread_here.contains("old")));
        store.update(cx, |s, cx| s.mark_left("old", cx));
        cx.run_until_parked();
        assert!(daemon.calls::<methods::ChatsMarkUnread>().is_empty());
    }

    /// With an account in charge, Mark All as Read reads the account's chats
    /// only: an unread chat kept on this device alone doesn't make it
    /// offered, and its mark stays after it. With Direct only, it reads the
    /// chats on this device (CodeRabbit 4861355360).
    #[gpui_kit::test]
    fn mark_all_as_read_reads_on_device_chats_only_without_an_account(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let on_device = ChatSummary {
            unread: true,
            on_device: true,
            ..chat("here", None)
        };
        let listed = ChatList {
            mark_all_read: true,
            ..list(vec![chat("a", None), on_device], vec![])
        };
        daemon.returns::<methods::ChatsList>(listed.clone());
        daemon.returns::<methods::ChatsMarkAllRead>(listed);
        let store = cx.new(|_| ChatListStore::new(daemon.rpc()));
        store.update(cx, |s, cx| s.refresh(cx));
        cx.run_until_parked();

        store.read_with(cx, |s, _| {
            assert!(!s.offers_mark_all_read(false), "an account in charge");
            assert!(s.offers_mark_all_read(true), "Direct only");
        });
        store.update(cx, |s, cx| {
            s.note_marked_unread_here("here");
            s.mark_all_read(false, cx);
        });
        cx.run_until_parked();
        store.read_with(cx, |s, _| assert!(s.marked_unread_here.contains("here")));
        store.update(cx, |s, cx| s.mark_all_read(true, cx));
        cx.run_until_parked();
        store.read_with(cx, |s, _| assert!(!s.marked_unread_here.contains("here")));
    }

    /// Mark All as Read is offered only for an unread chat it reads: not an
    /// archived one (read in under Archived or All Chats), nor another
    /// person's (Greptile 4860223076).
    #[gpui_kit::test]
    fn mark_all_as_read_is_offered_only_for_chats_it_reads(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let store = cx.new(|_| ChatListStore::new(daemon.rpc()));
        let offered = |chats: Vec<ChatSummary>, archived_visible: bool, cx: &mut TestAppContext| {
            daemon.returns::<methods::ChatsList>(ChatList {
                mark_all_read: true,
                archived_visible,
                ..list(chats, vec![])
            });
            store.update(cx, |s, cx| s.refresh(cx));
            cx.run_until_parked();
            store.read_with(cx, |s, _| s.offers_mark_all_read(false))
        };
        let unread = |id: &str| ChatSummary {
            unread: true,
            ..chat(id, None)
        };
        let archived = ChatSummary {
            archived: true,
            ..unread("old")
        };
        let theirs = ChatSummary {
            read_only: true,
            ..unread("theirs")
        };
        // Active Chats: the archived ones not read in.
        assert!(!offered(vec![chat("a", None), theirs.clone()], false, cx));
        assert!(offered(vec![unread("a")], false, cx));
        // Archived or All Chats: read in.
        assert!(!offered(vec![chat("a", None), archived.clone()], true, cx));
        assert!(offered(vec![unread("a"), archived], true, cx));
    }

    /// A Mark All as Read answered after another account came into use
    /// changes nothing of that account's: a mark of unread made there
    /// meanwhile keeps its dot (Capy 4857556280).
    #[gpui_kit::test]
    fn a_late_mark_all_as_read_leaves_the_next_accounts_marks(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ChatsList>(mark_all_list(true));
        daemon.returns::<methods::ChatsMarkAllRead>(mark_all_list(false));
        let store = cx.new(|_| ChatListStore::new(daemon.rpc()));
        store.update(cx, |s, cx| s.refresh(cx));
        cx.run_until_parked();

        let held = daemon.hold::<methods::ChatsMarkAllRead>();
        store.update(cx, |s, cx| s.mark_all_read(false, cx));
        cx.run_until_parked();
        store.update(cx, |s, cx| {
            s.reset(cx);
            s.refresh(cx);
        });
        cx.run_until_parked();
        store.update(cx, |s, _| s.note_marked_unread_here("b"));
        held.release();
        cx.run_until_parked();

        store.read_with(cx, |s, _| {
            assert!(s.marked_unread_here.contains("b"));
            assert!(s.row_chats().any(|c| c.unread), "the next account's list");
        });

        // Refused after the switch: no notice of it on the next account.
        let seen = events(&store, cx);
        daemon.once::<methods::ChatsMarkAllRead>(Err({
            use conduit_daemon::protocol::RpcErrorExt as _;
            conduit_daemon::protocol::error("rpc.timeout", "slow").retryable()
        }));
        let held = daemon.hold::<methods::ChatsMarkAllRead>();
        store.update(cx, |s, cx| s.mark_all_read(false, cx));
        cx.run_until_parked();
        store.update(cx, |s, cx| {
            s.reset(cx);
            s.refresh(cx);
        });
        cx.run_until_parked();
        held.release();
        cx.run_until_parked();
        assert!(
            !seen
                .borrow()
                .iter()
                .any(|e| matches!(e, ChatListEvent::Failed { .. })),
            "{:?}",
            seen.borrow()
        );
    }

    /// A chat marked unread here after Mark All as Read was pressed keeps
    /// its mark when the command ends: only marks from before it end
    /// (CodeRabbit 4857675265).
    #[gpui_kit::test]
    fn mark_all_as_read_ends_only_marks_from_before_it(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ChatsList>(mark_all_list(true));
        daemon.returns::<methods::ChatsMarkAllRead>(mark_all_list(false));
        let store = cx.new(|_| ChatListStore::new(daemon.rpc()));
        store.update(cx, |s, cx| s.refresh(cx));
        cx.run_until_parked();
        store.update(cx, |s, _| s.note_marked_unread_here("a"));

        let held = daemon.hold::<methods::ChatsMarkAllRead>();
        store.update(cx, |s, cx| s.mark_all_read(false, cx));
        cx.run_until_parked();
        store.update(cx, |s, cx| {
            // "a" read, then marked unread again, and "b" marked, meanwhile.
            s.mark_read("a", cx);
            s.note_marked_unread_here("a");
            s.note_marked_unread_here("b");
        });
        held.release();
        cx.run_until_parked();

        store.read_with(cx, |s, _| {
            assert!(s.marked_unread_here.contains("a"));
            assert!(s.marked_unread_here.contains("b"));
        });
    }

    /// A Mark All as Read refused for a reason that may pass offers Try
    /// Again, which is the command again: its answer ends the marks made
    /// before the first press too (CodeRabbit 4857675235).
    #[gpui_kit::test]
    fn try_again_on_mark_all_as_read_ends_the_marks_too(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ChatsList>(mark_all_list(true));
        daemon.once::<methods::ChatsMarkAllRead>(Err({
            use conduit_daemon::protocol::RpcErrorExt as _;
            conduit_daemon::protocol::error("rpc.timeout", "slow").retryable()
        }));
        daemon.returns::<methods::ChatsMarkAllRead>(mark_all_list(false));
        let store = cx.new(|_| ChatListStore::new(daemon.rpc()));
        let seen = events(&store, cx);
        store.update(cx, |s, cx| s.refresh(cx));
        cx.run_until_parked();
        store.update(cx, |s, cx| {
            s.note_marked_unread_here("a");
            s.mark_all_read(false, cx);
        });
        cx.run_until_parked();
        store.read_with(cx, |s, _| assert!(s.marked_unread_here.contains("a")));
        let retry = match seen.borrow().as_slice() {
            [ChatListEvent::Failed { retry: Some(r), .. }] => r.clone(),
            other => panic!("{other:?}"),
        };
        cx.update(|cx| (retry.0)(cx));
        cx.run_until_parked();

        assert_eq!(daemon.calls::<methods::ChatsMarkAllRead>().len(), 2);
        store.read_with(cx, |s, _| {
            assert!(s.marked_unread_here.is_empty());
            assert!(!s.row_chats().any(|c| c.unread));
        });
    }

    #[gpui_kit::test]
    fn try_again_never_reaches_another_account(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.once::<methods::ChatsDelete>(Err({
            use conduit_daemon::protocol::RpcErrorExt as _;
            conduit_daemon::protocol::error("rpc.timeout", "slow").retryable()
        }));
        daemon.returns::<methods::ChatsList>(list(vec![chat("a", None)], vec![]));
        daemon.returns::<methods::SyncGet>(SyncState {
            running: true,
            progress: Some(0.5),
            ever_completed: false,
            last_error: None,
            online: true,
        });
        let store = cx.new(|_| ChatListStore::new(daemon.rpc()));
        let seen = events(&store, cx);
        let task = store.update(cx, |s, cx| s.delete("a", cx));
        cx.run_until_parked();
        let _ = cx.foreground_executor().block_test(task);
        let retry = match seen.borrow().as_slice() {
            [ChatListEvent::Failed { retry: Some(r), .. }] => r.clone(),
            other => panic!("{other:?}"),
        };
        // Another account, and its sidebar, before Try Again is pressed; a
        // sync answer for the last one arrives late.
        let held = daemon.hold::<methods::SyncGet>();
        store.update(cx, |s, cx| {
            s.refresh_sync(cx);
            s.reset(cx);
        });
        held.release();
        cx.update(|cx| (retry.0)(cx));
        cx.run_until_parked();
        assert_eq!(
            daemon.calls::<methods::ChatsDelete>().len(),
            1,
            "not sent again"
        );
        store.read_with(cx, |s, _| assert!(s.sync.is_none(), "{:?}", s.sync));
    }

    #[gpui_kit::test]
    fn load_more_appends_and_sync_follows_the_event(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let mut first = list(vec![chat("a", None)], vec![]);
        first.has_more = true;
        daemon.returns::<methods::ChatsList>(first);
        daemon.returns::<methods::ChatsLoadMore>(list(
            vec![chat("a", None), chat("b", None)],
            vec![],
        ));
        daemon.returns::<methods::SyncGet>(SyncState {
            running: true,
            progress: Some(0.25),
            ever_completed: false,
            last_error: None,
            online: true,
        });
        let store = cx.new(|_| ChatListStore::new(daemon.rpc()));
        store.update(cx, |s, cx| {
            s.refresh(cx);
            s.refresh_sync(cx);
        });
        cx.run_until_parked();
        store.update(cx, |s, cx| {
            s.load_more(cx);
            // A second press while the first runs does nothing.
            s.load_more(cx);
        });
        cx.run_until_parked();
        assert_eq!(daemon.calls::<methods::ChatsLoadMore>().len(), 1);
        store.read_with(cx, |s, _| {
            assert_eq!(s.list.as_ref().unwrap().chats.len(), 2);
            assert!(!s.list.as_ref().unwrap().has_more);
            assert_eq!(s.sync.as_ref().unwrap().progress, Some(0.25));
            assert_eq!(s.recent(1)[0].id, "a");
        });
        store.update(cx, |s, cx| {
            s.on_sync_status(
                SyncState {
                    running: false,
                    progress: None,
                    ever_completed: true,
                    last_error: None,
                    online: true,
                },
                cx,
            )
        });
        store.read_with(cx, |s, _| assert!(s.sync.as_ref().unwrap().ever_completed));
    }

    #[test]
    fn scope_changes_reset_on_another_account_and_refresh_on_the_main_frame() {
        let scope = |account: Option<&str>, main| Scope {
            account: account.map(Into::into),
            main,
        };
        // First look: fetch when the main frame shows.
        assert_eq!(
            scope_change(None, &scope(Some("a"), true)),
            ScopeChange {
                reset: false,
                refresh: true
            }
        );
        assert_eq!(
            scope_change(None, &scope(None, false)),
            ScopeChange::default()
        );
        // Signing in reaches the main frame.
        assert_eq!(
            scope_change(Some(&scope(Some("a"), false)), &scope(Some("a"), true)),
            ScopeChange {
                reset: false,
                refresh: true
            }
        );
        // Nothing moved.
        assert_eq!(
            scope_change(Some(&scope(Some("a"), true)), &scope(Some("a"), true)),
            ScopeChange::default()
        );
        // Another account: forget, then fetch.
        assert_eq!(
            scope_change(Some(&scope(Some("a"), true)), &scope(Some("b"), true)),
            ScopeChange {
                reset: true,
                refresh: true
            }
        );
        // Signed out of the last one.
        assert_eq!(
            scope_change(Some(&scope(Some("a"), true)), &scope(None, false)),
            ScopeChange {
                reset: true,
                refresh: false
            }
        );
    }

    /// The chats and the pinned models could not be read: when the network
    /// comes back each is read once more and shows. Again with no offline
    /// between reads nothing.
    #[gpui_kit::test]
    fn a_failed_chat_list_is_read_again_when_the_network_returns(cx: &mut TestAppContext) {
        use crate::stores::accounts::tests::{account, list as accounts};
        use crate::stores::event_tests::{offline_then_online, over_network, unreachable};
        use crate::stores::session::tests::{auth, handshake, request};
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::AccountsList>(accounts(vec![account("a", "Avery", true, true)]));
        daemon
            .returns::<methods::AuthStatus>(auth(conduit_protocol::AuthPhase::Authenticated, true));
        daemon.on::<methods::SystemHandshake>(|_| Ok(json!({"needsOnboarding": false})));
        daemon.returns::<methods::SystemCapabilities>(conduit_protocol::Capabilities::default());
        daemon.once::<methods::ChatsList>(Err(unreachable()));
        daemon.returns::<methods::ChatsList>(list(vec![chat("c1", None)], vec![]));
        daemon.once::<methods::ModelsList>(Err(unreachable()));
        daemon.on::<methods::ModelsList>(|_| {
            Ok(json!({"models": [{"id": "heron", "name": "heron", "pinned": true}]}))
        });
        let (stores, _scratch) = over_network(&daemon, cx);
        stores
            .session
            .update(cx, |s, cx| s.on_connected(&handshake(None), request(), cx));
        cx.run_until_parked();
        stores
            .session
            .read_with(cx, |s, cx| assert_eq!(s.route(cx), Route::Main));
        stores.chat_list.update(cx, |c, cx| {
            c.refresh(cx);
            c.refresh_pinned_models(cx);
        });
        cx.run_until_parked();
        stores.chat_list.read_with(cx, |c, _| {
            assert!(c.load_error.is_some());
            assert!(c.pinned_models.is_empty());
        });

        offline_then_online(&stores, cx);
        assert_eq!(daemon.calls::<methods::ChatsList>().len(), 2);
        assert_eq!(daemon.calls::<methods::ModelsList>().len(), 2);
        stores.chat_list.read_with(cx, |c, _| {
            assert!(c.load_error.is_none());
            assert_eq!(c.list.as_ref().map(|l| l.chats.len()), Some(1));
            let pinned: Vec<&str> = c.pinned_models.iter().map(|m| m.id.as_str()).collect();
            assert_eq!(pinned, ["heron"]);
        });

        stores.connection.update(cx, |c, cx| c.set_online(true, cx));
        cx.run_until_parked();
        assert_eq!(daemon.calls::<methods::ChatsList>().len(), 2);
    }
}
