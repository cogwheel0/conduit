//! What the main window shows: a chat, or an item of another area of the
//! sidebar, with Finder's Back and Forward through what was shown.
//!
//! The sidebar, the ⌘K palette and the New Chat command set the selection;
//! the chat pane follows it while it is a chat, and the main window shows the
//! area's pane ([`crate::views::panes`]) for anything else. A `route.remap`
//! moves the selection to the chat's new id without announcing a change: it
//! is still the same chat, and the chat store follows
//! [`super::router::RouterEvent::Remapped`] itself.
//!
//! **History.** Every change the user makes is a step Back (⌘[) can undo
//! and Forward (⌘]) redo, as in Finder; a remap rewrites the steps that
//! named the old id, and another account forgets them.

use gpui_kit::{Context, EventEmitter};

/// An area of the sidebar: one section of its source list, in the order the
/// list shows them (the phone's tab order, then the Mac's own sections).
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, PartialOrd, Ord)]
pub enum Area {
    Chats,
    Hermes,
    Notes,
    Artifacts,
    Terminal,
    Channels,
    Workspace,
    Calendar,
    Automations,
}

impl Area {
    pub const ALL: [Self; 9] = [
        Self::Chats,
        Self::Hermes,
        Self::Notes,
        Self::Artifacts,
        Self::Terminal,
        Self::Channels,
        Self::Workspace,
        Self::Calendar,
        Self::Automations,
    ];

    /// The stored name (collapse state, the E2E).
    pub fn id(self) -> &'static str {
        match self {
            Self::Chats => "chats",
            Self::Hermes => "hermes",
            Self::Notes => "notes",
            Self::Artifacts => "artifacts",
            Self::Terminal => "terminal",
            Self::Channels => "channels",
            Self::Workspace => "workspace",
            Self::Calendar => "calendar",
            Self::Automations => "automations",
        }
    }

    pub fn from_id(id: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|a| a.id() == id)
    }
}

/// A workspace section, as the phone's workspace orders them.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, PartialOrd, Ord)]
pub enum WorkspaceSection {
    Models,
    Knowledge,
    Prompts,
    Tools,
    Skills,
}

impl WorkspaceSection {
    pub const ALL: [Self; 5] = [
        Self::Models,
        Self::Knowledge,
        Self::Prompts,
        Self::Tools,
        Self::Skills,
    ];

    pub fn id(self) -> &'static str {
        match self {
            Self::Models => "models",
            Self::Knowledge => "knowledge",
            Self::Prompts => "prompts",
            Self::Tools => "tools",
            Self::Skills => "skills",
        }
    }

    pub fn from_id(id: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|s| s.id() == id)
    }
}

/// An item of an area other than Chats: what its pane shows.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub enum AreaItem {
    /// Every note, searchable, in time groups (the notes list pane).
    AllNotes,
    Note(String),
    /// The artifacts the account's server keeps.
    Artifacts,
    Channel(String),
    /// A Hermes session, by its session id: its chat
    /// (`local:hermes_<id>`), in the chat pane.
    HermesSession(String),
    /// Hermes's Hidden Chats: the sessions hidden from every list.
    HermesHidden,
    /// A Bot Mode bot, by its profile name: its row opens its Bot Chat (a
    /// Hermes session), never a pane of its own.
    HermesBot(String),
    /// A Hermes Group Chat, by its room id: its pane.
    HermesRoom(String),
    /// Hermes's Scheduled Agents: its cron jobs, their runs and history.
    HermesJobs,
    /// What the Hermes connection in use can do: its skills, toolsets and
    /// MCP servers.
    HermesCapabilities,
    Workspace(WorkspaceSection),
    /// The workspace while the sections the account may manage are not
    /// known yet: its pane says so, then shows the one the row opens.
    WorkspaceSections,
    /// A terminal server, by its id.
    Terminal(String),
    /// The terminal page with no server to open: its pane says why (the
    /// servers are being read, could not be read, or none opens outside a
    /// chat), then shows the server once one can open.
    TerminalServers,
    Calendar,
    Automations,
}

impl AreaItem {
    pub fn area(&self) -> Area {
        match self {
            Self::AllNotes | Self::Note(_) => Area::Notes,
            Self::Artifacts => Area::Artifacts,
            Self::Channel(_) => Area::Channels,
            Self::HermesSession(_)
            | Self::HermesHidden
            | Self::HermesBot(_)
            | Self::HermesRoom(_)
            | Self::HermesJobs
            | Self::HermesCapabilities => Area::Hermes,
            Self::Workspace(_) | Self::WorkspaceSections => Area::Workspace,
            Self::Terminal(_) | Self::TerminalServers => Area::Terminal,
            Self::Calendar => Area::Calendar,
            Self::Automations => Area::Automations,
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Selection {
    /// A stored chat, by id.
    Chat(String),
    /// A chat that doesn't exist yet. A temporary chat is never saved.
    New { temporary: bool },
    /// An item of another area, shown in its own pane.
    Area(AreaItem),
}

impl Selection {
    /// The area it belongs to.
    pub fn area(&self) -> Area {
        match self {
            Self::Chat(_) | Self::New { .. } => Area::Chats,
            Self::Area(item) => item.area(),
        }
    }

    /// The chat pane shows it (a chat, a new one, or a Hermes session's
    /// chat).
    pub fn is_chat(&self) -> bool {
        matches!(
            self,
            Self::Chat(_) | Self::New { .. } | Self::Area(AreaItem::HermesSession(_))
        )
    }

    /// The chat the chat pane shows for it: a stored chat's id, or a Hermes
    /// session's `local:hermes_<id>`.
    pub fn chat_id(&self) -> Option<String> {
        match self {
            Self::Chat(id) => Some(id.clone()),
            Self::Area(AreaItem::HermesSession(session)) => Some(hermes_chat_id(session)),
            _ => None,
        }
    }
}

/// The chat a Hermes session opens as (the daemon's and the phone's id).
pub fn hermes_chat_id(session: &str) -> String {
    format!("local:hermes_{session}")
}

/// The Hermes session behind chat `chat_id`, if it is one.
pub fn hermes_session_of(chat_id: &str) -> Option<&str> {
    chat_id
        .strip_prefix("local:hermes_")
        .filter(|session| !session.is_empty())
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum NavigationEvent {
    /// The user picked another chat or item, or started a new chat.
    Changed(Selection),
}

/// A chat or item was asked to open, whether or not it already shows (the
/// palette, a link or a row choosing the chat on screen): the sidebar
/// shows its history's list for it. Not a step of navigation; that is
/// [`NavigationEvent::Changed`], which follows when it was not open.
#[derive(Clone, Debug, PartialEq)]
pub struct OpenRequested {
    pub selection: Selection,
    /// It already showed: no [`NavigationEvent::Changed`] follows.
    pub already_open: bool,
    /// A new chat was asked for, not the one shown to be temporary or not.
    pub new_chat: bool,
    /// It is for what comes from outside, which brings something with it.
    pub from_outside: bool,
}

/// The open Hermes chat was deleted, and a new chat shows in its place.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct HermesChatLeft;

/// How many steps Back remembers.
pub const HISTORY_LIMIT: usize = 64;

/// Where a new chat is made, and which one it is.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct NewChatPlace {
    /// Another one for each new chat shown. It stays as this one turns temporary
    /// or back, or is put in another folder.
    pub id: u64,
    pub folder: Option<String>,
    /// The folder new chats usually go to.
    pub usual: Option<String>,
    /// Whether this one goes there as they do, not put elsewhere.
    pub usually: bool,
}

pub struct NavigationStore {
    selection: Selection,
    /// The new chat shown, or shown next ([`NewChatPlace::id`]).
    new_chat: u64,
    /// The folder whose own new chat shows (its "New Chat in Folder"): what
    /// is written there is that folder's draft, not New Chat's.
    new_chat_folder: Option<String>,
    /// The folder the account wants its new chats in
    /// (`AppSettingsDto.newChatFolder`).
    usual_folder: Option<String>,
    /// Where this one new chat goes instead, or in no folder, as chosen at its
    /// message box.
    chosen_folder: Option<Option<String>>,
    /// What was shown before, oldest first (Back pops the last).
    back: Vec<Selection>,
    /// What Back left, most recent last (Forward pops it).
    forward: Vec<Selection>,
    /// The chat shown was asked for at its end ([`Self::open_at_end`]).
    at_end: bool,
}

impl Default for NavigationStore {
    fn default() -> Self {
        Self {
            selection: Selection::New { temporary: false },
            new_chat: 0,
            new_chat_folder: None,
            usual_folder: None,
            chosen_folder: None,
            back: vec![],
            forward: vec![],
            at_end: false,
        }
    }
}

impl EventEmitter<NavigationEvent> for NavigationStore {}
impl EventEmitter<OpenRequested> for NavigationStore {}
impl EventEmitter<HermesChatLeft> for NavigationStore {}

impl NavigationStore {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn selection(&self) -> &Selection {
        &self.selection
    }

    /// The open stored chat, if one is open.
    pub fn selected_chat(&self) -> Option<&str> {
        match &self.selection {
            Selection::Chat(id) => Some(id),
            Selection::New { .. } | Selection::Area(_) => None,
        }
    }

    /// The open item of another area, if one is open.
    pub fn selected_item(&self) -> Option<&AreaItem> {
        match &self.selection {
            Selection::Area(item) => Some(item),
            _ => None,
        }
    }

    /// Opens chat `id`. A Hermes session's chat opens as that session (the
    /// sidebar's Hermes row), whichever way it was reached: a new Hermes
    /// chat's first answer names its session.
    pub fn open(&mut self, id: impl Into<String>, cx: &mut Context<Self>) {
        let id = id.into();
        let selection = match hermes_session_of(&id) {
            Some(session) => Selection::Area(AreaItem::HermesSession(session.to_string())),
            None => Selection::Chat(id),
        };
        self.at_end = false;
        self.set(selection, cx);
    }

    /// [`Self::open`] from a link or a notification, which are about what is new in chat
    /// `id`: it is shown at its end, not where it was left.
    pub fn open_at_end(&mut self, id: impl Into<String>, cx: &mut Context<Self>) {
        self.open(id, cx);
        self.at_end = true;
    }

    pub fn is_at_end(&self) -> bool {
        self.at_end
    }

    /// [`Self::is_at_end`], once: the chat goes there only for that.
    pub fn take_at_end(&mut self) -> bool {
        std::mem::take(&mut self.at_end)
    }

    /// Shows `item` in its area's pane.
    pub fn open_item(&mut self, item: AreaItem, cx: &mut Context<Self>) {
        self.set(Selection::Area(item), cx);
    }

    /// Shows `item` in place of what shows: not a step of history (the
    /// Notes list column's arrows, passing notes on the way to one).
    pub fn show_in_place(&mut self, item: AreaItem, cx: &mut Context<Self>) {
        self.set_quietly(Selection::Area(item), cx);
    }

    pub fn new_chat(&mut self, temporary: bool, cx: &mut Context<Self>) {
        self.open_new_chat(temporary, false, cx);
    }

    /// A new chat in place of the open Hermes chat, which was deleted.
    pub fn leave_hermes_chat(&mut self, cx: &mut Context<Self>) {
        self.new_chat(false, cx);
        cx.emit(HermesChatLeft);
    }

    /// The new chat for what comes from outside: what came in before stays.
    pub fn new_chat_from_outside(&mut self, cx: &mut Context<Self>) {
        self.open_new_chat(false, true, cx);
    }

    fn open_new_chat(&mut self, temporary: bool, from_outside: bool, cx: &mut Context<Self>) {
        self.new_chat += 1;
        self.new_chat_folder = None;
        self.chosen_folder = None;
        self.open_as(Selection::New { temporary }, true, from_outside, cx);
        // Also over a new chat shown already: it is another one now. Those who
        // hear of the request make room for it first.
        cx.notify();
    }

    /// The new chat's Temporary switch: the same new chat, in the same
    /// folder, only temporary or not.
    pub fn set_new_chat_temporary(&mut self, temporary: bool, cx: &mut Context<Self>) {
        self.open_as(Selection::New { temporary }, false, false, cx);
    }

    /// A new chat that is filed in `folder_id` once it exists.
    pub fn new_chat_in_folder(&mut self, folder_id: String, cx: &mut Context<Self>) {
        self.set(Selection::New { temporary: false }, cx);
        self.new_chat += 1;
        self.new_chat_folder = Some(folder_id);
        self.chosen_folder = None;
        cx.notify();
    }

    /// Settings › Chats, or a folder's menu, sends new chats to `folder_id`.
    pub fn set_usual_folder(&mut self, folder_id: Option<String>, cx: &mut Context<Self>) {
        if self.usual_folder != folder_id {
            self.usual_folder = folder_id;
            cx.notify();
        }
    }

    pub fn usual_folder(&self) -> Option<&str> {
        self.usual_folder.as_deref()
    }

    /// Has the new chat shown go in `folder_id`, or in none. It stays the same
    /// new chat, with all that is in its message box.
    pub fn file_new_chat_in(&mut self, folder_id: Option<String>, cx: &mut Context<Self>) {
        self.chosen_folder = Some(folder_id);
        cx.notify();
    }

    /// The folder the new chat shown will be made in, and whether that is only
    /// where new chats usually go.
    pub fn filing_folder(&self) -> (Option<&str>, bool) {
        match (&self.chosen_folder, &self.new_chat_folder) {
            (Some(chosen), _) => (chosen.as_deref(), false),
            (None, Some(own)) => (Some(own), false),
            (None, None) => (self.usual_folder.as_deref(), true),
        }
    }

    pub fn new_chat_place(&self) -> NewChatPlace {
        let (folder, usually) = self.filing_folder();
        NewChatPlace {
            id: self.new_chat,
            folder: folder.map(str::to_string),
            usual: self.usual_folder.clone(),
            usually,
        }
    }

    /// The folder the new chat goes in, taken once (when it is created).
    pub fn take_new_chat_folder(&mut self) -> Option<String> {
        self.new_chat_folder.take()
    }

    /// The folder the new chat will go in.
    pub fn new_chat_folder(&self) -> Option<&str> {
        self.new_chat_folder.as_deref()
    }

    /// `route.remap`: the open chat keeps showing under its new id, and
    /// history's steps to it follow.
    pub fn on_remap(&mut self, from: &str, to: &str, cx: &mut Context<Self>) {
        if from == to {
            return;
        }
        // A stored chat, or a Hermes session's (Hermes moved its running
        // answer to another session). A new Hermes chat's first answer names
        // its session: the sidebar's row for it is selected from then on.
        let moved = |step: &Selection| step.chat_id().as_deref() == Some(from);
        let to = match hermes_session_of(to) {
            Some(session) => Selection::Area(AreaItem::HermesSession(session.to_string())),
            None => Selection::Chat(to.to_string()),
        };
        for step in self.back.iter_mut().chain(self.forward.iter_mut()) {
            if moved(step) {
                *step = to.clone();
            }
        }
        if moved(&self.selection) {
            self.selection = to;
            cx.notify();
        }
    }

    /// `from` is `to` now (a deleted note's draft kept as a new note): the
    /// selection and history's steps follow it. Not a step of history.
    pub fn replace_item(&mut self, from: &AreaItem, to: AreaItem, cx: &mut Context<Self>) {
        let (from, to) = (Selection::Area(from.clone()), Selection::Area(to));
        if from == to {
            return;
        }
        for step in self.back.iter_mut().chain(self.forward.iter_mut()) {
            if *step == from {
                *step = to.clone();
            }
        }
        if self.selection == from {
            self.selection = to.clone();
            self.announce(to, cx);
        }
    }

    /// Another account, or no account: nothing selected carries over, and
    /// neither does history.
    pub fn reset(&mut self, cx: &mut Context<Self>) {
        self.new_chat += 1;
        self.new_chat_folder = None;
        self.usual_folder = None;
        self.chosen_folder = None;
        self.back.clear();
        self.forward.clear();
        self.set_quietly(Selection::New { temporary: false }, cx);
        // Also where a new chat is shown already: it goes in none of these now.
        cx.notify();
    }

    /// Whether Back has somewhere to go that `usable` accepts.
    /// Whether Back has somewhere to go that `usable` accepts and is not
    /// what shows (the steps [`Self::go_back`] would take).
    pub fn can_go_back(&self, usable: impl Fn(&Selection) -> bool) -> bool {
        self.back
            .iter()
            .any(|step| usable(step) && *step != self.selection)
    }

    pub fn can_go_forward(&self, usable: impl Fn(&Selection) -> bool) -> bool {
        self.forward
            .iter()
            .any(|step| usable(step) && *step != self.selection)
    }

    /// Go › Back (⌘[): what was shown before, passing over steps `usable`
    /// refuses (an area this account cannot use any more).
    pub fn go_back(&mut self, usable: impl Fn(&Selection) -> bool, cx: &mut Context<Self>) {
        while let Some(step) = self.back.pop() {
            if usable(&step) && step != self.selection {
                let current = std::mem::replace(&mut self.selection, step.clone());
                self.forward.push(current);
                self.announce(step, cx);
                return;
            }
        }
    }

    /// Go › Forward (⌘]).
    pub fn go_forward(&mut self, usable: impl Fn(&Selection) -> bool, cx: &mut Context<Self>) {
        while let Some(step) = self.forward.pop() {
            if usable(&step) && step != self.selection {
                let current = std::mem::replace(&mut self.selection, step.clone());
                self.back.push(current);
                self.announce(step, cx);
                return;
            }
        }
    }

    fn set(&mut self, selection: Selection, cx: &mut Context<Self>) {
        let new_chat = matches!(selection, Selection::New { .. });
        self.open_as(selection, new_chat, false, cx);
    }

    fn open_as(
        &mut self,
        selection: Selection,
        new_chat: bool,
        from_outside: bool,
        cx: &mut Context<Self>,
    ) {
        cx.emit(OpenRequested {
            selection: selection.clone(),
            already_open: self.selection == selection,
            new_chat,
            from_outside,
        });
        if self.selection == selection {
            return;
        }
        let previous = std::mem::replace(&mut self.selection, selection.clone());
        self.back.push(previous);
        if self.back.len() > HISTORY_LIMIT {
            self.back.remove(0);
        }
        self.forward.clear();
        self.announce(selection, cx);
    }

    /// A change that is not a step of history (an account's reset).
    fn set_quietly(&mut self, selection: Selection, cx: &mut Context<Self>) {
        if self.selection == selection {
            return;
        }
        self.selection = selection.clone();
        self.announce(selection, cx);
    }

    fn announce(&mut self, selection: Selection, cx: &mut Context<Self>) {
        self.at_end = false;
        if !matches!(selection, Selection::New { .. }) {
            self.new_chat += 1;
            self.new_chat_folder = None;
            self.chosen_folder = None;
        }
        cx.emit(NavigationEvent::Changed(selection));
        cx.notify();
    }
}

#[cfg(test)]
mod tests {
    use std::cell::RefCell;
    use std::rc::Rc;

    use gpui_kit::{AppContext as _, TestAppContext};

    use super::*;

    #[gpui_kit::test]
    fn selection_changes_announce_once_and_remaps_follow_quietly(cx: &mut TestAppContext) {
        let store = cx.new(|_| NavigationStore::new());
        let seen = Rc::new(RefCell::new(vec![]));
        cx.update(|cx| {
            let seen = seen.clone();
            cx.subscribe(&store, move |_, e: &NavigationEvent, _| {
                seen.borrow_mut().push(e.clone())
            })
            .detach();
        });
        store.update(cx, |s, cx| {
            s.open("c1", cx);
            s.open("c1", cx);
            s.on_remap("c1", "c2", cx);
            s.on_remap("other", "c3", cx);
        });
        store.read_with(cx, |s, _| assert_eq!(s.selected_chat(), Some("c2")));
        store.update(cx, |s, cx| s.new_chat(true, cx));
        store.read_with(cx, |s, _| {
            assert_eq!(s.selection(), &Selection::New { temporary: true });
            assert_eq!(s.selected_chat(), None);
        });
        store.update(cx, |s, cx| s.reset(cx));
        // A reset forgets the folder a new chat was going to go in.
        store.update(cx, |s, cx| {
            s.new_chat_in_folder("folder-a".into(), cx);
            s.reset(cx);
        });
        store.read_with(cx, |s, _| assert_eq!(s.new_chat_folder(), None));
        assert_eq!(
            *seen.borrow(),
            vec![
                NavigationEvent::Changed(Selection::Chat("c1".into())),
                NavigationEvent::Changed(Selection::New { temporary: true }),
                NavigationEvent::Changed(Selection::New { temporary: false }),
            ]
        );
    }

    /// Where a new chat goes: as usual, as chosen for it alone, or in the
    /// folder it was started in. New Chat goes as usual again.
    #[gpui_kit::test]
    fn a_new_chat_goes_where_new_chats_go_unless_put_elsewhere(cx: &mut TestAppContext) {
        let store = cx.new(|_| NavigationStore::default());
        store.update(cx, |s, cx| {
            let filing = |s: &NavigationStore| s.filing_folder().0.map(str::to_string);
            s.set_usual_folder(Some("usual".into()), cx);
            assert_eq!(s.filing_folder(), (Some("usual"), true));
            s.file_new_chat_in(None, cx);
            assert_eq!(filing(s), None);
            s.set_new_chat_temporary(true, cx);
            assert_eq!(filing(s), None);
            s.new_chat(false, cx);
            assert_eq!(filing(s).as_deref(), Some("usual"));
            s.new_chat_in_folder("own".into(), cx);
            assert_eq!(s.filing_folder(), (Some("own"), false));
            s.open("c9", cx);
            s.new_chat(false, cx);
            assert_eq!(filing(s).as_deref(), Some("usual"));
            s.reset(cx);
            assert_eq!(filing(s), None);
        });
    }

    #[gpui_kit::test]
    fn back_and_forward_walk_what_was_shown_across_areas(cx: &mut TestAppContext) {
        let store = cx.new(|_| NavigationStore::new());
        let note = Selection::Area(AreaItem::Note("n1".into()));
        store.update(cx, |s, cx| {
            s.open("c1", cx);
            s.open_item(AreaItem::Note("n1".into()), cx);
            s.open_item(AreaItem::Workspace(WorkspaceSection::Prompts), cx);
        });
        let any = |_: &Selection| true;
        store.update(cx, |s, cx| {
            s.go_back(any, cx);
            assert_eq!(s.selection(), &note);
            assert_eq!(s.selection().area(), Area::Notes);
            assert!(!s.selection().is_chat());
            s.go_back(any, cx);
            assert_eq!(s.selected_chat(), Some("c1"));
            assert!(s.can_go_forward(any));
            s.go_forward(any, cx);
            assert_eq!(s.selection(), &note);
            // A new step drops what Forward held.
            s.open("c9", cx);
            assert!(!s.can_go_forward(any));
            // Steps an account can no longer use are passed over.
            s.go_back(|step| step.area() != Area::Notes, cx);
            assert_eq!(s.selected_chat(), Some("c1"));
        });
    }

    #[gpui_kit::test]
    fn remaps_rewrite_history_and_a_reset_forgets_it(cx: &mut TestAppContext) {
        let store = cx.new(|_| NavigationStore::new());
        store.update(cx, |s, cx| {
            s.open("local:1", cx);
            s.open_item(AreaItem::Calendar, cx);
            s.on_remap("local:1", "c42", cx);
            s.go_back(|_| true, cx);
            assert_eq!(s.selected_chat(), Some("c42"));
            s.reset(cx);
            assert!(!s.can_go_back(|_| true) && !s.can_go_forward(|_| true));
        });
        for area in Area::ALL {
            assert_eq!(Area::from_id(area.id()), Some(area));
        }
    }

    /// An item replaced by what the pane shows instead (a withdrawn
    /// workspace section) can leave a step equal to it: Back and Forward
    /// are offered only with somewhere else to go.
    #[gpui_kit::test]
    fn back_and_forward_are_offered_only_with_a_distinct_step(cx: &mut TestAppContext) {
        use WorkspaceSection::*;
        let store = cx.new(|_| NavigationStore::new());
        let any = |_: &Selection| true;
        store.update(cx, |s, cx| {
            s.open_item(AreaItem::Workspace(Tools), cx);
            s.open_item(AreaItem::Workspace(Models), cx);
            s.go_back(any, cx);
            // Tools withdrawn: the pane shows Models instead.
            s.replace_item(&AreaItem::Workspace(Tools), AreaItem::Workspace(Models), cx);
            assert!(!s.can_go_forward(any), "Forward to what shows");
            s.open_item(AreaItem::Calendar, cx);
            assert!(s.can_go_back(any));
        });
    }

    #[gpui_kit::test]
    fn a_hermes_chat_opens_as_its_session_in_the_chat_pane(cx: &mut TestAppContext) {
        let store = cx.new(|_| NavigationStore::new());
        store.update(cx, |s, cx| {
            s.open("local:hermes_s1", cx);
            let session = Selection::Area(AreaItem::HermesSession("s1".into()));
            assert_eq!(s.selection(), &session);
            assert!(s.selection().is_chat());
            assert_eq!(s.selection().area(), Area::Hermes);
            assert_eq!(s.selection().chat_id().as_deref(), Some("local:hermes_s1"));
            // Hidden Chats is a pane of its own.
            s.open_item(AreaItem::HermesHidden, cx);
            assert!(!s.selection().is_chat());
            // A new chat whose first answer names its session.
            s.open("local:new", cx);
            s.on_remap("local:new", "local:hermes_s2", cx);
            assert_eq!(
                s.selection(),
                &Selection::Area(AreaItem::HermesSession("s2".into()))
            );
        });
        assert_eq!(hermes_session_of("local:hermes_"), None);
        assert_eq!(hermes_chat_id("s3"), "local:hermes_s3");
    }

    /// Hermes continued a running answer in another session: the open
    /// session's chat moves to it, and so do Back's steps to it.
    #[gpui_kit::test]
    fn a_hermes_chat_moved_to_another_session_stays_open(cx: &mut TestAppContext) {
        let store = cx.new(|_| NavigationStore::new());
        store.update(cx, |s, cx| {
            s.open("local:hermes_s1", cx);
            s.open_item(AreaItem::Calendar, cx);
            s.open("local:hermes_s1", cx);
            s.on_remap("local:hermes_s1", "local:hermes_s2", cx);
            let moved = Selection::Area(AreaItem::HermesSession("s2".into()));
            assert_eq!(s.selection(), &moved);
            assert_eq!(s.selection().chat_id().as_deref(), Some("local:hermes_s2"));
            s.go_back(|_| true, cx);
            s.go_back(|_| true, cx);
            assert_eq!(s.selection(), &moved, "Back's step follows the chat");
        });
    }
}
