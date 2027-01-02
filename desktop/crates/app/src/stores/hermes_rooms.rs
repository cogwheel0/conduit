//! Hermes Bot Mode and Group Chats: the bots (`hermes.bots.list`), their
//! pictures (`hermes.bots.avatar`, decoded once), the rooms
//! (`hermes.rooms.list`, kept by `hermes.rooms.listChanged`), and the room
//! the main window shows, watched while it is shown (`hermes.rooms.watch`,
//! kept by `hermes.rooms.changed` under the room's scope).
//!
//! The daemon reads an open room every 2 s, as the phone's room page does,
//! and projects it as the page draws it; here it is only kept and drawn.
//! Everything is read again after a reconnect or an event gap, on
//! `hermes.changed` (the connection changed), and forgotten when the
//! account changes. A bot's Bot Chat opens as any Hermes session does: the
//! store only remembers which session is which bot's, for the sidebar's
//! selection.

use std::collections::{HashMap, HashSet};
use std::sync::Arc;
use std::time::Instant;

use conduit_protocol::{
    Event, HermesBotDto, HermesBotRef, HermesBots, HermesRoomDto, HermesRoomMemberDto,
    HermesRoomRef, HermesRoomView, HermesRooms, NoParams, events, methods,
};
use gpui_kit::{App, AsyncApp, Context, Image, Task, WeakEntity};

use super::Stores;
use super::connection::ConnectionEvent;
use super::leaving::Leaving;
use super::list_retry::Returning;
use super::navigation::{AreaItem, NavigationEvent, Selection};
use super::rpc::Rpc;
use super::session::Route;
use super::session::coming_back::Following;
use super::unsaved::{Typist, goes_with, is_of};

/// The window's bots and rooms, for views far from the stores (a reply in a
/// Bot Chat draws its bot's face).
pub struct HermesRoomsGlobal(pub gpui_kit::Entity<HermesRoomsStore>);

impl gpui_kit::Global for HermesRoomsGlobal {}

/// The scope a room's `hermes.rooms.changed` comes under.
pub fn room_scope(room_id: &str) -> String {
    format!("hermes-room:{room_id}")
}

/// Whose a room's words are: the account, the Hermes gateway (its address
/// and profile -- the same across reconnects, unlike the daemon's name for
/// a connection) and the room. A pane shows and sends only its own key's.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct RoomKey {
    pub account: Option<String>,
    pub gateway: Option<String>,
    pub room: String,
}

/// The room the main window shows.
#[derive(Clone, Debug)]
pub struct OpenRoom {
    pub room_id: String,
    /// The daemon's last word on it; None until the first read.
    pub view: Option<HermesRoomView>,
    /// When `view` arrived: a working bot's time counts on from there.
    pub received: Instant,
    /// The watch itself failed (the daemon or the connection).
    pub failed: Option<Failure>,
}

/// Why a read failed.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Failure {
    /// The sign-in at Hermes has ended.
    SignedOut,
    Other,
}

impl Failure {
    fn of(error: &conduit_daemon::RpcError) -> Option<Self> {
        Some(match super::hermes_signed_out(error) {
            true => Self::SignedOut,
            false => Self::Other,
        })
    }
}

#[derive(Default)]
pub struct HermesRoomsStore {
    rpc: Option<Rpc>,
    /// None until listed (for this account and connection).
    pub bots: Option<HermesBots>,
    pub rooms: Option<HermesRooms>,
    /// Bots' pictures, by bot: None while asked, or when it has none.
    avatars: HashMap<String, Option<Arc<Image>>>,
    /// The bot whose chat is opening (its row shows a spinner).
    pub opening_bot: Option<String>,
    /// Bot Chat sessions opened here, by session: the bot's name.
    bot_sessions: HashMap<String, String>,
    pub room: Option<OpenRoom>,
    /// The Hermes area is shown.
    wanted: bool,
    /// Bumped per account and per Hermes connection: answers asked before
    /// are dropped.
    generation: u64,
    /// The Hermes connection everything here was read on, as the daemon
    /// names it (`hermes.changed`, and every list and view): requests go out
    /// under it, and an answer read on another one is dropped. None until
    /// the daemon says (after a reconnect: a new daemon names anew).
    connection: Option<String>,
    /// The bot open under way, by the generation it was asked in.
    opening_token: u64,
    /// The account in charge, as the accounts store names it.
    account: Option<String>,
    /// The Hermes gateway in use (address and profile), as settings say.
    gateway: Option<String>,
    /// Words typed in a room's field and not sent, by [`RoomKey`]: they
    /// wait for the room while another shows (the user's own, so a
    /// reconnect drops none of them).
    drafts: HashMap<RoomKey, String>,
    /// Who was signed in to each account last, once known.
    people: HashMap<String, Typist>,
    /// What a person typed who may have gone.
    put_by: HashMap<Typist, HashMap<RoomKey, String>>,
    /// Rooms whose field takes back what couldn't be handed to the daemon: it is in
    /// [`Self::drafts`] by now.
    given_back: HashSet<RoomKey>,
    revision: u64,
    bots_fetch: Option<Task<()>>,
    rooms_fetch: Option<Task<()>>,
    /// The last read of each list failed (an error, or rooms the daemon
    /// says it could not read): it is read again when the network comes
    /// back ([`HermesRoomsStore::read_failed_again`]).
    bots_failed: Option<Failure>,
    rooms_failed: Option<Failure>,
    /// A read of each list is out.
    bots_out: bool,
    rooms_out: bool,
    /// Somebody asked for the read that is out, or for one it replaced.
    bots_asked: bool,
    rooms_asked: bool,
    /// What failed is being read as the gateway comes back.
    bots_returning: Returning,
    rooms_returning: Returning,
    /// What failed waits for the conversations to say if it is the gateway: the bots,
    /// the rooms.
    waits: (bool, bool),
    /// Rooms disbanded here: left out of every list, also of one read meanwhile.
    leaving: Leaving<HermesRoomDto>,
    /// Rooms Mark All as Read is marking: they show as read whatever a list
    /// read meanwhile says, until it answers.
    read_held: HashSet<String>,
    /// The Mark All as Read that took [`Self::read_held`], and the last
    /// one's number: only it releases the hold.
    read_hold: Option<u64>,
    read_holds: u64,
    watch: Option<Task<()>>,
    /// The open room's watch is out.
    watch_out: bool,
}

impl HermesRoomsStore {
    pub fn new(rpc: Rpc) -> Self {
        Self {
            rpc: Some(rpc),
            ..Self::default()
        }
    }

    pub fn rpc(&self) -> Option<Rpc> {
        self.rpc.clone()
    }

    /// The account in charge ([`AccountsStore::scope_key`](super::accounts::AccountsStore),
    /// LibreChat's too): room drafts are its own.
    pub fn set_account(&mut self, account: Option<String>) {
        self.account = account;
    }

    /// The Hermes gateway in use: room drafts are its own.
    pub fn set_gateway(&mut self, gateway: Option<String>) {
        self.gateway = gateway;
    }

    /// The key room `room_id`'s words go under now.
    pub fn room_key(&self, room_id: &str) -> RoomKey {
        RoomKey {
            account: self.account.clone(),
            gateway: self.gateway.clone(),
            room: room_id.to_string(),
        }
    }

    /// Words typed for `key` and not sent.
    pub fn draft(&self, key: &RoomKey) -> Option<&str> {
        self.drafts.get(key).map(String::as_str)
    }

    /// Keeps what `key`'s field holds while its room is not shown (empty:
    /// nothing to keep).
    pub fn keep_draft(&mut self, key: &RoomKey, text: &str) {
        if text.trim().is_empty() {
            self.drafts.remove(key);
        } else {
            self.drafts.insert(key.clone(), text.to_string());
        }
    }

    /// Whether words typed in a room wait, of account `scope` or of anybody.
    pub fn has_drafts(&self, scope: Option<&str>, cx: &App) -> bool {
        let put_by = self.put_by.values().flat_map(|drafts| drafts.keys());
        (self.drafts.keys().chain(put_by)).any(|key| is_of(key.account.as_deref(), scope, cx))
    }

    /// `account` was signed out of, or every one.
    pub fn forget_drafts(&mut self, account: Option<&str>) {
        (self.drafts).retain(|key, _| !goes_with(key.account.as_deref(), account));
        (self.put_by).retain(|by, _| !goes_with(by.scope.as_deref(), account));
    }

    /// What was typed in an account goes with it, or with the person: somebody else is signed
    /// in to it.
    pub fn follow_accounts(&mut self, now: &Typist, listed: &[String]) {
        if let Some(account) = now.scope.clone() {
            let was = self.people.insert(account.clone(), now.clone());
            if was.as_ref().is_some_and(|was| was.is_another(now)) {
                // Put by until it is known who came.
                let its = |key: &RoomKey| key.account.as_ref() == Some(&account);
                let gone: HashMap<_, _> = self.drafts.extract_if(|key, _| its(key)).collect();
                if let Some(was) = was.filter(|was| was.person.is_some() && !gone.is_empty()) {
                    self.put_by.insert(was, gone);
                }
            }
            if now.person.is_some() {
                let of_it = self.put_by.extract_if(|by, _| by.scope == now.scope);
                let theirs = of_it
                    .filter(|(by, _)| by == now)
                    .flat_map(|(_, drafts)| drafts);
                for (key, words) in theirs.collect::<Vec<_>>() {
                    self.drafts.entry(key).or_insert(words);
                }
            }
        }
        let listed = |account: &String| listed.contains(account);
        (self.drafts).retain(|key, _| key.account.as_ref().is_none_or(listed));
        (self.put_by).retain(|by, _| by.scope.as_ref().is_none_or(listed));
    }

    /// `words` were never handed to the daemon: they go back to `key`'s field, before
    /// what was typed since.
    pub fn give_back(&mut self, key: &RoomKey, words: &str, cx: &mut Context<Self>) {
        let words = match self.draft(key) {
            Some(since) => format!("{words}\n{since}"),
            None => words.to_string(),
        };
        self.drafts.insert(key.clone(), words);
        self.given_back.insert(key.clone());
        cx.notify();
    }

    /// The words `key`'s field takes back, if it does.
    pub fn take_back(&mut self, key: &RoomKey) -> Option<String> {
        (self.given_back.remove(key)).then(|| self.draft(key).map(str::to_string))?
    }

    /// The Hermes connection requests go out under.
    pub fn connection(&self) -> Option<String> {
        self.connection.clone()
    }

    /// Whether an answer read on `connection` belongs here: the one in use,
    /// or the first one heard of (taken as in use). An answer that names
    /// none (an older daemon) is kept.
    ///
    /// Answers and events come in the order the daemon sent them (one
    /// socket), and each names the connection in use when it was sent: one
    /// naming another connection than the last answer did is newer, so the
    /// connection changed since -- everything read before goes (only what
    /// was asked before now) and is read again on it. Ordering by when a
    /// request was asked would be wrong: a read asked earlier can be
    /// answered later, on the newer connection.
    fn belongs(&mut self, connection: Option<&str>, cx: &mut Context<Self>) -> bool {
        match (connection, self.connection.as_deref()) {
            (None, _) => true,
            (Some(c), None) => {
                self.connection = Some(c.to_string());
                true
            }
            (Some(c), Some(current)) if c == current => true,
            (Some(c), Some(_)) => {
                self.drop_connection(Some(c.to_string()), cx);
                false
            }
        }
    }

    /// The daemon names the Hermes connection in use: another one than
    /// what was shown so far drops everything read on the last one.
    fn follow_connection(&mut self, now: Option<&str>, cx: &mut Context<Self>) {
        let Some(now) = now else {
            self.refresh(cx);
            return;
        };
        let shown = self
            .room
            .as_ref()
            .and_then(|r| r.view.as_ref())
            .and_then(|v| v.connection.clone());
        let last = self.connection.clone().or(shown);
        if last.as_deref().is_none_or(|last| last == now) {
            self.connection = Some(now.to_string());
            self.refresh(cx);
            return;
        }
        self.drop_connection(Some(now.to_string()), cx);
    }

    /// The one place the store lets go of a Hermes connection: whenever
    /// what names it is lost or changes (a connection edit, a reconnect, an
    /// event gap, another account or none), everything read on it goes at
    /// once -- the lists, the open room's transcript and state, faces, Bot
    /// Chats, any open under way -- and every answer asked before is
    /// dropped, so nothing shown can act on another connection. It is all
    /// read again, the open room watched anew; `now` names the connection in
    /// use when known (else the next answer names it).
    fn drop_connection(&mut self, now: Option<String>, cx: &mut Context<Self>) {
        self.connection = now;
        self.generation += 1;
        self.bots = None;
        self.rooms = None;
        self.leaving.clear();
        self.read_held.clear();
        self.read_hold = None;
        self.avatars.clear();
        self.bot_sessions.clear();
        self.opening_bot = None;
        self.forget_list_reads();
        self.watch = None;
        self.watch_out = false;
        if let Some(room) = &mut self.room {
            room.view = None;
            room.failed = None;
            room.received = Instant::now();
        }
        self.refresh(cx);
        self.watch_open(cx);
        self.changed(cx);
    }

    /// The daemon connection was made again (a new daemon names its
    /// connections anew), or events were lost: what names the Hermes
    /// connection is gone.
    pub fn connection_lost(&mut self, cx: &mut Context<Self>) {
        self.drop_connection(None, cx);
    }

    /// Bumped whenever something listed changed (the sidebar's rows cache).
    pub fn revision(&self) -> u64 {
        self.revision
    }

    /// The bots, when the gateway has Bot Mode.
    pub fn bot_list(&self) -> &[HermesBotDto] {
        match &self.bots {
            Some(bots) if bots.available => &bots.bots,
            _ => &[],
        }
    }

    pub fn bot(&self, name: &str) -> Option<&HermesBotDto> {
        self.bot_list().iter().find(|b| b.name == name)
    }

    /// The bot whose Bot Chat session `session_id` is, as this window
    /// knows it: opened here, or named by the roster.
    pub fn bot_of_session(&self, session_id: &str) -> Option<&HermesBotDto> {
        if let Some(name) = self.bot_sessions.get(session_id) {
            return self.bot(name);
        }
        self.bot_list()
            .iter()
            .find(|b| b.session_id.as_deref() == Some(session_id))
    }

    /// The rooms listed, when the gateway hosts Group Chats.
    pub fn room_list(&self) -> &[HermesRoomDto] {
        match &self.rooms {
            Some(rooms) if rooms.available => &rooms.rooms,
            _ => &[],
        }
    }

    pub fn listed_room(&self, room_id: &str) -> Option<&HermesRoomDto> {
        self.room_list().iter().find(|r| r.id == room_id)
    }

    /// Room `room_id` as best known: the open room's own read, else the
    /// list's row.
    pub fn room(&self, room_id: &str) -> Option<&HermesRoomDto> {
        self.room
            .as_ref()
            .filter(|r| r.room_id == room_id)
            .and_then(|r| r.view.as_ref())
            .and_then(|v| v.room.as_ref())
            .or_else(|| self.listed_room(room_id))
    }

    /// A new room can be made here.
    pub fn can_create(&self) -> bool {
        self.rooms
            .as_ref()
            .is_some_and(|r| r.available && r.can_create)
    }

    /// The open room's view, if it is `room_id`.
    pub fn view(&self, room_id: &str) -> Option<&HermesRoomView> {
        self.room
            .as_ref()
            .filter(|r| r.room_id == room_id)
            .and_then(|r| r.view.as_ref())
    }

    /// Bot `name`'s picture, asked for once; None until it arrives (and for
    /// a bot without one).
    pub fn avatar(&mut self, name: &str, cx: &mut Context<Self>) -> Option<Arc<Image>> {
        if let Some(known) = self.avatars.get(name) {
            return known.clone();
        }
        if !self.bot(name).is_some_and(|b| b.has_avatar) {
            return None;
        }
        let rpc = self.rpc.clone()?;
        self.avatars.insert(name.to_string(), None);
        let generation = self.generation;
        let call = rpc.call::<methods::HermesBotsAvatar>(&HermesBotRef {
            name: name.to_string(),
            connection: self.connection.clone(),
        });
        let name = name.to_string();
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            let result = call.await;
            let _ = this.update(cx, |s, cx| {
                if s.generation != generation {
                    return;
                }
                let image = result
                    .ok()
                    .and_then(|a| a.image)
                    .and_then(|uri| crate::views::chat::markdown::decode_data_image(&uri))
                    .map(Arc::new);
                if image.is_some() {
                    s.avatars.insert(name, image);
                    s.changed(cx);
                }
            });
        })
        .detach();
        None
    }

    /// The picture already read for `name`, without asking.
    pub fn known_avatar(&self, name: &str) -> Option<Arc<Image>> {
        self.avatars.get(name).cloned().flatten()
    }

    /// Bot `name`'s chat is session `session_id`.
    pub fn note_bot_session(&mut self, session_id: &str, name: &str, cx: &mut Context<Self>) {
        self.bot_sessions
            .insert(session_id.to_string(), name.to_string());
        self.changed(cx);
    }

    /// Starts opening bot `name`'s chat (its row shows a spinner): a token
    /// for [`Self::finish_opening_bot`], or None while another opens.
    pub fn begin_opening_bot(&mut self, name: &str, cx: &mut Context<Self>) -> Option<u64> {
        if self.opening_bot.is_some() {
            return None;
        }
        self.opening_token = self.generation;
        self.set_opening_bot(Some(name.to_string()), cx);
        Some(self.opening_token)
    }

    /// The open begun with `token` answered (with its session when it
    /// opened). False when the account or the connection changed since:
    /// nothing of it is kept, and an open begun after keeps its spinner.
    pub fn finish_opening_bot(
        &mut self,
        token: u64,
        session: Option<&str>,
        cx: &mut Context<Self>,
    ) -> bool {
        if token != self.generation || self.opening_token != token {
            return false;
        }
        let Some(name) = self.opening_bot.take() else {
            return false;
        };
        if let Some(session) = session {
            self.bot_sessions.insert(session.to_string(), name);
        }
        self.changed(cx);
        true
    }

    pub fn set_opening_bot(&mut self, name: Option<String>, cx: &mut Context<Self>) {
        self.opening_bot = name;
        self.changed(cx);
    }

    /// Mark All as Read began: every room's dot goes at once and stays gone
    /// through a list read meanwhile, until [`Self::release_read_hold`] with
    /// the number this answers.
    pub fn hold_read(&mut self, cx: &mut Context<Self>) -> u64 {
        self.read_holds += 1;
        self.read_hold = Some(self.read_holds);
        self.read_held = self
            .room_list()
            .iter()
            .filter(|r| r.unread)
            .map(|r| r.id.clone())
            .collect();
        if let Some(mut rooms) = self.rooms.take() {
            self.held_read(&mut rooms);
            self.rooms = Some(rooms);
        }
        self.changed(cx);
        self.read_holds
    }

    /// Mark All as Read `hold` ended, answered or refused: the list is read
    /// again and shown as the daemon keeps it (news said meanwhile shows as
    /// new). Another one's hold, or one dropped with its connection, is
    /// left alone.
    pub fn release_read_hold(&mut self, hold: u64, cx: &mut Context<Self>) {
        if self.read_hold != Some(hold) {
            return;
        }
        self.read_hold = None;
        self.read_held.clear();
        self.read_rooms(cx);
    }

    /// Room `room_id` is being disbanded: gone from the list. False where it was already.
    pub fn room_leaves(&mut self, room_id: &str, cx: &mut Context<Self>) -> bool {
        let first = self.leaving.leave(room_id);
        if let Some(rooms) = &mut self.rooms {
            self.leaving.hide(&mut rooms.rooms, |room| &room.id);
        }
        self.changed(cx);
        first
    }

    /// Room `room_id` is not disbanded after all.
    pub fn room_stays(&mut self, room_id: &str, cx: &mut Context<Self>) {
        match &mut self.rooms {
            Some(rooms) => {
                self.leaving
                    .back(room_id, &mut rooms.rooms, |room| &room.id);
            }
            None => {
                self.leaving.gone(room_id);
            }
        }
        self.changed(cx);
    }

    fn held_read(&mut self, rooms: &mut HermesRooms) {
        self.leaving.hide(&mut rooms.rooms, |room| &room.id);
        for room in &mut rooms.rooms {
            if self.read_held.contains(&room.id) {
                room.unread = false;
            }
        }
    }

    /// The list as an action answered it.
    pub fn adopt_rooms(&mut self, mut rooms: HermesRooms, cx: &mut Context<Self>) {
        self.held_read(&mut rooms);
        self.rooms = Some(rooms);
        self.changed(cx);
    }

    /// Shows the Hermes area from now on (lists it), or not (forgets).
    pub fn set_wanted(&mut self, wanted: bool, cx: &mut Context<Self>) {
        if wanted == self.wanted {
            return;
        }
        self.wanted = wanted;
        if wanted {
            self.refresh(cx);
        } else {
            self.bots = None;
            self.rooms = None;
            self.forget_list_reads();
            self.changed(cx);
        }
    }

    /// Drops the list reads out (their answers with them) and what of the
    /// lists failed. The open room's watch is not the lists'.
    fn forget_list_reads(&mut self) {
        self.bots_fetch = None;
        self.rooms_fetch = None;
        self.bots_failed = None;
        self.rooms_failed = None;
        self.bots_out = false;
        self.rooms_out = false;
        self.bots_asked = false;
        self.rooms_asked = false;
        self.bots_returning = Returning::No;
        self.rooms_returning = Returning::No;
        self.waits = (false, false);
    }

    /// Another account (or none): everything goes.
    pub fn reset(&mut self, cx: &mut Context<Self>) {
        self.drop_connection(None, cx);
    }

    /// Lists the bots and the rooms again (while the area is shown).
    pub fn refresh(&mut self, cx: &mut Context<Self>) {
        self.read_bots(cx);
        self.read_rooms(cx);
    }

    /// The network came back, or the machine woke: the lists and the open
    /// room whose last read failed are read once more. What did not fail,
    /// or is still being read, is left alone.
    pub fn read_failed_again(&mut self, cx: &mut Context<Self>) {
        self.read_failed_lists_again(false, cx);
        self.read_failed_room_again(cx);
    }

    /// The open room alone.
    pub fn read_failed_room_again(&mut self, cx: &mut Context<Self>) {
        let room_failed = (self.room.as_ref())
            .is_some_and(|r| r.failed.is_some() || r.view.as_ref().is_some_and(|v| v.read_failed));
        if room_failed && !self.watch_out {
            self.watch_open(cx);
        }
    }

    /// Whether [`Self::read_failed_lists_again`] has something to read.
    pub fn lists_failed(&self) -> bool {
        self.bots_failed.is_some() || self.rooms_failed.is_some()
    }

    /// The bots' and the rooms' last read failed.
    pub fn failed_lists(&self) -> (bool, bool) {
        (self.bots_failed.is_some(), self.rooms_failed.is_some())
    }

    /// The lists alone. `asked`: by somebody, who then waits for a read that
    /// is out too.
    pub fn read_failed_lists_again(&mut self, asked: bool, cx: &mut Context<Self>) {
        if self.bots_failed.is_some() {
            if !self.bots_out {
                self.read_bots(cx);
            }
            if asked && self.bots_out && !self.bots_asked {
                self.bots_asked = true;
                self.changed(cx);
            }
        }
        if self.rooms_failed.is_some() {
            if !self.rooms_out {
                self.read_rooms(cx);
            }
            if asked && self.rooms_out && !self.rooms_asked {
                self.rooms_asked = true;
                self.changed(cx);
            }
        }
    }

    /// One of Hermes's lists was read after it had failed: the gateway is back.
    /// What failed here meanwhile is read at once ([`Returning`]).
    pub fn hermes_is_back(&mut self, cx: &mut Context<Self>) {
        let other = Some(Failure::Other);
        self.bots_returning.begin(self.bots_failed == other);
        self.rooms_returning.begin(self.rooms_failed == other);
        self.read_failed_lists_again(false, cx);
        self.changed(cx);
    }

    /// Which of the two failed otherwise than by an ended sign-in, which is told at once.
    pub fn failed_otherwise(&self) -> (bool, bool) {
        let other = Some(Failure::Other);
        (self.bots_failed == other, self.rooms_failed == other)
    }

    /// The failure of the bots, the rooms, isn't told until the conversations, which are
    /// being read, have answered.
    pub fn wait_for_conversations(&mut self, which: (bool, bool), cx: &mut Context<Self>) {
        self.waits = (self.waits.0 || which.0, self.waits.1 || which.1);
        self.changed(cx);
    }

    pub fn conversations_answered(&mut self, cx: &mut Context<Self>) {
        if std::mem::take(&mut self.waits) != (false, false) {
            self.changed(cx);
        }
    }

    /// Whether the bots could not be read. Having listed none before is no
    /// answer to that. Not while somebody waits for the next read; one made
    /// by itself leaves the message on screen.
    pub fn bots_missing(&self) -> bool {
        self.bots_failed.is_some()
            && !(self.waits.0 && self.failed_otherwise().0)
            && !(self.bots_out && (self.bots_asked || self.bots_returning.quiet()))
    }

    /// Whether the rooms could not be read, as [`Self::bots_missing`].
    pub fn rooms_missing(&self) -> bool {
        (self.rooms.as_ref()).map_or(self.rooms_failed.is_some(), |r| r.failed)
            && !(self.waits.1 && self.failed_otherwise().1)
            && !(self.rooms_out && (self.rooms_asked || self.rooms_returning.quiet()))
    }

    /// Whether one of the two could not be read as the sign-in at Hermes has
    /// ended.
    pub fn signed_out(&self) -> bool {
        let ended = Some(Failure::SignedOut);
        self.bots_failed == ended && self.bots_missing()
            || self.rooms_failed == ended && self.rooms_missing()
    }

    fn read_bots(&mut self, cx: &mut Context<Self>) {
        if !self.wanted {
            return;
        }
        let Some(rpc) = self.rpc.clone() else {
            return;
        };
        let generation = self.generation;
        let bots = rpc.call::<methods::HermesBotsList>(&NoParams);
        self.bots_out = true;
        self.bots_fetch = Some(
            cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
                let result = bots.await;
                let _ = this.update(cx, |s, cx| {
                    // The read kept is the only one that can answer.
                    s.bots_out = false;
                    s.bots_asked = false;
                    if s.generation != generation {
                        return;
                    }
                    match result {
                        Ok(bots) if !s.belongs(bots.connection.as_deref(), cx) => return,
                        Ok(bots) => {
                            // A picture changed with the roster is read again.
                            s.avatars.retain(|name, _| {
                                bots.bots.iter().any(|b| b.name == *name && b.has_avatar)
                            });
                            s.bots = Some(bots);
                            s.bots_failed = None;
                        }
                        Err(e) => {
                            log::warn!("hermes.bots.list: {e}");
                            s.bots_failed = Failure::of(&e);
                        }
                    }
                    let failed = s.bots_failed == Some(Failure::Other);
                    if s.bots_returning.read(failed) {
                        s.read_bots(cx);
                    }
                    s.changed(cx);
                });
            }),
        );
    }

    fn read_rooms(&mut self, cx: &mut Context<Self>) {
        if !self.wanted {
            return;
        }
        let Some(rpc) = self.rpc.clone() else {
            return;
        };
        let generation = self.generation;
        let rooms = rpc.call::<methods::HermesRoomsList>(&NoParams);
        self.rooms_out = true;
        self.rooms_fetch = Some(cx.spawn(
            async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
                let result = rooms.await;
                let _ = this.update(cx, |s, cx| {
                    // The read kept is the only one that can answer.
                    s.rooms_out = false;
                    s.rooms_asked = false;
                    if s.generation != generation {
                        return;
                    }
                    match result {
                        Ok(rooms) if !s.belongs(rooms.connection.as_deref(), cx) => return,
                        Ok(mut rooms) => {
                            // Out of reach, the daemon answers with the
                            // list it had, marked failed.
                            s.rooms_failed = rooms.failed.then_some(Failure::Other);
                            s.held_read(&mut rooms);
                            s.rooms = Some(rooms);
                        }
                        Err(e) => {
                            log::warn!("hermes.rooms.list: {e}");
                            s.rooms_failed = Failure::of(&e);
                            if let Some(rooms) = &mut s.rooms {
                                rooms.failed = true;
                            }
                        }
                    }
                    let failed = s.rooms_failed == Some(Failure::Other);
                    if s.rooms_returning.read(failed) {
                        s.read_rooms(cx);
                    }
                    s.changed(cx);
                });
            },
        ));
    }

    /// Shows room `room_id` (None: no room): watches it, and stops watching
    /// the one shown before.
    pub fn show(&mut self, room_id: Option<&str>, cx: &mut Context<Self>) {
        let current = self.room.as_ref().map(|r| r.room_id.as_str());
        if current == room_id {
            return;
        }
        if let (Some(old), Some(rpc)) = (current, self.rpc.as_ref()) {
            // Sent at once; nothing waits for it.
            drop(rpc.call::<methods::HermesRoomsUnwatch>(&HermesRoomRef {
                room_id: old.to_string(),
                connection: self.connection.clone(),
            }));
        }
        self.watch = None;
        self.watch_out = false;
        self.room = room_id.map(|id| OpenRoom {
            room_id: id.to_string(),
            view: None,
            received: Instant::now(),
            failed: None,
        });
        self.watch_open(cx);
        self.changed(cx);
    }

    /// Asks for the open room again (a reconnect, Try Again).
    pub fn watch_open(&mut self, cx: &mut Context<Self>) {
        let (Some(room), Some(rpc)) = (self.room.as_ref(), self.rpc.clone()) else {
            return;
        };
        let room_id = room.room_id.clone();
        let generation = self.generation;
        let call = rpc.call::<methods::HermesRoomsWatch>(&HermesRoomRef {
            room_id: room_id.clone(),
            connection: self.connection.clone(),
        });
        self.watch_out = true;
        self.watch = Some(
            cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
                let result = call.await;
                let _ = this.update(cx, |s, cx| {
                    // The watch kept is the only one that can answer.
                    s.watch_out = false;
                    // Asked under the last account or connection.
                    if s.generation != generation {
                        return;
                    }
                    if let Ok(view) = &result
                        && !s.belongs(view.connection.as_deref(), cx)
                    {
                        return;
                    }
                    let Some(open) = s.room.as_mut().filter(|r| r.room_id == room_id) else {
                        return;
                    };
                    match result {
                        Ok(view) => s.take_view(view, cx),
                        Err(e) => {
                            log::warn!("hermes.rooms.watch: {e}");
                            open.failed = Failure::of(&e);
                        }
                    }
                    s.changed(cx);
                });
            }),
        );
    }

    /// The open room as the daemon has it now. Kept from before as it can't be
    /// read, it doesn't say why, but the list does, and is read for that. Read
    /// again, so is what failed of the lists.
    fn take_view(&mut self, view: HermesRoomView, cx: &mut Context<Self>) {
        let Some(open) = &mut self.room else {
            return;
        };
        let now = view.read_failed;
        let before = open.view.replace(view).is_some_and(|v| v.read_failed);
        open.received = Instant::now();
        open.failed = None;
        if now && !before && !self.rooms_out && !self.signed_out() {
            self.read_rooms(cx);
        } else if before && !now {
            self.read_failed_lists_again(false, cx);
        }
    }

    /// The room `room_id` changed outside a read (an action answered with
    /// it, a rename): the list says so until it is read again.
    /// Which account and connection the store's answers are for now: an
    /// action captures it when asked and hands it back with its answer.
    pub fn generation(&self) -> u64 {
        self.generation
    }

    /// `asked_in`: [`Self::generation`] when the action was asked; an answer
    /// from before an account or connection change lists nothing.
    pub fn patch_listed(&mut self, room: HermesRoomDto, asked_in: u64, cx: &mut Context<Self>) {
        if asked_in != self.generation {
            return;
        }
        // Being disbanded: for its row, should that come back.
        if let Some(row) = self.leaving.saved(&room.id) {
            *row = room;
            return;
        }
        if let Some(rooms) = &mut self.rooms {
            match rooms.rooms.iter_mut().find(|r| r.id == room.id) {
                Some(row) => *row = room,
                None => rooms.rooms.insert(0, room),
            }
            self.changed(cx);
        }
    }

    /// A daemon event.
    pub fn on_event(&mut self, event: &Event, cx: &mut Context<Self>) {
        match event {
            Event::HermesRoomsChanged(view) => {
                if !self.belongs(view.connection.as_deref(), cx) {
                    return;
                }
                if (self.room.as_ref()).is_some_and(|r| r.room_id == view.room_id) {
                    self.take_view(view.clone(), cx);
                    self.changed(cx);
                }
            }
            Event::HermesRoomsListChanged(rooms) => {
                if self.wanted && self.belongs(rooms.connection.as_deref(), cx) {
                    self.rooms_failed = rooms.failed.then_some(Failure::Other);
                    let mut rooms = rooms.clone();
                    self.held_read(&mut rooms);
                    self.rooms = Some(rooms);
                    self.changed(cx);
                }
            }
            Event::HermesChanged(changed) => {
                self.follow_connection(changed.connection.as_deref(), cx)
            }
            _ => {}
        }
    }

    fn changed(&mut self, cx: &mut Context<Self>) {
        self.revision += 1;
        cx.notify();
    }

    /// The members' faces a room shows, up to three (a room's picture).
    pub fn faces(room: &HermesRoomDto) -> &[HermesRoomMemberDto] {
        &room.members[..room.members.len().min(3)]
    }
}

/// The events the store follows, with the open room's scope.
fn subscribe(stores: &Stores, room: Option<&str>, cx: &mut App) {
    let scopes = room.map(room_scope).into_iter().collect();
    stores.connection.update(cx, |c, _| {
        c.subscribe(
            "hermes-rooms",
            &[
                events::HERMES_CHANGED,
                events::HERMES_ROOMS_CHANGED,
                events::HERMES_ROOMS_LIST_CHANGED,
            ],
            scopes,
        )
    });
}

/// The room a selection shows.
fn shown_room(selection: &Selection) -> Option<&str> {
    match selection {
        Selection::Area(AreaItem::HermesRoom(id)) => Some(id),
        _ => None,
    }
}

/// Follows the daemon's events, the session and the navigation for
/// `stores.hermes_rooms`.
pub fn wire(stores: &Stores, cx: &mut App) {
    cx.set_global(HermesRoomsGlobal(stores.hermes_rooms.clone()));
    subscribe(stores, None, cx);
    {
        let s = stores.clone();
        cx.subscribe(&stores.connection, move |_, event, cx| match event {
            ConnectionEvent::Connected { .. } | ConnectionEvent::Gap => {
                // The bot whose Bot Chat is on screen, before its binding goes
                // with the rest.
                let bot = match s.navigation.read(cx).selection() {
                    Selection::Area(AreaItem::HermesSession(session)) => {
                        s.hermes_rooms.read(cx).bot_sessions.get(session).cloned()
                    }
                    _ => None,
                };
                s.hermes_rooms.update(cx, |h, cx| h.connection_lost(cx));
                // A Bot Chat on screen is bound to its bot again: a new
                // daemon knows nothing of the binding.
                if let Some(name) = bot {
                    crate::views::hermes_rooms::open_bot(&s, &name, cx);
                }
            }
            ConnectionEvent::Daemon(event) => {
                let event = event.clone();
                s.hermes_rooms.update(cx, |h, cx| h.on_event(&event, cx));
            }
            _ => {}
        })
        .detach();
    }
    {
        let s = stores.clone();
        cx.subscribe(&stores.navigation, move |_, event, cx| {
            let NavigationEvent::Changed(selection) = event;
            let room = shown_room(selection).map(str::to_string);
            subscribe(&s, room.as_deref(), cx);
            s.hermes_rooms
                .update(cx, |h, cx| h.show(room.as_deref(), cx));
        })
        .detach();
    }
    let following = std::cell::RefCell::<Following>::default();
    let check = {
        let s = stores.clone();
        move |cx: &mut App| {
            let Some(now) = following.borrow_mut().now(&s, cx) else {
                return;
            };
            let changed = now.changed;
            let account = s.accounts.read(cx).scope_in_session();
            s.hermes_rooms.update(cx, |h, _| h.set_account(account));
            if changed {
                s.hermes_rooms.update(cx, |h, cx| h.reset(cx));
            }
            let session = s.session.read(cx);
            let wanted = session.route(cx) == Route::Main && session.capabilities().hermes;
            // The gateway room drafts belong to: its address and profile,
            // the same across reconnects.
            let gateway = session
                .hermes
                .as_ref()
                .map(|h| format!("{}#{}", h.base_url.trim_end_matches('/'), h.desktop_profile));
            s.hermes_rooms.update(cx, |h, cx| {
                h.set_gateway(gateway);
                h.set_wanted(wanted, cx);
                if (changed || now.again) && wanted {
                    h.refresh(cx);
                }
            });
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
mod tests;
