//! The sidebar's other areas: which ones the account can use, and what each
//! lists.
//!
//! * **Which areas.** [`visible_areas`] reads the active account's
//!   capabilities (`system.capabilities`, refetched on
//!   `capabilities.changed`), which the daemon takes from the core's own
//!   rule for the phone's tabs: Chats unless Hermes is the only backend,
//!   Hermes when it is on, Notes, the terminal and Channels on an Open
//!   WebUI server that has them, and the workspace sections, the calendar
//!   and scheduled tasks the account may use.
//! * **Lists**, for the areas shown: `notes.list` (pinned first, then
//!   recent) on `notes.changed`; `channels.list` (with unread counts) on
//!   `channels.changed`; `hermes.sessions` (pinned, conversations,
//!   archived) on `hermes.changed`, and when an answer in a Hermes chat
//!   ends (a new chat is a new session); `terminal.servers` when the area
//!   appears, and on any Open WebUI account, whose composer offers its
//!   terminals with or without the area. Everything is refetched after a
//!   reconnect or an event gap, and forgotten when the account changes.
//!   Nothing is patched locally.
//!
//! Hermes sessions never come in `chats.list` (their chats are the
//! daemon's `local:hermes_*` ids, which are not stored), so listing them
//! here lists them once.

use std::collections::{BTreeSet, HashMap};

use conduit_protocol::{
    Capabilities, ChannelSummary, Event, HermesMarkedAllRead, HermesSessionDto, HermesSessions,
    NoParams, NoteQuery, NoteSummary, RpcError, TerminalScope, TerminalServerDto, events, methods,
};
use gpui_kit::{App, AsyncApp, Context, Task, WeakEntity};

use super::Stores;
use super::connection::ConnectionEvent;
use super::navigation::{Area, WorkspaceSection};
use super::rpc::Rpc;
use super::session::{Backend, Route};

/// The areas `capabilities` lets the account use, in the sidebar's order.
pub fn visible_areas(capabilities: &Capabilities) -> Vec<Area> {
    Area::ALL
        .into_iter()
        .filter(|area| match area {
            Area::Chats => !capabilities.hermes_only,
            Area::Hermes => capabilities.hermes,
            Area::Notes => capabilities.notes,
            Area::Terminal => capabilities.terminal,
            Area::Channels => capabilities.channels,
            Area::Workspace => capabilities.workspace,
            Area::Calendar => capabilities.calendar,
            // As the phone offers them: with Settings' Advanced on.
            Area::Automations => capabilities.scheduled_tasks,
        })
        .collect()
}

/// The workspace sections the account may manage, in the workspace's order.
pub fn workspace_sections(capabilities: &Capabilities) -> Vec<WorkspaceSection> {
    WorkspaceSection::ALL
        .into_iter()
        .filter(|section| match section {
            WorkspaceSection::Models => capabilities.workspace_models,
            WorkspaceSection::Knowledge => capabilities.workspace_knowledge,
            WorkspaceSection::Prompts => capabilities.workspace_prompts,
            WorkspaceSection::Tools => capabilities.workspace_tools,
            WorkspaceSection::Skills => capabilities.workspace_skills,
        })
        .collect()
}

/// Whether `chat_id` is a Hermes session's chat (the daemon's
/// `local:hermes_<session>`).
pub fn is_hermes_chat(chat_id: &str) -> bool {
    chat_id
        .strip_prefix("local:hermes_")
        .is_some_and(|session| !session.is_empty())
}

/// The areas whose lists come from the daemon.
const LISTED: [Area; 4] = [Area::Notes, Area::Channels, Area::Hermes, Area::Terminal];

/// Mark All as Read on Hermes's side while it runs.
struct HermesMarkAll {
    /// The sessions unread when it began: they show as read until it
    /// answers.
    held: std::collections::HashSet<String>,
    /// The sessions marked unread here when it began (their dot shows while
    /// open): kept for those it could not mark.
    unread_here: std::collections::HashSet<String>,
}

#[derive(Default)]
pub struct AreasStore {
    rpc: Option<Rpc>,
    /// `None` until listed (for this account).
    pub notes: Option<Vec<NoteSummary>>,
    pub channels: Option<Vec<ChannelSummary>>,
    /// The account may make a channel (New Channel…).
    pub channels_can_create: bool,
    pub hermes: Option<HermesSessions>,
    /// Hermes's Hidden Chats, read when its pane opens: `None` until read,
    /// `Err` when the read failed.
    pub hermes_hidden: Option<Result<Vec<HermesSessionDto>, String>>,
    /// The Hidden Chats last listed, kept through a refresh that fails: an
    /// open hidden session is still found (its title, its More menu).
    hermes_hidden_known: Vec<HermesSessionDto>,
    /// Hermes sessions marked unread here: their dot shows even while they
    /// are open, until they are opened again.
    hermes_unread_here: std::collections::HashSet<String>,
    /// Mark All as Read on Hermes's side while it runs (one at a time).
    hermes_mark_all: Option<HermesMarkAll>,
    pub terminals: Option<Vec<TerminalServerDto>>,
    /// The areas whose list could not be read (and none is held): the
    /// sidebar offers Try Again instead of a loading line.
    pub failed: BTreeSet<Area>,
    /// When Hermes's conversations read last answered
    /// ([`super::answered_now`]), and whether with the list (what says the
    /// gateway answers now).
    pub hermes_answers: (u64, bool),
    /// The server chats send as `terminal_id` (`terminal.select`).
    pub terminal_selected: Option<String>,
    /// The areas whose lists are kept: those shown, and the terminals the
    /// composer offers.
    wanted: BTreeSet<Area>,
    /// Bumped whenever a list changes (the sidebar's rows cache).
    revision: u64,
    /// Bumped per account: answers for the previous one are dropped.
    generation: u64,
    fetches: HashMap<Area, Task<()>>,
    hidden_fetch: Option<Task<()>>,
    /// A Hidden Chats read is out (a failed one is not asked twice).
    hidden_out: bool,
    /// A `hermes.sessions` read is out.
    hermes_out: bool,
    /// Somebody asked for the one that is out, or for one it replaced.
    hermes_asked: bool,
}

impl AreasStore {
    pub fn new(rpc: Rpc) -> Self {
        Self {
            rpc: Some(rpc),
            ..Self::default()
        }
    }

    pub fn revision(&self) -> u64 {
        self.revision
    }

    /// A note the list holds.
    pub fn note(&self, id: &str) -> Option<&NoteSummary> {
        self.notes.iter().flatten().find(|n| n.id == id)
    }

    pub fn channel(&self, id: &str) -> Option<&ChannelSummary> {
        self.channels.iter().flatten().find(|c| c.id == id)
    }

    /// A Hermes session, listed, archived or hidden.
    pub fn hermes_session(&self, id: &str) -> Option<&HermesSessionDto> {
        self.hermes
            .iter()
            .flat_map(|h| h.sessions.iter().chain(h.archived.iter()))
            .chain(self.hermes_hidden_known.iter())
            .find(|s| s.id == id)
    }

    /// Session `id` is gone (deleted): not found through the Hidden Chats
    /// last listed either.
    pub fn forget_hermes_hidden(&mut self, id: &str) {
        self.hermes_hidden_known.retain(|s| s.id != id);
    }

    /// Session `id` was marked unread here (`true`), or read or opened
    /// again (`false`).
    pub fn hermes_marked_unread_here(&mut self, id: &str, unread: bool) {
        if unread {
            self.hermes_unread_here.insert(id.to_string());
        } else {
            self.hermes_unread_here.remove(id);
        }
    }

    /// Whether session `id` shows its unread dot while open: the gateway
    /// says it is unread, and it was marked so here.
    pub fn hermes_unread_while_open(&self, id: &str) -> bool {
        self.hermes_unread_here.contains(id)
    }

    /// The Hermes list as an action on a session answered it.
    pub fn adopt_hermes(&mut self, mut sessions: HermesSessions, cx: &mut Context<Self>) {
        self.hold_marking(&mut sessions);
        self.hermes = Some(sessions);
        self.failed.remove(&Area::Hermes);
        self.changed(cx);
    }

    fn hold_marking(&self, sessions: &mut HermesSessions) {
        let Some(mark) = &self.hermes_mark_all else {
            return;
        };
        for session in sessions
            .sessions
            .iter_mut()
            .chain(sessions.archived.iter_mut())
        {
            if mark.held.contains(&session.id) && session.unread == Some(true) {
                session.unread = Some(false);
            }
        }
    }

    /// Whether Mark All as Read on Hermes's side is out.
    pub fn marking_all_hermes(&self) -> bool {
        self.hermes_mark_all.is_some()
    }

    /// Mark All as Read on Hermes's side (`hermes.markAllRead`), one at a
    /// time (none while one is out). Every listed session's dot goes at once
    /// and stays gone through a list read meanwhile; the answer is the list
    /// then, where one the gateway would not mark has its dot again, and
    /// its mark of unread made here when it had one. Refused, every mark of
    /// unread made here comes back and the list is read again.
    pub fn mark_all_hermes_read(
        &mut self,
        cx: &mut Context<Self>,
    ) -> Option<Task<Result<HermesMarkedAllRead, RpcError>>> {
        if self.hermes_mark_all.is_some() {
            return None;
        }
        let rpc = self.rpc.clone()?;
        self.hermes_mark_all = Some(HermesMarkAll {
            held: self
                .hermes
                .iter()
                .flat_map(|h| h.sessions.iter().chain(h.archived.iter()))
                .filter(|s| s.unread == Some(true))
                .map(|s| s.id.clone())
                .collect(),
            unread_here: std::mem::take(&mut self.hermes_unread_here),
        });
        if let Some(mut sessions) = self.hermes.take() {
            self.hold_marking(&mut sessions);
            self.hermes = Some(sessions);
        }
        self.changed(cx);
        let generation = self.generation;
        let call = rpc.call::<methods::HermesMarkAllRead>(&NoParams);
        Some(
            cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
                let result = call.await;
                this.update(cx, |s, cx| {
                    if s.generation != generation {
                        return;
                    }
                    let Some(mark) = s.hermes_mark_all.take() else {
                        return;
                    };
                    match &result {
                        Ok(marked) => {
                            let still: Vec<&str> = marked
                                .sessions
                                .sessions
                                .iter()
                                .chain(marked.sessions.archived.iter())
                                .filter(|s| s.unread == Some(true))
                                .map(|s| s.id.as_str())
                                .collect();
                            for id in mark
                                .unread_here
                                .iter()
                                .filter(|id| still.contains(&id.as_str()))
                            {
                                s.hermes_unread_here.insert(id.clone());
                            }
                            s.adopt_hermes(marked.sessions.clone(), cx);
                        }
                        Err(e) => {
                            log::warn!("hermes.markAllRead: {e}");
                            s.hermes_unread_here.extend(mark.unread_here);
                            s.refresh(Area::Hermes, cx);
                        }
                    }
                })
                .ok();
                result
            }),
        )
    }

    /// Reads Hermes's Hidden Chats again (`hermes.hidden.list`).
    pub fn refresh_hermes_hidden(&mut self, cx: &mut Context<Self>) {
        let Some(rpc) = self.rpc.clone() else {
            return;
        };
        let generation = self.generation;
        let call = rpc.call::<methods::HermesHiddenList>(&NoParams);
        self.hidden_out = true;
        self.hidden_fetch = Some(cx.spawn(
            async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
                let result = call.await;
                this.update(cx, |s, cx| {
                    // The read kept is the only one that can answer.
                    s.hidden_out = false;
                    if s.generation != generation {
                        return;
                    }
                    s.hermes_hidden = Some(match result {
                        Ok(list) => {
                            s.hermes_hidden_known = list.sessions.clone();
                            Ok(list.sessions)
                        }
                        Err(e) => {
                            log::warn!("hermes.hidden.list: {e}");
                            Err(e.to_string())
                        }
                    });
                    s.changed(cx);
                })
                .ok();
            },
        ));
    }

    pub fn terminal(&self, id: &str) -> Option<&TerminalServerDto> {
        self.terminals.iter().flatten().find(|t| t.id == id)
    }

    /// Keeps the lists of `areas` from now on: lists each one new, and
    /// forgets the lists of those that went.
    pub fn set_wanted(&mut self, areas: &[Area], cx: &mut Context<Self>) {
        let next: BTreeSet<Area> = areas.iter().copied().collect();
        if next == self.wanted {
            return;
        }
        let added: Vec<Area> = next.difference(&self.wanted).copied().collect();
        let removed: Vec<Area> = self.wanted.difference(&next).copied().collect();
        self.wanted = next;
        for area in removed {
            self.fetches.remove(&area);
            self.clear(area);
        }
        for area in added {
            self.refresh(area, cx);
        }
        self.changed(cx);
    }

    fn clear(&mut self, area: Area) {
        self.failed.remove(&area);
        match area {
            Area::Notes => self.notes = None,
            Area::Channels => {
                self.channels = None;
                // One account's right: the next one's list says whether it
                // has it.
                self.channels_can_create = false;
            }
            Area::Hermes => {
                self.hermes = None;
                self.hermes_out = false;
                self.hermes_asked = false;
                self.hermes_hidden = None;
                self.hermes_hidden_known.clear();
                self.hermes_unread_here.clear();
            }
            Area::Terminal => {
                self.terminals = None;
                // The account's pick: the next account's list says its own.
                self.terminal_selected = None;
            }
            _ => {}
        }
    }

    /// Another account (or none): every list goes.
    pub fn reset(&mut self, cx: &mut Context<Self>) {
        self.generation += 1;
        self.hermes_mark_all = None;
        self.fetches.clear();
        self.wanted.clear();
        for area in LISTED {
            self.clear(area);
        }
        self.changed(cx);
    }

    /// Lists every area shown again.
    pub fn refresh_all(&mut self, cx: &mut Context<Self>) {
        for area in self.wanted.clone() {
            self.refresh(area, cx);
        }
    }

    /// The network came back, or the machine woke: the lists whose last
    /// read failed are read once more (Hidden Chats with them). A list
    /// that did not fail, or whose read is still out, is left alone.
    pub fn read_failed_again(&mut self, cx: &mut Context<Self>) {
        for area in self.failed.clone() {
            if area != Area::Hermes {
                self.read_list(area, cx);
            }
        }
        self.read_failed_hermes_again(false, cx);
    }

    /// The Archived row's own failure, which comes in a list that was read.
    fn archived_failed(&self) -> bool {
        self.hermes.as_ref().is_some_and(|h| h.archived_failed)
    }

    /// Whether Hermes's conversations, and the archived ones with them, are
    /// being read because somebody asked: neither's failure shows then. One
    /// read by itself (an event, the network's return) leaves it on screen,
    /// or it would come and go with each.
    pub fn hermes_asked(&self) -> bool {
        self.hermes_out && self.hermes_asked
    }

    /// Hermes's conversations are read once more when they, or the archived
    /// ones, could not be, and Hidden Chats when those could not, unless a
    /// read of them is out. `asked`: by somebody, who then waits for the
    /// one that is out too.
    pub fn read_failed_hermes_again(&mut self, asked: bool, cx: &mut Context<Self>) {
        if self.archived_failed() || self.failed.contains(&Area::Hermes) {
            if !self.hermes_out {
                self.read_list(Area::Hermes, cx);
            }
            if asked && self.hermes_out && !self.hermes_asked {
                self.hermes_asked = true;
                self.changed(cx);
            }
        }
        if matches!(self.hermes_hidden, Some(Err(_))) && !self.hidden_out {
            self.refresh_hermes_hidden(cx);
        }
    }

    /// Lists `area` again, if it is shown.
    pub fn refresh(&mut self, area: Area, cx: &mut Context<Self>) {
        // Hidden Chats, while its pane has been read, follows Hermes.
        if area == Area::Hermes && self.wanted.contains(&area) && self.hermes_hidden.is_some() {
            self.refresh_hermes_hidden(cx);
        }
        self.read_list(area, cx);
    }

    fn read_list(&mut self, area: Area, cx: &mut Context<Self>) {
        if !self.wanted.contains(&area) {
            return;
        }
        let Some(rpc) = self.rpc.clone() else {
            return;
        };
        // Hermes's stays until the answer ([`Self::hermes_asked`]).
        if area != Area::Hermes && self.failed.remove(&area) {
            self.changed(cx);
        }
        let generation = self.generation;
        let task = match area {
            Area::Notes => {
                let call = rpc.call::<methods::NotesList>(&NoteQuery::default());
                cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
                    let result = call.await;
                    this.update(cx, |s, cx| {
                        if s.generation == generation {
                            match result {
                                Ok(list) => s.notes = Some(list.notes),
                                Err(e) => {
                                    log::warn!("notes.list: {e}");
                                    s.failed.insert(Area::Notes);
                                }
                            }
                            s.changed(cx);
                        }
                    })
                    .ok();
                })
            }
            Area::Channels => {
                let call = rpc.call::<methods::ChannelsList>(&NoParams);
                cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
                    let result = call.await;
                    this.update(cx, |s, cx| {
                        if s.generation == generation {
                            match result {
                                Ok(list) => {
                                    s.channels_can_create = list.can_create;
                                    s.channels = Some(list.channels);
                                }
                                Err(e) => {
                                    log::warn!("channels.list: {e}");
                                    s.failed.insert(Area::Channels);
                                }
                            }
                            s.changed(cx);
                        }
                    })
                    .ok();
                })
            }
            Area::Hermes => {
                let call = rpc.call::<methods::HermesSessions>(&NoParams);
                self.hermes_out = true;
                cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
                    let result = call.await;
                    this.update(cx, |s, cx| {
                        // The read kept is the only one that can answer.
                        s.hermes_out = false;
                        s.hermes_asked = false;
                        if s.generation == generation {
                            s.hermes_answers = (super::answered_now(), result.is_ok());
                            match result {
                                Ok(mut sessions) => {
                                    s.hold_marking(&mut sessions);
                                    s.hermes = Some(sessions);
                                    s.failed.remove(&Area::Hermes);
                                }
                                Err(e) => {
                                    log::warn!("hermes.sessions: {e}");
                                    s.failed.insert(Area::Hermes);
                                }
                            }
                            s.changed(cx);
                        }
                    })
                    .ok();
                })
            }
            Area::Terminal => {
                let call = rpc.call::<methods::TerminalServers>(&TerminalScope::default());
                cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
                    let result = call.await;
                    this.update(cx, |s, cx| {
                        if s.generation == generation {
                            match result {
                                Ok(list) => {
                                    s.terminals = Some(list.servers);
                                    s.terminal_selected = list.selected_id;
                                }
                                Err(e) => {
                                    log::warn!("terminal.servers: {e}");
                                    s.failed.insert(Area::Terminal);
                                }
                            }
                            s.changed(cx);
                        }
                    })
                    .ok();
                })
            }
            // These areas load their lists in their own stores and panes.
            Area::Chats | Area::Workspace | Area::Calendar | Area::Automations => return,
        };
        self.fetches.insert(area, task);
    }

    /// The terminal servers and the selection, as `terminal.select`
    /// answered them.
    pub fn set_terminals(
        &mut self,
        servers: conduit_protocol::TerminalServers,
        cx: &mut Context<Self>,
    ) {
        // A list read asked before this answer is older: it must not put
        // the last pick back.
        self.fetches.remove(&Area::Terminal);
        // The list is read, whichever call brought it.
        self.failed.remove(&Area::Terminal);
        self.terminals = Some(servers.servers);
        self.terminal_selected = servers.selected_id;
        self.changed(cx);
    }

    fn changed(&mut self, cx: &mut Context<Self>) {
        self.revision += 1;
        cx.notify();
    }
}

/// Follows the daemon's events and the session for `stores.areas`.
pub fn wire(stores: &Stores, cx: &mut App) {
    stores.connection.update(cx, |c, _| {
        c.subscribe(
            "areas",
            &[
                events::NOTES_CHANGED,
                events::CHANNELS_CHANGED,
                events::HERMES_CHANGED,
                events::CAPABILITIES_CHANGED,
                events::TURN_FINISHED,
            ],
            vec![],
        )
    });
    {
        let s = stores.clone();
        cx.subscribe(&stores.connection, move |_, event, cx| {
            let area = match event {
                ConnectionEvent::Connected { .. } | ConnectionEvent::Gap => {
                    s.areas.update(cx, |a, cx| a.refresh_all(cx));
                    return;
                }
                ConnectionEvent::Daemon(event) => match event.as_ref() {
                    Event::NotesChanged(_) => Area::Notes,
                    Event::ChannelsChanged => Area::Channels,
                    Event::HermesChanged(_) => Area::Hermes,
                    Event::TurnFinished(done) if is_hermes_chat(&done.chat_id) => Area::Hermes,
                    // A terminal server comes and goes with the account's
                    // capabilities.
                    Event::CapabilitiesChanged => Area::Terminal,
                    _ => return,
                },
                _ => return,
            };
            s.areas.update(cx, |a, cx| a.refresh(area, cx));
        })
        .detach();
    }
    let last_account: std::rc::Rc<std::cell::RefCell<Option<Option<String>>>> = Default::default();
    let check = {
        let s = stores.clone();
        move |cx: &mut App| {
            let account = s
                .accounts
                .read(cx)
                .list
                .as_ref()
                .and_then(|l| l.active_account_id.clone());
            let changed = last_account
                .borrow()
                .as_ref()
                .is_some_and(|last| *last != account);
            *last_account.borrow_mut() = Some(account);
            if changed {
                s.areas.update(cx, |a, cx| a.reset(cx));
            }
            let session = s.session.read(cx);
            let wanted = if session.route(cx) == Route::Main {
                let mut wanted = visible_areas(&session.capabilities());
                // The composer offers Open WebUI's terminals in chats, also
                // when the Terminal area is hidden because each one needs a
                // saved chat.
                if session.backend(cx) == Some(Backend::OpenWebUi) {
                    wanted.push(Area::Terminal);
                }
                wanted
            } else {
                vec![]
            };
            s.areas.update(cx, |a, cx| a.set_wanted(&wanted, cx));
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
    use gpui_kit::{AppContext as _, Entity, TestAppContext};

    use super::*;
    use crate::stores::rpc::fake::FakeDaemon;

    fn note(id: &str, pinned: bool) -> NoteSummary {
        serde_json::from_value(serde_json::json!({
            "id": id, "title": id, "updatedAtMs": 1, "pinned": pinned,
        }))
        .unwrap()
    }

    #[test]
    fn areas_follow_the_capabilities_in_the_sidebars_order() {
        let open_webui = Capabilities {
            notes: true,
            channels: true,
            terminal: true,
            workspace: true,
            workspace_prompts: true,
            workspace_models: true,
            calendar: true,
            ..Default::default()
        };
        assert_eq!(
            visible_areas(&open_webui),
            [
                Area::Chats,
                Area::Notes,
                Area::Terminal,
                Area::Channels,
                Area::Workspace,
                Area::Calendar
            ]
        );
        assert_eq!(
            workspace_sections(&open_webui),
            [WorkspaceSection::Models, WorkspaceSection::Prompts]
        );
        let hermes_only = Capabilities {
            hermes: true,
            hermes_only: true,
            ..Default::default()
        };
        assert_eq!(visible_areas(&hermes_only), [Area::Hermes]);
        assert!(is_hermes_chat("local:hermes_s1"));
        assert!(!is_hermes_chat("local:hermes_") && !is_hermes_chat("c1"));
        assert_eq!(visible_areas(&Capabilities::default()), [Area::Chats]);
        // Scheduled tasks are offered with Settings' Advanced on, as on the
        // phone: the server allowing them is not enough.
        let tasks = |advanced: bool| Capabilities {
            automations: true,
            scheduled_tasks: advanced,
            ..Default::default()
        };
        assert_eq!(visible_areas(&tasks(false)), [Area::Chats]);
        assert_eq!(
            visible_areas(&tasks(true)),
            [Area::Chats, Area::Automations]
        );
    }

    #[gpui_kit::test]
    fn only_shown_areas_are_listed_and_a_reset_forgets_them(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::NotesList>(conduit_protocol::NoteList {
            notes: vec![note("pinned", true), note("recent", false)],
        });
        daemon.returns::<methods::ChannelsList>(conduit_protocol::ChannelList::default());
        let store = cx.new(|_| AreasStore::new(daemon.rpc()));
        store.update(cx, |s, cx| s.set_wanted(&[Area::Chats, Area::Notes], cx));
        cx.run_until_parked();
        store.read_with(cx, |s, _| {
            let ids: Vec<&str> = s.notes.iter().flatten().map(|n| n.id.as_str()).collect();
            assert_eq!(ids, ["pinned", "recent"]);
            assert!(s.note("recent").is_some());
            assert!(s.channels.is_none(), "channels are not shown");
        });
        assert!(daemon.calls::<methods::ChannelsList>().is_empty());
        // An event for a shown area lists it again; one for another does not.
        store.update(cx, |s, cx| {
            s.refresh(Area::Notes, cx);
            s.refresh(Area::Channels, cx);
        });
        cx.run_until_parked();
        assert_eq!(daemon.calls::<methods::NotesList>().len(), 2);
        assert!(daemon.calls::<methods::ChannelsList>().is_empty());
        // Notes hidden: their list goes.
        store.update(cx, |s, cx| s.set_wanted(&[Area::Chats], cx));
        store.read_with(cx, |s, _| assert!(s.notes.is_none()));
        store.update(cx, |s, cx| {
            s.set_wanted(&[Area::Channels], cx);
            s.reset(cx);
        });
        cx.run_until_parked();
        store.read_with(cx, |s, _| assert!(s.channels.is_none()));
    }
    /// A Hidden Chats refresh that fails says so in its pane, but the
    /// sessions it last listed are still found (an open hidden session's
    /// title and More menu).
    #[gpui_kit::test]
    fn a_failed_hidden_refresh_keeps_the_last_sessions_found(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let session: HermesSessionDto = serde_json::from_value(
            serde_json::json!({"id": "s1", "chatId": "local:hermes_s1", "title": "Tide tables"}),
        )
        .unwrap();
        daemon.once::<methods::HermesHiddenList>(Ok(HermesSessions {
            sessions: vec![session],
            ..Default::default()
        }));
        daemon.once::<methods::HermesHiddenList>(Err(conduit_daemon::protocol::error(
            "rpc.daemonUnavailable",
            "offline",
        )));
        let store = cx.new(|_| AreasStore::new(daemon.rpc()));
        store.update(cx, |s, cx| s.refresh_hermes_hidden(cx));
        cx.run_until_parked();
        store.read_with(cx, |s, _| assert!(s.hermes_session("s1").is_some()));
        store.update(cx, |s, cx| s.refresh_hermes_hidden(cx));
        cx.run_until_parked();
        store.read_with(cx, |s, _| {
            assert!(
                matches!(s.hermes_hidden, Some(Err(_))),
                "the pane says the list failed"
            );
            assert_eq!(
                s.hermes_session("s1").map(|h| h.title.as_str()),
                Some("Tide tables"),
                "a failed refresh lost the hidden session"
            );
        });
        // Another account: nothing of the last one's is found.
        store.update(cx, |s, cx| s.reset(cx));
        store.read_with(cx, |s, _| assert!(s.hermes_session("s1").is_none()));
    }

    /// New Channel is one account's right: the next account's channels
    /// list says whether it has it, and until then it is not offered.
    #[gpui_kit::test]
    fn another_account_is_offered_no_new_channel_before_its_list(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.once::<methods::ChannelsList>(Ok(conduit_protocol::ChannelList {
            enabled: true,
            can_create: true,
            ..Default::default()
        }));
        daemon.once::<methods::ChannelsList>(Err(conduit_daemon::protocol::error(
            "rpc.daemonUnavailable",
            "offline",
        )));
        let store = cx.new(|_| AreasStore::new(daemon.rpc()));
        store.update(cx, |s, cx| s.set_wanted(&[Area::Channels], cx));
        cx.run_until_parked();
        store.read_with(cx, |s, _| assert!(s.channels_can_create));
        // Another account: its first list fails.
        store.update(cx, |s, cx| {
            s.reset(cx);
            s.set_wanted(&[Area::Channels], cx);
        });
        store.read_with(cx, |s, _| {
            assert!(
                !s.channels_can_create,
                "the last account's New Channel was offered"
            )
        });
        cx.run_until_parked();
        store.read_with(cx, |s, _| assert!(!s.channels_can_create));
    }

    #[gpui_kit::test]
    fn a_list_that_fails_says_so_until_it_is_asked_again(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.once::<methods::NotesList>(Err(conduit_daemon::protocol::error(
            "rpc.daemonUnavailable",
            "offline",
        )));
        daemon.returns::<methods::NotesList>(conduit_protocol::NoteList {
            notes: vec![note("n1", false)],
        });
        let store = cx.new(|_| AreasStore::new(daemon.rpc()));
        store.update(cx, |s, cx| s.set_wanted(&[Area::Chats, Area::Notes], cx));
        cx.run_until_parked();
        store.read_with(cx, |s, _| {
            assert!(s.notes.is_none());
            assert!(
                s.failed.contains(&Area::Notes),
                "a failed list is not loading"
            );
        });
        // Try Again: loading while asked, then the list.
        store.update(cx, |s, cx| s.refresh(Area::Notes, cx));
        store.read_with(cx, |s, _| assert!(s.failed.is_empty()));
        cx.run_until_parked();
        store.read_with(cx, |s, _| {
            assert_eq!(s.notes.as_ref().map(Vec::len), Some(1));
            assert!(s.failed.is_empty());
        });
    }

    /// An Open WebUI account whose every terminal needs a saved chat (Open
    /// WebUI 0.13.4's chat-scoped templates) has no Terminal area, since the
    /// page opens terminals outside any chat. Its chats still get them: a
    /// saved chat is offered them, a new one is not.
    #[gpui_kit::test]
    fn chats_are_offered_terminals_the_hidden_terminal_area_cannot_open(cx: &mut TestAppContext) {
        use crate::stores::Stores;
        use crate::stores::accounts::tests::{account, list};
        use crate::stores::session::tests::{auth, handshake, request};
        use crate::views::terminal::chat::offered;

        let daemon = FakeDaemon::new();
        daemon.returns::<methods::AccountsList>(list(vec![account("a", "Avery", true, true)]));
        daemon
            .returns::<methods::AuthStatus>(auth(conduit_protocol::AuthPhase::Authenticated, true));
        daemon
            .on::<methods::SystemHandshake>(|_| Ok(serde_json::json!({"needsOnboarding": false})));
        daemon.returns::<methods::SystemCapabilities>(Capabilities {
            notes: true,
            ..Default::default()
        });
        daemon.returns::<methods::TerminalServers>(conduit_protocol::TerminalServers {
            servers: vec![TerminalServerDto {
                id: "per-chat".into(),
                name: "Chat bench".into(),
                kind: "system".into(),
                requires_saved_chat: true,
                device: false,
            }],
            selected_id: None,
        });
        let temp = crate::temp_dir_for_test();
        let scratch = temp.path().to_path_buf();
        let stores = cx.update(|cx| {
            let stores = Stores::for_test(daemon.rpc(), &scratch, cx);
            wire(&stores, cx);
            stores
        });
        stores
            .session
            .update(cx, |s, cx| s.on_connected(&handshake(None), request(), cx));
        cx.run_until_parked();

        let capabilities = stores.session.read_with(cx, |s, cx| {
            assert_eq!(s.route(cx), Route::Main);
            s.capabilities()
        });
        assert_eq!(
            visible_areas(&capabilities),
            [Area::Chats, Area::Notes],
            "the Terminal area was shown, but it can open none of these terminals"
        );
        stores.areas.read_with(cx, |a, _| {
            let servers = a.terminals.as_deref().unwrap_or_default();
            let selected = a.terminal_selected.as_deref();
            assert_eq!(
                offered(servers, selected, Some("chat-harbour")),
                [(
                    "per-chat".to_string(),
                    "Chat bench".to_string(),
                    false,
                    false
                )],
                "a saved chat was offered none of the account's terminals"
            );
            assert!(
                offered(servers, selected, None).is_empty(),
                "a new chat was offered a terminal that needs a saved chat"
            );
        });
    }

    fn servers(selected: &str) -> conduit_protocol::TerminalServers {
        serde_json::from_value(serde_json::json!({
            "servers": [
                {"id": "box", "name": "Workbench", "kind": "system"},
                {"id": "lab", "name": "Lab", "kind": "system"},
            ],
            "selectedId": selected,
        }))
        .unwrap()
    }

    /// Another account: the terminal chats send goes with the list, and a
    /// `terminal.select` answer is not undone by a list read asked before it.
    #[gpui_kit::test]
    fn the_terminal_selection_is_the_accounts_and_the_newest(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::TerminalServers>(servers("box"));
        let store = cx.new(|_| AreasStore::new(daemon.rpc()));
        store.update(cx, |s, cx| s.set_wanted(&[Area::Chats, Area::Terminal], cx));
        cx.run_until_parked();
        store.read_with(cx, |s, _| {
            assert_eq!(s.terminal_selected.as_deref(), Some("box"))
        });

        store.update(cx, |s, cx| s.reset(cx));
        store.read_with(cx, |s, _| {
            assert_eq!(
                s.terminal_selected, None,
                "the last account's terminal outlived its list"
            )
        });

        let older = daemon.hold::<methods::TerminalServers>();
        store.update(cx, |s, cx| s.set_wanted(&[Area::Chats, Area::Terminal], cx));
        cx.run_until_parked();
        store.update(cx, |s, cx| s.set_terminals(servers("lab"), cx));
        drop(older);
        cx.run_until_parked();
        store.read_with(cx, |s, _| {
            assert_eq!(
                s.terminal_selected.as_deref(),
                Some("lab"),
                "a list read asked before the pick undid it"
            )
        });
        // A read that failed, then a pick's answer with the list: the list
        // is read after all (the Terminal page must not say otherwise).
        store.update(cx, |s, _| {
            s.failed.insert(Area::Terminal);
        });
        store.update(cx, |s, cx| s.set_terminals(servers("lab"), cx));
        store.read_with(cx, |s, _| {
            assert!(
                !s.failed.contains(&Area::Terminal),
                "a list answered by a pick still reads as failed"
            )
        });
    }

    use crate::stores::event_tests::{offline_then_online, over_network, unreachable};
    use crate::views::sidebar_model::AreaHint;

    fn sessions(titles: &[&str]) -> HermesSessions {
        HermesSessions {
            sessions: titles
                .iter()
                .enumerate()
                .map(|(i, title)| {
                    serde_json::from_value(serde_json::json!({
                        "id": format!("s{i}"),
                        "chatId": format!("local:hermes_s{i}"),
                        "title": title,
                    }))
                    .unwrap()
                })
                .collect(),
            ..Default::default()
        }
    }

    fn unread_list(unread: [bool; 2]) -> HermesSessions {
        let mut list = sessions(&["Kite repairs", "Tide tables"]);
        for (session, unread) in list.sessions.iter_mut().zip(unread) {
            session.unread = Some(unread);
        }
        list
    }

    fn dots(store: &Entity<AreasStore>, cx: &mut TestAppContext) -> Vec<Option<bool>> {
        store.read_with(cx, |a, _| {
            a.hermes
                .iter()
                .flat_map(|h| h.sessions.iter())
                .map(|s| s.unread)
                .collect()
        })
    }

    /// Mark All as Read: the dots go at once, a list read while the daemon
    /// marks them does not bring them back, and the answer is the list then
    /// (a session the gateway would not mark keeps its dot).
    #[gpui_kit::test]
    fn mark_all_hermes_read_clears_the_dots_at_once_and_keeps_them_cleared(
        cx: &mut TestAppContext,
    ) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::HermesMarkAllRead>(HermesMarkedAllRead {
            sessions: unread_list([false, true]),
            not_marked: 1,
        });
        let store = cx.new(|_| AreasStore::new(daemon.rpc()));
        store.update(cx, |a, cx| a.adopt_hermes(unread_list([true, true]), cx));
        let held = daemon.hold::<methods::HermesMarkAllRead>();
        let task = store
            .update(cx, |a, cx| a.mark_all_hermes_read(cx))
            .expect("a call");
        cx.run_until_parked();
        assert_eq!(dots(&store, cx), [Some(false), Some(false)], "at once");

        store.update(cx, |a, cx| a.adopt_hermes(unread_list([true, true]), cx));
        assert_eq!(
            dots(&store, cx),
            [Some(false), Some(false)],
            "a read meanwhile"
        );

        held.release();
        let marked = cx.foreground_executor().block_test(task).expect("answered");
        assert_eq!(marked.not_marked, 1);
        assert_eq!(dots(&store, cx), [Some(false), Some(true)], "the answer");
        assert_eq!(daemon.calls::<methods::HermesMarkAllRead>().len(), 1);
    }

    /// A session marked unread here (its dot shows while it is open) that
    /// the gateway would not mark read keeps that mark after Mark All as
    /// Read, and so does every one when the whole call is refused.
    #[gpui_kit::test]
    fn a_session_marked_unread_here_and_refused_keeps_its_dot_while_open(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.once::<methods::HermesMarkAllRead>(Ok(HermesMarkedAllRead {
            sessions: unread_list([false, true]),
            not_marked: 1,
        }));
        daemon.once::<methods::HermesMarkAllRead>(Err(unreachable()));
        daemon.returns::<methods::HermesSessions>(unread_list([true, true]));
        let store = cx.new(|_| AreasStore::new(daemon.rpc()));
        store.update(cx, |a, cx| {
            a.adopt_hermes(unread_list([true, true]), cx);
            a.hermes_marked_unread_here("s0", true);
            a.hermes_marked_unread_here("s1", true);
        });
        for refused in ["s1 refused", "the call refused"] {
            let task = store
                .update(cx, |a, cx| a.mark_all_hermes_read(cx))
                .expect("a call");
            cx.run_until_parked();
            let _ = cx.foreground_executor().block_test(task);
            cx.run_until_parked();
            store.read_with(cx, |a, _| {
                assert!(a.hermes_unread_while_open("s1"), "{refused}: s1");
            });
        }
        store.read_with(cx, |a, _| {
            assert!(!a.hermes_unread_while_open("s0"), "s0 was marked read");
        });
    }

    /// One Mark All as Read at a time: a second press while one is out
    /// sends nothing, and the first one's holds stand until it answers.
    #[gpui_kit::test]
    fn a_second_mark_all_while_one_is_out_sends_nothing(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::HermesMarkAllRead>(HermesMarkedAllRead {
            sessions: unread_list([false, false]),
            not_marked: 0,
        });
        let store = cx.new(|_| AreasStore::new(daemon.rpc()));
        store.update(cx, |a, cx| a.adopt_hermes(unread_list([true, false]), cx));
        let held = daemon.hold::<methods::HermesMarkAllRead>();
        let first = store
            .update(cx, |a, cx| a.mark_all_hermes_read(cx))
            .expect("a call");
        store.update(cx, |a, cx| a.adopt_hermes(unread_list([true, true]), cx));
        let second = store.update(cx, |a, cx| a.mark_all_hermes_read(cx));
        assert!(second.is_none(), "a second call");
        cx.run_until_parked();
        assert_eq!(daemon.calls::<methods::HermesMarkAllRead>().len(), 1);
        assert_eq!(dots(&store, cx)[0], Some(false), "the first one's hold");
        held.release();
        let _ = cx.foreground_executor().block_test(first);
        assert_eq!(dots(&store, cx), [Some(false), Some(false)]);
    }

    /// The Hermes list could not be read (the gateway was out of reach):
    /// when the network comes back it is read once more and shows its rows.
    /// A list that did not fail is not read again, and an online report
    /// with no offline before it reads nothing.
    #[gpui_kit::test]
    fn a_failed_list_is_read_again_once_when_the_network_returns(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.once::<methods::HermesSessions>(Err(unreachable()));
        daemon.returns::<methods::HermesSessions>(sessions(&["Kite repairs"]));
        daemon.returns::<methods::NotesList>(conduit_protocol::NoteList {
            notes: vec![note("n1", false)],
        });
        let (stores, _scratch) = over_network(&daemon, cx);
        stores.connection.update(cx, |c, cx| c.set_online(true, cx));
        stores
            .areas
            .update(cx, |a, cx| a.set_wanted(&[Area::Hermes, Area::Notes], cx));
        cx.run_until_parked();
        stores.areas.read_with(cx, |a, _| {
            assert!(a.failed.contains(&Area::Hermes));
            assert!(a.hermes.is_none());
        });

        offline_then_online(&stores, cx);
        assert_eq!(
            daemon.calls::<methods::HermesSessions>().len(),
            2,
            "the failed Hermes list was not read again when the network came back"
        );
        stores.areas.read_with(cx, |a, _| {
            assert!(a.failed.is_empty());
            let titles: Vec<&str> = a
                .hermes
                .iter()
                .flat_map(|h| h.sessions.iter())
                .map(|s| s.title.as_str())
                .collect();
            assert_eq!(titles, ["Kite repairs"]);
        });
        assert_eq!(
            daemon.calls::<methods::NotesList>().len(),
            1,
            "a list that had not failed was read again"
        );

        // Online again with no offline between: nothing is read.
        stores.connection.update(cx, |c, cx| c.set_online(true, cx));
        cx.run_until_parked();
        assert_eq!(daemon.calls::<methods::HermesSessions>().len(), 2);
    }

    /// Sync Now with Hermes alone, its gateway out of reach at first (SB7):
    /// the press reads Hermes's list again and it shows its rows. Every list
    /// shown is read once per press, failed or not.
    #[gpui_kit::test]
    fn sync_now_reads_every_shown_list_hermess_too(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.once::<methods::HermesSessions>(Err(unreachable()));
        daemon.returns::<methods::HermesSessions>(sessions(&["Kite repairs"]));
        daemon.returns::<methods::NotesList>(conduit_protocol::NoteList {
            notes: vec![note("n1", false)],
        });
        let (stores, _scratch) = over_network(&daemon, cx);
        stores
            .areas
            .update(cx, |a, cx| a.set_wanted(&[Area::Hermes, Area::Notes], cx));
        cx.run_until_parked();
        assert!(
            stores
                .areas
                .read_with(cx, |a, _| a.failed.contains(&Area::Hermes))
        );

        cx.update(|cx| stores.sync_now(cx));
        cx.run_until_parked();
        assert_eq!(
            daemon.calls::<methods::HermesSessions>().len(),
            2,
            "Sync Now did not read Hermes's list again"
        );
        assert!(daemon.calls::<methods::ModelsRefresh>()[0]["asked"] == true);
        // The chats by a pull the daemon never holds back.
        assert_eq!(daemon.calls::<methods::ChatsRefresh>().len(), 1);
        stores.areas.read_with(cx, |a, _| {
            assert!(a.failed.is_empty(), "Hermes's list still reads as failed");
            assert_eq!(a.hermes.as_ref().map(|h| h.sessions.len()), Some(1));
        });
        assert_eq!(
            daemon.calls::<methods::NotesList>().len(),
            2,
            "Notes was not read again"
        );
    }

    /// One read per list per return of the network: a read that fails
    /// again says so and waits; a read already out is not asked twice.
    #[gpui_kit::test]
    fn the_network_returning_asks_once_and_never_beside_a_read_out(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.once::<methods::ChannelsList>(Err(unreachable()));
        daemon.once::<methods::ChannelsList>(Err(unreachable()));
        daemon.returns::<methods::ChannelsList>(conduit_protocol::ChannelList::default());
        let (stores, _scratch) = over_network(&daemon, cx);
        stores
            .areas
            .update(cx, |a, cx| a.set_wanted(&[Area::Channels], cx));
        cx.run_until_parked();

        offline_then_online(&stores, cx);
        assert_eq!(daemon.calls::<methods::ChannelsList>().len(), 2);
        stores.areas.read_with(cx, |a, _| {
            assert!(
                a.failed.contains(&Area::Channels),
                "a read that failed again must say so"
            )
        });

        // Try Again is out when the network returns: no second read.
        let held = daemon.hold::<methods::ChannelsList>();
        stores
            .areas
            .update(cx, |a, cx| a.refresh(Area::Channels, cx));
        cx.run_until_parked();
        offline_then_online(&stores, cx);
        assert_eq!(
            daemon.calls::<methods::ChannelsList>().len(),
            3,
            "a read already out was asked again"
        );
        drop(held);
        cx.run_until_parked();
        stores.areas.read_with(cx, |a, _| {
            assert!(a.failed.is_empty());
            assert!(a.channels.is_some());
        });
    }

    /// Another account between the failure and the network's return: the
    /// last account's failed list is not read into the new one; only what
    /// the new account itself failed to read is.
    #[gpui_kit::test]
    fn another_account_before_the_network_returns_reads_only_its_own(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.once::<methods::HermesSessions>(Err(unreachable()));
        daemon.returns::<methods::HermesSessions>(sessions(&["Orchard log"]));
        daemon.once::<methods::NotesList>(Err(unreachable()));
        daemon.returns::<methods::NotesList>(conduit_protocol::NoteList {
            notes: vec![note("n1", false)],
        });
        let (stores, _scratch) = over_network(&daemon, cx);
        stores
            .areas
            .update(cx, |a, cx| a.set_wanted(&[Area::Hermes], cx));
        cx.run_until_parked();
        // Another account, without Hermes; its notes fail too.
        stores.areas.update(cx, |a, cx| {
            a.reset(cx);
            a.set_wanted(&[Area::Notes], cx);
        });
        cx.run_until_parked();

        offline_then_online(&stores, cx);
        assert_eq!(
            daemon.calls::<methods::HermesSessions>().len(),
            1,
            "the last account's Hermes list was read again"
        );
        assert_eq!(daemon.calls::<methods::NotesList>().len(), 2);
        stores.areas.read_with(cx, |a, _| {
            assert!(a.hermes.is_none());
            assert_eq!(a.notes.as_ref().map(Vec::len), Some(1));
        });
    }

    /// Hidden Chats that failed are read again with the network; the
    /// Hermes list, which did not fail, is not.
    #[gpui_kit::test]
    fn failed_hidden_chats_are_read_again_when_the_network_returns(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::HermesSessions>(sessions(&["Kite repairs"]));
        daemon.once::<methods::HermesHiddenList>(Err(unreachable()));
        daemon.returns::<methods::HermesHiddenList>(sessions(&["Quiet notes"]));
        let (stores, _scratch) = over_network(&daemon, cx);
        stores.areas.update(cx, |a, cx| {
            a.set_wanted(&[Area::Hermes], cx);
            a.refresh_hermes_hidden(cx);
        });
        cx.run_until_parked();
        stores
            .areas
            .read_with(cx, |a, _| assert!(matches!(a.hermes_hidden, Some(Err(_)))));

        offline_then_online(&stores, cx);
        stores.areas.read_with(cx, |a, _| {
            let hidden: Vec<&str> = match &a.hermes_hidden {
                Some(Ok(list)) => list.iter().map(|s| s.title.as_str()).collect(),
                other => panic!("Hidden Chats were not read again: {other:?}"),
            };
            assert_eq!(hidden, ["Quiet notes"]);
        });
        assert_eq!(daemon.calls::<methods::HermesSessions>().len(), 1);
    }

    /// Try Again on Hermes's message, and its lists looked at anew, read
    /// failed Hidden Chats too, and leave those that were read alone.
    #[gpui_kit::test]
    fn trying_hermes_again_reads_failed_hidden_chats_too(cx: &mut TestAppContext) {
        for looked_at in [false, true] {
            let daemon = FakeDaemon::new();
            daemon.once::<methods::HermesSessions>(Err(unreachable()));
            daemon.returns::<methods::HermesSessions>(sessions(&["Kite repairs"]));
            daemon.once::<methods::HermesHiddenList>(Err(unreachable()));
            daemon.returns::<methods::HermesHiddenList>(sessions(&["Quiet notes"]));
            let (stores, _scratch) = over_network(&daemon, cx);
            stores.areas.update(cx, |a, cx| {
                a.set_wanted(&[Area::Hermes], cx);
                a.refresh_hermes_hidden(cx);
            });
            cx.run_until_parked();

            for _ in 0..2 {
                cx.update(|cx| match looked_at {
                    true => stores.look_at_hermes(cx),
                    false => stores.try_area_again(Area::Hermes, AreaHint::Failed, cx),
                });
                cx.run_until_parked();
                stores.areas.read_with(cx, |a, _| {
                    assert!(a.failed.is_empty());
                    assert!(
                        matches!(&a.hermes_hidden, Some(Ok(list)) if list.len() == 1),
                        "{:?}",
                        a.hermes_hidden
                    );
                });
                assert_eq!(daemon.calls::<methods::HermesSessions>().len(), 2);
                assert_eq!(daemon.calls::<methods::HermesHiddenList>().len(), 2);
            }
        }
    }

    /// The machine woke (and the network monitor said nothing): what
    /// failed is read again then too. Woken while known to be offline,
    /// nothing is read; the network's return reads it.
    #[gpui_kit::test]
    fn waking_reads_a_failed_list_again_unless_offline(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.once::<methods::HermesSessions>(Err(unreachable()));
        daemon.once::<methods::HermesSessions>(Err(unreachable()));
        daemon.returns::<methods::HermesSessions>(sessions(&["Kite repairs"]));
        let (stores, _scratch) = over_network(&daemon, cx);
        stores.connection.update(cx, |c, cx| c.set_online(true, cx));
        stores
            .areas
            .update(cx, |a, cx| a.set_wanted(&[Area::Hermes], cx));
        cx.run_until_parked();

        stores.connection.update(cx, |c, cx| c.woke(cx));
        cx.run_until_parked();
        assert_eq!(
            daemon.calls::<methods::HermesSessions>().len(),
            2,
            "the failed list was not read again after wake"
        );
        stores
            .areas
            .read_with(cx, |a, _| assert!(a.failed.contains(&Area::Hermes)));

        stores
            .connection
            .update(cx, |c, cx| c.set_online(false, cx));
        cx.run_until_parked();
        stores.connection.update(cx, |c, cx| c.woke(cx));
        cx.run_until_parked();
        assert_eq!(
            daemon.calls::<methods::HermesSessions>().len(),
            2,
            "a wake while offline read the list"
        );

        stores.connection.update(cx, |c, cx| c.set_online(true, cx));
        cx.run_until_parked();
        assert_eq!(daemon.calls::<methods::HermesSessions>().len(), 3);
        stores
            .areas
            .read_with(cx, |a, _| assert!(a.hermes.is_some()));
    }

    /// The Hermes list failed and Hidden Chats were read: on the network's
    /// return only the Hermes list is read. Both failed: each is read once.
    /// Hidden Chats still being read: not asked again.
    #[gpui_kit::test]
    fn hermes_and_hidden_chats_are_read_again_each_on_its_own(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.once::<methods::HermesSessions>(Err(unreachable()));
        daemon.returns::<methods::HermesSessions>(sessions(&["Kite repairs"]));
        daemon.returns::<methods::HermesHiddenList>(sessions(&["Quiet notes"]));
        let (stores, _scratch) = over_network(&daemon, cx);
        stores
            .areas
            .update(cx, |a, cx| a.set_wanted(&[Area::Hermes], cx));
        cx.run_until_parked();
        stores.areas.update(cx, |a, cx| a.refresh_hermes_hidden(cx));
        cx.run_until_parked();
        offline_then_online(&stores, cx);
        assert_eq!(daemon.calls::<methods::HermesSessions>().len(), 2);
        assert_eq!(
            daemon.calls::<methods::HermesHiddenList>().len(),
            1,
            "Hidden Chats, which had been read, were read again"
        );

        // Both fail: each is read once.
        daemon.once::<methods::HermesSessions>(Err(unreachable()));
        daemon.once::<methods::HermesHiddenList>(Err(unreachable()));
        stores.areas.update(cx, |a, cx| a.refresh(Area::Hermes, cx));
        cx.run_until_parked();
        stores.areas.read_with(cx, |a, _| {
            assert!(a.failed.contains(&Area::Hermes));
            assert!(matches!(a.hermes_hidden, Some(Err(_))));
        });
        offline_then_online(&stores, cx);
        assert_eq!(daemon.calls::<methods::HermesSessions>().len(), 4);
        assert_eq!(daemon.calls::<methods::HermesHiddenList>().len(), 3);

        // Hidden Chats failed again, and a read of them is out when the
        // network comes back: it is not asked twice.
        daemon.once::<methods::HermesHiddenList>(Err(unreachable()));
        stores.areas.update(cx, |a, cx| a.refresh_hermes_hidden(cx));
        cx.run_until_parked();
        let held = daemon.hold::<methods::HermesHiddenList>();
        stores.areas.update(cx, |a, cx| a.refresh_hermes_hidden(cx));
        cx.run_until_parked();
        offline_then_online(&stores, cx);
        assert_eq!(
            daemon.calls::<methods::HermesHiddenList>().len(),
            5,
            "Hidden Chats being read were asked again"
        );
        drop(held);
        cx.run_until_parked();
    }

    /// The conversations were read but the Archived row could not be (the
    /// daemon says so in the list): the list is read again on the
    /// network's return.
    #[gpui_kit::test]
    fn a_list_whose_archived_row_failed_is_read_again(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.once::<methods::HermesSessions>(Ok(HermesSessions {
            archived_failed: true,
            ..sessions(&["Kite repairs"])
        }));
        daemon.returns::<methods::HermesSessions>(sessions(&["Kite repairs"]));
        let (stores, _scratch) = over_network(&daemon, cx);
        stores
            .areas
            .update(cx, |a, cx| a.set_wanted(&[Area::Hermes], cx));
        cx.run_until_parked();
        offline_then_online(&stores, cx);
        assert_eq!(
            daemon.calls::<methods::HermesSessions>().len(),
            2,
            "a list whose Archived row failed was not read again"
        );
        stores.areas.read_with(cx, |a, _| {
            assert!(!a.hermes.as_ref().unwrap().archived_failed)
        });
        stores.connection.update(cx, |c, cx| c.woke(cx));
        cx.run_until_parked();
        assert_eq!(daemon.calls::<methods::HermesSessions>().len(), 2);
    }
}
