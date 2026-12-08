//! The Admin Panel's settings pages: the server's admin config, as the
//! daemon reads it (`admin.settings.get`), and a draft of the admin's
//! changes over it, saved together (`admin.settings.save`).
//!
//! | State | Fields | Allows |
//! |---|---|---|
//! | not read | `read` none, no read out | the page reads ([`SettingsState::wanted`]) |
//! | read | `read` some | edits into the draft; a page's Save when the draft has a change on that page (asked first when [`SettingsState::asks`] names one), its Revert |
//! | saving | `saving` | nothing else changes in the window; a read out is dropped, the save's answer brings the settings |
//! | checking | `checking` | Check Again's answer (or failure) counts for its page's draft as asked, and for nothing once that page's draft changed or a save went out or ended since; a read asked meanwhile replaces the check |
//!
//! The server's models (the catalog), which the model lists offer in Add
//! Model… and name their rows by, come with each read of the models config.
//! They are asked on every entry to a model list (the Models page, a
//! group's General tab, picking a group) and when a save that held the ask
//! back ends, one ask out at a time ([`SettingsState::catalog_askable`]).
//! What a list shows follows the latest answer:
//!
//! | Catalog | Fields | A model list shows |
//! |---|---|---|
//! | not asked | `catalog` none, none out, `catalog_unread` false | rows by id; Add Model… off |
//! | asked | `catalog` none, a models read out | rows by id; Add Model… off |
//! | unread | `catalog` none, `catalog_unread` | rows by id; Add Model… off; "couldn't be listed" with Try Again |
//! | read | `catalog` some, `catalog_unread` false | names, "(not available)" for ids not listed; Add Model… offers the rest |
//! | kept | `catalog` some, `catalog_unread` | as read, from the last list the server gave (still the best knowledge), with "couldn't be listed" and Try Again |
//!
//! General and Authentication show one read of the admin config; Models
//! shows the models config, another object, read and saved on its own (its
//! fresh read, changed elsewhere, not stored and not known are decided
//! against it). One draft holds every page's changes, so a change survives
//! a switch between pages and the window's close asks over all of them;
//! each page's Save sends and its Revert drops only that page's changes.
//! What a page says (its notice, Check Again) is its own: a save or a check
//! on one page never changes the other's.
//!
//! Each change keeps the value shown when it was made (`seen`): a save is
//! refused, with nothing sent, when the server no longer holds it. The
//! draft keeps the admin's changes over whatever the server has now, as the
//! permissions editor does: a read never drops a change unless the server
//! now holds that very value.

use std::collections::BTreeMap;

use conduit_protocol::{
    AdminGroupRef, AdminModelRef, AdminReadFailure, AdminRefusal, AdminSettingChange,
    AdminSettingValue, AdminSettings, AdminSettingsEdit, AdminSettingsObject, AdminSettingsOutcome,
    AdminSettingsQuery, AdminSettingsResult,
};

/// The settings pages, each with its own Save and Revert.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Page {
    General,
    Authentication,
    Models,
}

/// The settings on the Models page: the models config's.
const MODELS: [&str; 2] = ["DEFAULT_MODELS", "DEFAULT_PINNED_MODELS"];

/// The settings on the Authentication page; every other is General's.
const AUTHENTICATION: [&str; 7] = [
    "ENABLE_SIGNUP",
    "DEFAULT_USER_ROLE",
    "DEFAULT_GROUP_ID",
    "PENDING_USER_OVERLAY_TITLE",
    "PENDING_USER_OVERLAY_CONTENT",
    "SHOW_ADMIN_DETAILS",
    "ADMIN_EMAIL",
];

/// The settings that take a whole number above 0, or empty for none
/// (core's `limit` kind, whose rule this mirrors so Save is never offered
/// for a value the daemon refuses).
const LIMITS: [&str; 5] = [
    "FOLDER_MAX_FILE_COUNT",
    "SKILL_CONTENT_MAX_CHARS",
    "SKILL_PREVIEW_MAX_CHARS",
    "VIEW_CHAT_MAX_CHARS",
    "TOOL_OUTPUT_MAX_CHARS",
];

impl Page {
    /// The page's place in the per-page fields.
    fn at(self) -> usize {
        match self {
            Page::General => 0,
            Page::Authentication => 1,
            Page::Models => 2,
        }
    }

    /// The object the page shows.
    pub fn object(self) -> AdminSettingsObject {
        match self {
            Page::Models => AdminSettingsObject::Models,
            Page::General | Page::Authentication => AdminSettingsObject::Config,
        }
    }
}

/// An object's place in the per-object fields.
fn at(object: AdminSettingsObject) -> usize {
    match object {
        // A version-matched daemon names no other.
        AdminSettingsObject::Config | AdminSettingsObject::Unknown => 0,
        AdminSettingsObject::Models => 1,
    }
}

pub fn page_of(key: &str) -> Page {
    if AUTHENTICATION.contains(&key) {
        Page::Authentication
    } else if MODELS.contains(&key) {
        Page::Models
    } else {
        Page::General
    }
}

fn object_of(key: &str) -> AdminSettingsObject {
    page_of(key).object()
}

/// One setting changed in the draft.
#[derive(Clone, Debug, PartialEq)]
pub struct Change {
    pub value: AdminSettingValue,
    /// What the server held when the change was made (or when a refusal
    /// last showed what it holds).
    pub seen: AdminSettingValue,
}

/// What the page says after a save, or after a read failed.
#[derive(Clone, Debug, PartialEq)]
pub enum SettingsNotice {
    Saved,
    /// Settings held another value on the server than the one seen: nothing
    /// was sent, and the page shows what the server has, the changes kept.
    ChangedElsewhere(Vec<String>),
    /// The same, but the server couldn't be read again: the page still shows
    /// the settings as they were.
    ChangedElsewhereUnread(Vec<String>),
    /// The settings couldn't be read before the save: nothing was sent.
    NotSent,
    /// The server said no.
    Refused,
    /// The contact email isn't an address the server reads as one: nothing
    /// was sent.
    InvalidEmail,
    /// The server answered but the read after doesn't hold these as sent.
    NotStored(Vec<String>),
    /// It isn't known whether these were saved.
    NotKnown(Vec<String>),
}

/// What the page says about its latest read, one thing at a time (the
/// newest read decides).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ReadSaid {
    /// The read failed: with settings read before, they stay, the draft
    /// over them; with none, there is nothing to draw.
    Failed(AdminReadFailure),
    /// The settings were read, the groups weren't: the Default Group can't
    /// be picked until they are.
    GroupsUnread,
}

/// A change in the draft that asks first.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord)]
pub enum Ask {
    /// Sign-ups turned on.
    SignUps,
    /// The default role made Admin.
    AdminRole,
    /// The admin contact shown.
    Contact,
    /// Channels or Encrypted Channels turned off: everyone's encrypted
    /// conversations in progress end. One question for either switch, or
    /// both, since what ends is the same.
    EncryptedChats,
}

/// The question before a save: its Yes is good only for the draft it asked
/// about (no edit since) and while no change ended in the window since.
#[derive(Clone, Debug, PartialEq)]
pub struct AskedSettings {
    pub asks: Vec<Ask>,
    edits: u64,
    ended: u64,
}

/// The models the Open WebUI server lists, which the model lists offer in
/// Add Model… and name their rows by. Read with the models config; the
/// module's table says what each state shows.
#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Catalog<'a> {
    NotAsked,
    Asked,
    /// The latest answer couldn't list them, and none were listed before.
    Unread,
    Read(&'a [AdminModelRef]),
    /// The latest answer couldn't list them: the last list read.
    Kept(&'a [AdminModelRef]),
}

impl<'a> Catalog<'a> {
    /// The list to offer and name rows by, if any was read.
    pub fn models(self) -> Option<&'a [AdminModelRef]> {
        match self {
            Catalog::Read(models) | Catalog::Kept(models) => Some(models),
            _ => None,
        }
    }

    /// Whether the latest answer couldn't list them (said, with Try Again).
    pub fn failed(self) -> bool {
        matches!(self, Catalog::Unread | Catalog::Kept(_))
    }
}

/// What a way out of the settings page does now.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Leaving {
    /// Not now: a save is out.
    Refused,
    /// Changes not saved would go: asked first.
    Ask,
    Go,
}

#[derive(Clone, Debug)]
pub struct SettingsState {
    pub account_id: String,
    pub not_admin: bool,
    /// Another pane's change is out (set by the window each draw).
    pub busy_elsewhere: bool,
    /// Each object as last read, by [`at`].
    reads: [Option<AdminSettings>; 2],
    /// What each object's page says about its latest read, by [`at`].
    saids: [Option<ReadSaid>; 2],
    /// The groups' names as last read, and whether the latest read of the
    /// settings read them too (a pick needs names that are current).
    names: Vec<AdminGroupRef>,
    groups_current: bool,
    /// The server's models as last read, and whether the latest ask for
    /// them failed.
    catalog: Option<Vec<AdminModelRef>>,
    catalog_unread: bool,
    /// The server's value of a changed setting, shown under it, for each
    /// setting whose change is based on that value (after a refusal or a
    /// save that read it back otherwise); gone once the change is.
    elsewhere: BTreeMap<String, AdminSettingValue>,
    /// The settings a save left not known, settled by Check Again, each on
    /// its own page.
    check_pending: Vec<String>,
    /// The check out: its page, that page's draft (`edits`) and the changes
    /// ended (`ended`) when it was asked, which is all its answer is good
    /// for.
    checking: Option<(Page, u64, u64)>,
    changes: BTreeMap<String, Change>,
    /// Each object's read out, by the window's counter (0: none), by [`at`].
    generations: [u64; 2],
    /// Bumped by every edit of each page's draft, by [`Page::at`].
    edits: [u64; 3],
    /// Bumped when a change in the window ends.
    ended: u64,
    pub saving: bool,
    /// The settings of the save out, or of the latest save.
    sent: Vec<String>,
    /// What each page says after its save or check, by [`Page::at`].
    notices: [Option<SettingsNotice>; 3],
    /// The page whose save is out, or was last.
    saving_page: Page,
}

impl SettingsState {
    pub fn new(account_id: String) -> Self {
        Self {
            account_id,
            not_admin: false,
            busy_elsewhere: false,
            reads: [None, None],
            saids: [None, None],
            names: vec![],
            groups_current: false,
            catalog: None,
            catalog_unread: false,
            elsewhere: BTreeMap::new(),
            check_pending: vec![],
            checking: None,
            changes: BTreeMap::new(),
            generations: [0; 2],
            edits: [0; 3],
            ended: 0,
            saving: false,
            sent: vec![],
            notices: [None, None, None],
            saving_page: Page::Authentication,
        }
    }

    /// The notice said on `page`.
    pub fn notice_on(&self, page: Page) -> Option<&SettingsNotice> {
        self.notices[page.at()].as_ref()
    }

    /// `object` as last read.
    pub fn read_of(&self, object: AdminSettingsObject) -> Option<&AdminSettings> {
        self.reads[at(object)].as_ref()
    }

    /// What `object`'s page says about its latest read.
    pub fn said_of(&self, object: AdminSettingsObject) -> Option<ReadSaid> {
        self.saids[at(object)]
    }

    /// The server's models for the model lists.
    pub fn catalog(&self) -> Catalog<'_> {
        match &self.catalog {
            Some(models) if self.catalog_unread => Catalog::Kept(models),
            Some(models) => Catalog::Read(models),
            None if self.generations[at(AdminSettingsObject::Models)] != 0 => Catalog::Asked,
            None if self.catalog_unread => Catalog::Unread,
            None => Catalog::NotAsked,
        }
    }

    /// Whether the server's models can be asked for now (on each entry to a
    /// model list, and when a save ends): no read or check of the models
    /// config out (a read would replace a check), no save out, still an
    /// admin. A list already read is asked again too: the server may have
    /// added a model since.
    pub fn catalog_askable(&self) -> bool {
        self.generations[at(AdminSettingsObject::Models)] == 0
            && !self
                .checking
                .is_some_and(|(page, _, _)| page.object() == AdminSettingsObject::Models)
            && !self.not_admin
            && !self.saving
    }

    /// Whether `key`'s value in the draft can't be sent: a limit that isn't
    /// a whole number above 0, nor empty.
    pub fn invalid(&self, key: &str) -> bool {
        LIMITS.contains(&key)
            && self.changes.get(key).is_some_and(|c| {
                let typed = c.value.text.as_deref().unwrap_or("").trim();
                !typed.is_empty()
                    && !(typed.bytes().all(|b| b.is_ascii_digit())
                        && typed.parse::<i64>().is_ok_and(|n| n > 0))
            })
    }

    fn on_page(&self, page: Page) -> impl Iterator<Item = (&String, &Change)> {
        self.changes.iter().filter(move |(k, _)| page_of(k) == page)
    }

    /// Whether entering `page` reads its object: each entry, unless a draft
    /// of that object is open (then only Try Again or a save brings a
    /// read), a save is out, or the admin role is gone.
    pub fn reads_on_entry(&self, page: Page) -> bool {
        let object = page.object();
        !self.not_admin && !self.saving && !self.changes.keys().any(|k| object_of(k) == object)
    }

    /// A read of `object` numbered by the window's counter; none while a
    /// save is out (its answer brings the settings) or once the admin role
    /// is gone.
    pub fn request(
        &mut self,
        object: AdminSettingsObject,
        generation: u64,
    ) -> Option<(u64, AdminSettingsQuery)> {
        if self.not_admin || self.saving {
            return None;
        }
        // The window keeps one of a read and a check of an object: a check
        // out is replaced, and Check Again is offered again.
        if self
            .checking
            .is_some_and(|(page, _, _)| page.object() == object)
        {
            self.checking = None;
        }
        self.generations[at(object)] = generation;
        Some((
            generation,
            AdminSettingsQuery {
                account_id: self.account_id.clone(),
                object,
            },
        ))
    }

    /// A read that ended without an answer (the session went): nothing is
    /// out any more.
    pub fn read_ended(&mut self, generation: u64) {
        let models = at(AdminSettingsObject::Models);
        for (object, out) in self.generations.iter_mut().enumerate() {
            if *out == generation {
                *out = 0;
                self.catalog_unread |= object == models;
            }
        }
    }

    /// A read's answer; false when an older ask's, or another account's.
    pub fn adopt(&mut self, generation: u64, reply: AdminSettings) -> bool {
        let object = at(reply.object);
        if generation == 0
            || generation != self.generations[object]
            || reply.account_id != self.account_id
        {
            return false;
        }
        self.generations[object] = 0;
        self.take_read(reply, &[]);
        true
    }

    /// Check Again is offered: a save left settings not known, the page
    /// read, nothing out.
    pub fn check_offered(&self, page: Page) -> bool {
        matches!(self.notice_on(page), Some(SettingsNotice::NotKnown(_)))
            && self.check_pending.iter().any(|key| page_of(key) == page)
            && self.read_of(page.object()).is_some()
            && !self.saving
            && self.checking.is_none()
            && !self.not_admin
    }

    /// Check Again: the settings a save left not known, as the draft holds
    /// them, for the daemon to compare with what the server holds now (by
    /// core's rule; nothing is written). One check at a time.
    pub fn check_again(&mut self, page: Page) -> Option<AdminSettingsEdit> {
        if !self.check_offered(page) {
            return None;
        }
        let changes: Vec<AdminSettingChange> = self
            .check_pending
            .iter()
            .filter(|key| page_of(key) == page)
            .filter_map(|key| {
                self.changes.get(key).map(|c| AdminSettingChange {
                    key: key.clone(),
                    value: c.value.clone(),
                    seen: c.seen.clone(),
                })
            })
            .collect();
        if changes.is_empty() {
            return None;
        }
        self.checking = Some((page, self.edits[page.at()], self.ended));
        // A read out of the object is replaced by the check, whose answer
        // brings one.
        self.generations[at(page.object())] = 0;
        Some(AdminSettingsEdit {
            account_id: self.account_id.clone(),
            object: page.object(),
            changes,
        })
    }

    /// The check's answer: each setting it doesn't name as held otherwise
    /// leaves the draft (by its lists, as after a save); each it names stays,
    /// with the server's value shown and the change based on it. A check
    /// whose read failed settles nothing, and neither does one asked about
    /// another draft: an edit made on its page, or a save sent or ended, since
    /// it was asked. False when no check is out.
    pub fn adopt_check(&mut self, result: AdminSettingsResult) -> bool {
        if result.account_id != self.account_id {
            return false;
        }
        let Some((page, edits, ended)) = self.checking.take() else {
            return false;
        };
        if result.not_admin {
            self.not_admin = true;
            return true;
        }
        if !self.check_still_good(page, edits, ended) {
            return true;
        }
        let read = result.read.filter(|r| {
            r.account_id == self.account_id && r.object == page.object() && r.failure.is_none()
        });
        let (Some(read), AdminSettingsOutcome::Made | AdminSettingsOutcome::NotStored) =
            (read, result.outcome)
        else {
            self.saids[at(page.object())] = Some(ReadSaid::Failed(AdminReadFailure::Unreachable));
            return true;
        };
        let left = result.not_stored;
        let (settled, other): (Vec<String>, Vec<String>) = std::mem::take(&mut self.check_pending)
            .into_iter()
            .partition(|key| page_of(key) == page);
        self.check_pending = other;
        for key in settled {
            if !left.contains(&key) {
                self.changes.remove(&key);
            }
        }
        self.take_read(read, &left);
        self.notices[page.at()] = left.is_empty().then_some(SettingsNotice::Saved);
        self.edits[page.at()] += 1;
        true
    }

    /// A check's answer counts only for its page's draft as asked: no save
    /// out, no edit on that page and no change ended in the window since.
    /// An edit on the other page leaves it good.
    fn check_still_good(&self, page: Page, edits: u64, ended: u64) -> bool {
        !self.saving && edits == self.edits[page.at()] && ended == self.ended
    }

    /// The check's call failed with no answer: nothing is settled, and the
    /// page says the settings couldn't be read, Check Again still offered.
    /// A failure that comes after its draft moved on says nothing.
    pub fn check_failed(&mut self) {
        if let Some((page, edits, ended)) = self.checking.take()
            && self.check_still_good(page, edits, ended)
        {
            self.saids[at(page.object())] = Some(ReadSaid::Failed(AdminReadFailure::Unreachable));
        }
    }

    /// The server's value of a changed setting, shown under it.
    pub fn on_server(&self, key: &str) -> Option<AdminSettingValue> {
        self.elsewhere.get(key).cloned()
    }

    /// Shows `now`, the server's value, under a changed setting, and bases
    /// the change on it: a Save then writes over a value the admin was
    /// shown. A value that can't be drawn is neither shown nor based on.
    fn show_server(&mut self, key: &str, now: AdminSettingValue) {
        let drawable = [now.flag.is_some(), now.text.is_some(), now.ids.is_some()]
            .into_iter()
            .filter(|some| *some)
            .count()
            == 1;
        if let (true, Some(change)) = (drawable, self.changes.get_mut(key)) {
            change.seen = now.clone();
            self.elsewhere.insert(key.to_string(), now);
        }
    }

    /// No server value is shown for a setting no longer changed.
    fn tidy(&mut self) {
        let changes = &self.changes;
        self.elsewhere.retain(|key, _| changes.contains_key(key));
        self.check_pending.retain(|key| changes.contains_key(key));
        // A page says its save couldn't be verified only for settings still
        // pending a check: one a read settled since (the server holds it, or
        // the change is gone) leaves the notice, and the notice goes with
        // the last of them, as Check Again does.
        let pending = &self.check_pending;
        for notice in &mut self.notices {
            if let Some(SettingsNotice::NotKnown(keys)) = notice {
                keys.retain(|key| pending.contains(key));
                if keys.is_empty() {
                    *notice = None;
                }
            }
        }
    }

    /// `reply` becomes what the page shows. For the settings in `show`, the
    /// server's value is shown under the change and the change based on it
    /// ([`Self::show_server`]); every other change keeps its `seen`, so a
    /// value changed on the server since is refused at the next save, never
    /// written over unseen.
    fn take_read(&mut self, reply: AdminSettings, show: &[String]) {
        let object = reply.object;
        match reply.failure {
            Some(f) => {
                if f == AdminReadFailure::NotAdmin {
                    self.not_admin = true;
                }
                // What was read before stays, the draft over it.
                self.saids[at(object)] = Some(ReadSaid::Failed(f));
                self.catalog_unread |= object == AdminSettingsObject::Models;
            }
            None => {
                self.saids[at(object)] = reply.groups_unread.then_some(ReadSaid::GroupsUnread);
                // Only the admin config's read brings the groups.
                if object == AdminSettingsObject::Config {
                    self.groups_current = !reply.groups_unread;
                    if self.groups_current {
                        self.names = reply.groups.clone();
                    }
                }
                // And only the models config's brings the server's models; a
                // read that couldn't keeps the last list.
                if object == AdminSettingsObject::Models {
                    self.catalog_unread = reply.server_models_unread;
                    if !reply.server_models_unread {
                        self.catalog = Some(reply.server_models.clone());
                    }
                }
                let held = |key: &str| {
                    reply
                        .settings
                        .iter()
                        .find(|s| s.key == key)
                        .map(|s| s.value.clone())
                };
                // A change to a setting no longer drawn goes with it, and one
                // the server now holds is no change; the other object's
                // changes aren't this read's to judge.
                self.changes.retain(|key, change| {
                    if object_of(key) != object {
                        return true;
                    }
                    match held(key) {
                        Some(now) => now != change.value,
                        None => false,
                    }
                });
                // The settings named, and every one whose server value is
                // already shown: a later read brings that value up to date.
                let shown: Vec<(String, AdminSettingValue)> = show
                    .iter()
                    .chain(self.elsewhere.keys())
                    .filter_map(|key| held(key).map(|now| (key.clone(), now)))
                    .collect();
                self.reads[at(object)] = Some(reply);
                for (key, now) in shown {
                    self.show_server(&key, now);
                }
                self.tidy();
            }
        }
    }

    /// The setting as drawn: the value picked here, else the server's.
    pub fn value(&self, key: &str) -> Option<AdminSettingValue> {
        self.changes
            .get(key)
            .map(|c| c.value.clone())
            .or_else(|| self.held(key))
    }

    fn held(&self, key: &str) -> Option<AdminSettingValue> {
        self.read_of(object_of(key))?
            .settings
            .iter()
            .find(|s| s.key == key)
            .map(|s| s.value.clone())
    }

    /// Whether the page draws `key` (the server holds it).
    pub fn shows(&self, key: &str) -> bool {
        self.held(key).is_some()
    }

    /// Whether the Default Group can be picked now: editable, with the
    /// groups' names from the latest read.
    pub fn group_pickable(&self) -> bool {
        self.editable(Page::Authentication) && self.groups_current
    }

    /// Whether a row's pop-up menu is enabled: the Default Group's only
    /// with current group names, any other while the draft can be edited.
    /// The pop-up draws it and [`Self::pick`] checks it, so a pick from a
    /// menu opened before the menu was turned off changes nothing.
    pub fn menu_enabled(&self, key: &str) -> bool {
        if key == "DEFAULT_GROUP_ID" {
            self.group_pickable()
        } else {
            self.editable(page_of(key))
        }
    }

    /// A pop-up menu's pick: set exactly while that menu is enabled.
    pub fn pick(&mut self, key: &str, value: AdminSettingValue) -> bool {
        self.menu_enabled(key) && self.set(key, value)
    }

    /// Whether the groups' names are from the latest read.
    pub fn groups_current(&self) -> bool {
        self.groups_current
    }

    /// The groups' names as last read.
    pub fn group_names(&self) -> &[AdminGroupRef] {
        &self.names
    }

    /// A group's name, as last read.
    pub fn group_name(&self, id: &str) -> Option<String> {
        self.names
            .iter()
            .find(|g| g.id == id)
            .map(|g| g.name.clone())
    }

    /// Whether `page`'s draft can be edited now: its object read, nothing
    /// out.
    pub fn editable(&self, page: Page) -> bool {
        self.read_of(page.object()).is_some() && !self.saving && !self.not_admin
    }

    /// Sets `key` in the draft; false when nothing changed (not editable,
    /// not drawn, or already that value).
    pub fn set(&mut self, key: &str, value: AdminSettingValue) -> bool {
        if !self.editable(page_of(key)) {
            return false;
        }
        let Some(held) = self.held(key) else {
            return false;
        };
        if self.value(key).as_ref() == Some(&value) {
            return false;
        }
        if value == held {
            self.changes.remove(key);
        } else {
            let seen = self
                .changes
                .get(key)
                .map(|c| c.seen.clone())
                .unwrap_or(held);
            self.changes.insert(key.to_string(), Change { value, seen });
        }
        let page = page_of(key);
        self.edits[page.at()] += 1;
        self.notices[page.at()] = None;
        self.tidy();
        true
    }

    /// `key`'s model ids as drawn (the draft's, else the server's).
    pub fn ids(&self, key: &str) -> Vec<String> {
        self.value(key).and_then(|v| v.ids).unwrap_or_default()
    }

    /// Adds `id` at the end of `key`'s list, once; false when it is there
    /// already or the page can't be edited.
    pub fn add_id(&mut self, key: &str, id: &str) -> bool {
        let mut ids = self.ids(key);
        if ids.iter().any(|i| i == id) {
            return false;
        }
        ids.push(id.to_string());
        self.set(key, id_list(ids))
    }

    /// Moves `id` one place up (`by` −1) or down (+1) in `key`'s list, by
    /// the id, so a move asked for one id never lands on another after the
    /// list changed; false when it isn't there or can't move that way.
    pub fn move_id(&mut self, key: &str, id: &str, by: isize) -> bool {
        let mut ids = self.ids(key);
        let Some(from) = ids.iter().position(|i| i == id) else {
            return false;
        };
        let Some(to) = from.checked_add_signed(by).filter(|to| *to < ids.len()) else {
            return false;
        };
        ids.swap(from, to);
        self.set(key, id_list(ids))
    }

    /// Removes `id` from `key`'s list; false when it isn't there.
    pub fn remove_id(&mut self, key: &str, id: &str) -> bool {
        let mut ids = self.ids(key);
        let before = ids.len();
        ids.retain(|i| i != id);
        ids.len() != before && self.set(key, id_list(ids))
    }

    pub fn unsaved(&self) -> bool {
        !self.changes.is_empty()
    }

    /// The settings changed in the draft, by key.
    pub fn changed(&self) -> Vec<String> {
        self.changes.keys().cloned().collect()
    }

    pub fn revert_offered(&self, page: Page) -> bool {
        self.on_page(page).next().is_some() && !self.saving
    }

    /// Drops every change on `page`.
    pub fn revert(&mut self, page: Page) -> bool {
        if !self.revert_offered(page) {
            return false;
        }
        self.changes.retain(|key, _| page_of(key) != page);
        self.edits[page.at()] += 1;
        self.notices[page.at()] = None;
        self.tidy();
        true
    }

    /// The save `page`'s Save would send, exactly when it would send one:
    /// the settings read, a change on the page and none that can't be sent,
    /// no change out anywhere in the window.
    fn save_of(&self, page: Page) -> Option<AdminSettingsEdit> {
        if self.read_of(page.object()).is_none()
            || self.on_page(page).next().is_none()
            || self.on_page(page).any(|(key, _)| self.invalid(key))
            || self.saving
            || self.busy_elsewhere
            || self.not_admin
        {
            return None;
        }
        Some(AdminSettingsEdit {
            account_id: self.account_id.clone(),
            object: page.object(),
            changes: self
                .on_page(page)
                .map(|(key, c)| AdminSettingChange {
                    key: key.clone(),
                    value: c.value.clone(),
                    seen: c.seen.clone(),
                })
                .collect(),
        })
    }

    /// `page`'s Save is enabled exactly when pressing it sends the save, or
    /// asks about it first.
    pub fn save_offered(&self, page: Page) -> bool {
        self.save_of(page).is_some()
    }

    /// The changes in the draft that ask first: each one whose value is the
    /// one the server names ([`AdminSetting::asks_when`]) and that the
    /// server doesn't hold already.
    ///
    /// [`AdminSetting::asks_when`]: conduit_protocol::AdminSetting
    pub fn asks(&self, page: Page) -> Vec<Ask> {
        let Some(read) = self.read_of(page.object()) else {
            return vec![];
        };
        let mut asks: Vec<Ask> = read
            .settings
            .iter()
            .filter(|s| {
                let when = s.asks_when.as_ref();
                page_of(&s.key) == page
                    && when.is_some()
                    && self.changes.get(&s.key).map(|c| &c.value) == when
                    && Some(&s.value) != when
            })
            .filter_map(|s| match s.key.as_str() {
                "ENABLE_SIGNUP" => Some(Ask::SignUps),
                "DEFAULT_USER_ROLE" => Some(Ask::AdminRole),
                "SHOW_ADMIN_DETAILS" => Some(Ask::Contact),
                "ENABLE_CHANNELS" | "ENABLE_ENCRYPTED_CHANNELS" => Some(Ask::EncryptedChats),
                _ => None,
            })
            .collect();
        asks.sort();
        asks.dedup();
        asks
    }

    /// The question before a save, when the draft holds a change that asks
    /// first.
    pub fn ask(&self, page: Page) -> Option<AskedSettings> {
        self.save_of(page)?;
        let asks = self.asks(page);
        (!asks.is_empty()).then_some(AskedSettings {
            asks,
            edits: self.edits[page.at()],
            ended: self.ended,
        })
    }

    /// Starts the save: at once when nothing asks first, or with the Yes of
    /// a question still good (the same draft, nothing ended since).
    pub fn start_save(
        &mut self,
        page: Page,
        asked: Option<&AskedSettings>,
    ) -> Option<AdminSettingsEdit> {
        let edit = self.save_of(page)?;
        let asks = self.asks(page);
        if !asks.is_empty() {
            let a = asked?;
            if a.edits != self.edits[page.at()] || a.ended != self.ended || a.asks != asks {
                return None;
            }
        }
        self.saving = true;
        // A read out of the object is older than the save: its answer is
        // dropped.
        self.generations[at(page.object())] = 0;
        self.sent = edit.changes.iter().map(|c| c.key.clone()).collect();
        self.notices[page.at()] = None;
        self.saving_page = page;
        Some(edit)
    }

    /// The save's answer. False when none is out, or for another account.
    pub fn adopt_save(&mut self, result: AdminSettingsResult) -> bool {
        if !self.saving || result.account_id != self.account_id {
            return false;
        }
        self.saving = false;
        self.ended += 1;
        let object = self.saving_page.object();
        let read = result
            .read
            .filter(|r| r.account_id == self.account_id && r.object == object);
        let read_ok = read.as_ref().is_some_and(|r| r.failure.is_none());
        self.notices[self.saving_page.at()] = match result.outcome {
            AdminSettingsOutcome::Made => Some(SettingsNotice::Saved),
            AdminSettingsOutcome::NotStored => {
                Some(SettingsNotice::NotStored(result.not_stored.clone()))
            }
            AdminSettingsOutcome::Unknown => {
                Some(SettingsNotice::NotKnown(result.not_known.clone()))
            }
            AdminSettingsOutcome::Refused if result.not_admin => {
                self.not_admin = true;
                None
            }
            AdminSettingsOutcome::Refused => Some(match result.refusal {
                Some(AdminRefusal::ChangedElsewhere) if read_ok => {
                    SettingsNotice::ChangedElsewhere(result.changed_elsewhere.clone())
                }
                Some(AdminRefusal::ChangedElsewhere) => {
                    SettingsNotice::ChangedElsewhereUnread(result.changed_elsewhere.clone())
                }
                Some(AdminRefusal::NotSent) => SettingsNotice::NotSent,
                Some(AdminRefusal::InvalidEmail) => SettingsNotice::InvalidEmail,
                _ => SettingsNotice::Refused,
            }),
        };
        // The changes the answer says were made leave the draft, by its own
        // lists (never by comparing text: a value is sent trimmed, or as
        // null when empty), and only against a read it carries, so the page
        // then shows them as the server holds them.
        let left: Option<&[String]> = match result.outcome {
            AdminSettingsOutcome::Made => Some(&[]),
            AdminSettingsOutcome::NotStored => Some(&result.not_stored),
            AdminSettingsOutcome::Unknown => Some(&result.not_known),
            AdminSettingsOutcome::Refused => None,
        };
        // The other page's changes weren't sent, and stay.
        if let Some(left) = left
            && read_ok
        {
            let sent = &self.sent;
            self.changes
                .retain(|key, _| !sent.contains(key) || left.contains(key));
        }
        // The settings the answer names stay changed, each with the server's
        // value the read brought shown under it and the change based on it.
        // After any other refusal the read only shows what the server holds.
        let show: Vec<String> = match result.outcome {
            AdminSettingsOutcome::Made => vec![],
            AdminSettingsOutcome::NotStored => result.not_stored.clone(),
            AdminSettingsOutcome::Unknown => result.not_known.clone(),
            AdminSettingsOutcome::Refused
                if result.refusal == Some(AdminRefusal::ChangedElsewhere) =>
            {
                result.changed_elsewhere.clone()
            }
            AdminSettingsOutcome::Refused => vec![],
        };
        // Only the settings this save sent are settled or left not known;
        // the other page's stay pending a check.
        let sent = &self.sent;
        self.check_pending.retain(|key| !sent.contains(key));
        if result.outcome == AdminSettingsOutcome::Unknown {
            self.check_pending.extend(result.not_known.iter().cloned());
        }
        if let Some(read) = read {
            self.take_read(read, &show);
        }
        self.tidy();
        true
    }

    /// The save's call failed with no answer (the daemon's own error): it
    /// isn't known whether anything was saved.
    pub fn save_failed(&mut self) {
        if !self.saving {
            return;
        }
        self.saving = false;
        self.ended += 1;
        let sent: Vec<String> = self
            .changed()
            .into_iter()
            .filter(|key| self.sent.contains(key))
            .collect();
        let was_sent = &self.sent;
        self.check_pending.retain(|key| !was_sent.contains(key));
        self.check_pending.extend(sent.iter().cloned());
        self.notices[self.saving_page.at()] = Some(SettingsNotice::NotKnown(sent));
    }

    /// A change elsewhere in the window ended: a question asked before it
    /// is no longer good.
    pub fn change_ended(&mut self) {
        self.ended += 1;
    }

    /// The admin role is back (the capability says so): the page reads
    /// again from the start, the draft kept.
    pub fn admin_back(&mut self) {
        self.not_admin = false;
        self.generations = [0; 2];
        for said in &mut self.saids {
            if *said == Some(ReadSaid::Failed(AdminReadFailure::NotAdmin)) {
                *said = None;
            }
        }
    }

    /// What a way out of the page (the window's close) does now.
    pub fn leaving(&self) -> Leaving {
        if self.saving {
            Leaving::Refused
        } else if self.unsaved() {
            Leaving::Ask
        } else {
            Leaving::Go
        }
    }

    /// Discard, after the question: the changes go.
    pub fn discard(&mut self) {
        if !self.saving {
            self.changes.clear();
            for edits in &mut self.edits {
                *edits += 1;
            }
            self.tidy();
        }
    }
}

fn id_list(ids: Vec<String>) -> AdminSettingValue {
    AdminSettingValue {
        flag: None,
        text: None,
        ids: Some(ids),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use conduit_protocol::{AdminGroupRef, AdminSetting};

    const ACCOUNT: &str = "account-1";

    fn flag(on: bool) -> AdminSettingValue {
        AdminSettingValue {
            flag: Some(on),
            text: None,
            ids: None,
        }
    }

    fn text(t: &str) -> AdminSettingValue {
        AdminSettingValue {
            flag: None,
            text: Some(t.into()),
            ids: None,
        }
    }

    fn settings(signup: bool, role: &str, contact: bool) -> AdminSettings {
        AdminSettings {
            account_id: ACCOUNT.into(),
            object: AdminSettingsObject::Config,
            settings: vec![
                AdminSetting {
                    key: "ENABLE_SIGNUP".into(),
                    value: flag(signup),
                    asks_when: Some(flag(true)),
                },
                AdminSetting {
                    key: "DEFAULT_USER_ROLE".into(),
                    value: text(role),
                    asks_when: Some(text("admin")),
                },
                AdminSetting {
                    key: "DEFAULT_GROUP_ID".into(),
                    value: text(""),
                    asks_when: None,
                },
                AdminSetting {
                    key: "SHOW_ADMIN_DETAILS".into(),
                    value: flag(contact),
                    asks_when: Some(flag(true)),
                },
                AdminSetting {
                    key: "ADMIN_EMAIL".into(),
                    value: text(""),
                    asks_when: None,
                },
            ],
            groups: vec![AdminGroupRef {
                id: "g-crew".into(),
                name: "Harbour Crew".into(),
            }],
            groups_unread: false,
            server_models: vec![],
            server_models_unread: false,
            failure: None,
        }
    }

    /// The settings as read, the groups not read.
    fn groups_unread(mut s: AdminSettings) -> AdminSettings {
        s.groups = vec![];
        s.groups_unread = true;
        s
    }

    fn read(signup: bool, role: &str) -> SettingsState {
        let mut s = SettingsState::new(ACCOUNT.into());
        let (g, _) = s.request(AdminSettingsObject::Config, 1).unwrap();
        assert!(s.adopt(g, settings(signup, role, false)));
        s
    }

    fn result(outcome: AdminSettingsOutcome) -> AdminSettingsResult {
        AdminSettingsResult {
            account_id: ACCOUNT.into(),
            outcome,
            refusal: None,
            not_admin: false,
            changed_elsewhere: vec![],
            not_stored: vec![],
            not_known: vec![],
            read: None,
        }
    }

    #[test]
    fn save_is_offered_exactly_when_it_would_be_sent() {
        type Setup = fn(&mut SettingsState);
        let rows: Vec<(&str, Setup, bool)> = vec![
            ("read, nothing changed", |_| {}, false),
            (
                "a change",
                |s| {
                    s.set("DEFAULT_GROUP_ID", text("g-crew"));
                },
                true,
            ),
            (
                "a change put back",
                |s| {
                    s.set("DEFAULT_GROUP_ID", text("g-crew"));
                    s.set("DEFAULT_GROUP_ID", text(""));
                },
                false,
            ),
            (
                "a change, another pane's change out",
                |s| {
                    s.set("DEFAULT_GROUP_ID", text("g-crew"));
                    s.busy_elsewhere = true;
                },
                false,
            ),
            (
                "a change, a save out",
                |s| {
                    s.set("DEFAULT_GROUP_ID", text("g-crew"));
                    s.start_save(Page::Authentication, None);
                },
                false,
            ),
            (
                "a change, not an admin any more",
                |s| {
                    s.set("DEFAULT_GROUP_ID", text("g-crew"));
                    s.not_admin = true;
                },
                false,
            ),
        ];
        for (label, setup, offered) in rows {
            let mut s = read(false, "pending");
            setup(&mut s);
            assert_eq!(s.save_offered(Page::Authentication), offered, "{label}");
            // The predicate and the request agree.
            let mut sent = s.clone();
            assert_eq!(
                sent.start_save(Page::Authentication, None).is_some(),
                offered,
                "{label}"
            );
        }
        // Never read: nothing to edit or save.
        let mut fresh = SettingsState::new(ACCOUNT.into());
        assert!(!fresh.set("ENABLE_SIGNUP", flag(true)));
        assert!(!fresh.save_offered(Page::Authentication));
        // A setting the server doesn't hold isn't drawn, so isn't changed.
        let mut s = read(false, "pending");
        assert!(!s.set("PENDING_USER_OVERLAY_TITLE", text("Hello")));
    }

    #[test]
    fn a_save_carries_each_change_with_the_value_seen_when_it_was_made() {
        let mut s = read(false, "pending");
        s.set("DEFAULT_USER_ROLE", text("user"));
        // A read that shows the role changed elsewhere keeps the change and
        // what was seen, so the save is refused rather than written over.
        let (g, _) = s.request(AdminSettingsObject::Config, 2).unwrap();
        assert!(s.adopt(g, settings(false, "admin", false)));
        let edit = s.start_save(Page::Authentication, None).unwrap();
        assert_eq!(edit.changes.len(), 1);
        assert_eq!(edit.changes[0].value, text("user"));
        assert_eq!(edit.changes[0].seen, text("pending"));
    }

    #[test]
    fn changes_that_ask_first_need_a_yes_good_for_that_draft_with_nothing_ended_since() {
        let mut s = read(false, "pending");
        s.set("DEFAULT_GROUP_ID", text("g-crew"));
        assert_eq!(s.ask(Page::Authentication), None, "nothing asks first");
        s.set("ENABLE_SIGNUP", flag(true));
        s.set("DEFAULT_USER_ROLE", text("admin"));
        let asked = s.ask(Page::Authentication).unwrap();
        assert_eq!(asked.asks, vec![Ask::SignUps, Ask::AdminRole]);
        // Not without the Yes.
        assert_eq!(s.clone().start_save(Page::Authentication, None), None);
        // An edit since: the Yes is no longer good.
        let mut edited = s.clone();
        edited.set("DEFAULT_GROUP_ID", text(""));
        assert_eq!(edited.start_save(Page::Authentication, Some(&asked)), None);
        // A change ended elsewhere since: no longer good either.
        let mut ended = s.clone();
        ended.change_ended();
        assert_eq!(ended.start_save(Page::Authentication, Some(&asked)), None);
        // Good.
        let edit = s.start_save(Page::Authentication, Some(&asked)).unwrap();
        assert_eq!(edit.changes.len(), 3);
        // Turning a setting off, or one the server already holds, doesn't ask.
        let mut on = SettingsState::new(ACCOUNT.into());
        let (g, _) = on.request(AdminSettingsObject::Config, 3).unwrap();
        on.adopt(g, settings(true, "admin", true));
        on.set("ENABLE_SIGNUP", flag(false));
        on.set("SHOW_ADMIN_DETAILS", flag(false));
        assert!(on.asks(Page::Authentication).is_empty());
    }

    #[test]
    fn each_outcome_says_what_happened_and_keeps_the_changes_not_saved() {
        // (label, result, notice, changes left)
        let mut made = result(AdminSettingsOutcome::Made);
        made.read = Some(settings(false, "user", false));
        let mut not_stored = result(AdminSettingsOutcome::NotStored);
        not_stored.not_stored = vec!["DEFAULT_USER_ROLE".into()];
        not_stored.read = Some(settings(false, "pending", false));
        let mut unknown = result(AdminSettingsOutcome::Unknown);
        unknown.not_known = vec!["DEFAULT_USER_ROLE".into()];
        let mut elsewhere = result(AdminSettingsOutcome::Refused);
        elsewhere.refusal = Some(AdminRefusal::ChangedElsewhere);
        elsewhere.changed_elsewhere = vec!["DEFAULT_USER_ROLE".into()];
        elsewhere.read = Some(settings(false, "admin", false));
        let mut elsewhere_unread = elsewhere.clone();
        elsewhere_unread.read = None;
        let mut not_sent = result(AdminSettingsOutcome::Refused);
        not_sent.refusal = Some(AdminRefusal::NotSent);
        let mut refused = result(AdminSettingsOutcome::Refused);
        refused.refusal = Some(AdminRefusal::Other);
        let rows = vec![
            ("made", made, Some(SettingsNotice::Saved), 0),
            (
                "not stored",
                not_stored,
                Some(SettingsNotice::NotStored(vec!["DEFAULT_USER_ROLE".into()])),
                1,
            ),
            (
                "not known",
                unknown,
                Some(SettingsNotice::NotKnown(vec!["DEFAULT_USER_ROLE".into()])),
                1,
            ),
            (
                "changed elsewhere",
                elsewhere,
                Some(SettingsNotice::ChangedElsewhere(vec![
                    "DEFAULT_USER_ROLE".into(),
                ])),
                1,
            ),
            (
                "changed elsewhere, not read again",
                elsewhere_unread,
                Some(SettingsNotice::ChangedElsewhereUnread(vec![
                    "DEFAULT_USER_ROLE".into(),
                ])),
                1,
            ),
            ("not sent", not_sent, Some(SettingsNotice::NotSent), 1),
            ("refused", refused, Some(SettingsNotice::Refused), 1),
        ];
        for (label, r, notice, left) in rows {
            let mut s = read(false, "pending");
            s.set("DEFAULT_USER_ROLE", text("user"));
            s.start_save(Page::Authentication, None).unwrap();
            assert!(s.adopt_save(r), "{label}");
            assert!(!s.saving, "{label}: busy ends");
            assert_eq!(
                s.notice_on(Page::Authentication).cloned(),
                notice,
                "{label}"
            );
            assert_eq!(s.changed().len(), left, "{label}: changes left");
        }
        // Changed elsewhere: the page shows the server's value, the change
        // kept and now based on it, so Save sends it.
        let mut s = read(false, "pending");
        s.set("DEFAULT_USER_ROLE", text("user"));
        s.start_save(Page::Authentication, None);
        let mut r = result(AdminSettingsOutcome::Refused);
        r.refusal = Some(AdminRefusal::ChangedElsewhere);
        r.changed_elsewhere = vec!["DEFAULT_USER_ROLE".into()];
        r.read = Some(settings(false, "admin", false));
        s.adopt_save(r);
        assert_eq!(s.value("DEFAULT_USER_ROLE"), Some(text("user")));
        assert_eq!(
            s.start_save(Page::Authentication, None).unwrap().changes[0].seen,
            text("admin")
        );
        // Any other refusal shows the server's values without basing the
        // changes on them.
        let mut s = read(false, "pending");
        s.set("DEFAULT_USER_ROLE", text("user"));
        s.start_save(Page::Authentication, None);
        let mut r = result(AdminSettingsOutcome::Refused);
        r.refusal = Some(AdminRefusal::Other);
        r.read = Some(settings(false, "admin", false));
        s.adopt_save(r);
        assert_eq!(
            s.start_save(Page::Authentication, None).unwrap().changes[0].seen,
            text("pending")
        );
    }

    #[test]
    fn a_late_answer_changes_nothing_it_was_not_asked_about() {
        let mut s = read(false, "pending");
        // A read asked before a save started is dropped when it answers.
        let (old, _) = s.request(AdminSettingsObject::Config, 2).unwrap();
        s.set("DEFAULT_GROUP_ID", text("g-crew"));
        s.start_save(Page::Authentication, None);
        assert_eq!(
            s.request(AdminSettingsObject::Config, 3),
            None,
            "no read while a save is out"
        );
        assert!(!s.adopt(old, settings(true, "admin", true)));
        assert_eq!(s.value("ENABLE_SIGNUP"), Some(flag(false)));
        // Another account's answer, or an answer with no save out, is dropped.
        let mut other = result(AdminSettingsOutcome::Made);
        other.account_id = "account-2".into();
        assert!(!s.adopt_save(other));
        assert!(s.adopt_save(result(AdminSettingsOutcome::Made)));
        assert!(!s.adopt_save(result(AdminSettingsOutcome::Made)));
        // An older read answering after a newer one is dropped.
        let (first, _) = s.request(AdminSettingsObject::Config, 4).unwrap();
        let (second, _) = s.request(AdminSettingsObject::Config, 5).unwrap();
        assert!(!s.adopt(first, settings(true, "admin", true)));
        assert!(s.adopt(second, settings(false, "user", false)));
        assert_eq!(s.value("DEFAULT_USER_ROLE"), Some(text("user")));
    }

    #[test]
    fn a_read_keeps_the_draft_and_fails_without_unreading() {
        let mut s = read(false, "pending");
        s.set("DEFAULT_GROUP_ID", text("g-crew"));
        let (g, _) = s.request(AdminSettingsObject::Config, 2).unwrap();
        let mut failed = settings(false, "pending", false);
        failed.failure = Some(AdminReadFailure::Unreachable);
        assert!(s.adopt(g, failed));
        assert_eq!(
            s.said_of(AdminSettingsObject::Config),
            Some(ReadSaid::Failed(AdminReadFailure::Unreachable))
        );
        assert_eq!(s.value("DEFAULT_GROUP_ID"), Some(text("g-crew")));
        // The server now holds the very value: no change any more.
        let (g, _) = s.request(AdminSettingsObject::Config, 3).unwrap();
        let mut same = settings(false, "pending", false);
        same.settings[2].value = text("g-crew");
        assert!(s.adopt(g, same));
        assert!(!s.unsaved());
        // Not an admin: said by the read.
        let (g, _) = s.request(AdminSettingsObject::Config, 4).unwrap();
        let mut gone = settings(false, "pending", false);
        gone.failure = Some(AdminReadFailure::NotAdmin);
        assert!(s.adopt(g, gone));
        assert!(s.not_admin);
    }

    #[test]
    fn leaving_is_refused_while_saving_and_asks_over_unsaved_changes() {
        let mut s = read(false, "pending");
        assert_eq!(s.leaving(), Leaving::Go);
        s.set("ADMIN_EMAIL", text("office@example.test"));
        assert_eq!(s.leaving(), Leaving::Ask);
        let mut saving = s.clone();
        saving.start_save(Page::Authentication, None);
        assert_eq!(saving.leaving(), Leaving::Refused);
        saving.discard();
        assert!(saving.unsaved(), "nothing discarded while saving");
        s.discard();
        assert_eq!(s.leaving(), Leaving::Go);
        // A call that failed with no answer: not known, never failed.
        let mut lost = read(false, "pending");
        lost.set("ADMIN_EMAIL", text("office@example.test"));
        lost.start_save(Page::Authentication, None);
        lost.save_failed();
        assert_eq!(
            lost.notice_on(Page::Authentication).cloned(),
            Some(SettingsNotice::NotKnown(vec!["ADMIN_EMAIL".into()]))
        );
        assert!(!lost.saving);
    }

    #[test]
    fn a_made_save_whose_groups_went_unread_shows_the_saved_values() {
        let mut s = read(false, "pending");
        s.set("ENABLE_SIGNUP", flag(true));
        let asked = s.ask(Page::Authentication).unwrap();
        s.start_save(Page::Authentication, Some(&asked)).unwrap();
        let mut made = result(AdminSettingsOutcome::Made);
        made.read = Some(groups_unread(settings(true, "pending", false)));
        assert!(s.adopt_save(made));
        // "Saved" is true: the page shows what the server holds now.
        assert_eq!(
            s.notice_on(Page::Authentication).cloned(),
            Some(SettingsNotice::Saved)
        );
        assert_eq!(s.value("ENABLE_SIGNUP"), Some(flag(true)));
        assert!(!s.unsaved());
        assert_eq!(
            s.said_of(AdminSettingsObject::Config),
            Some(ReadSaid::GroupsUnread)
        );
        // And the switch can be drafted back.
        assert!(s.set("ENABLE_SIGNUP", flag(false)));
        assert!(s.save_offered(Page::Authentication));
        // The default group can't be picked without the groups' names: its
        // stored value is still drawn, by the last names read.
        assert!(!s.group_pickable());
        assert_eq!(s.group_name("g-crew"), Some("Harbour Crew".to_string()));
    }

    #[test]
    fn a_mixed_outcome_keeps_exactly_the_keys_the_answer_names() {
        // (outcome, the key named not stored or not known) → that key alone
        // stays in the draft, and the notice names it alone. The email was
        // typed with spaces round it and stored trimmed: made, so it goes.
        let rows = [
            (AdminSettingsOutcome::NotStored, "DEFAULT_USER_ROLE"),
            (AdminSettingsOutcome::Unknown, "DEFAULT_USER_ROLE"),
        ];
        for (outcome, key) in rows {
            let mut s = read(false, "pending");
            s.set("ADMIN_EMAIL", text(" office@example.test "));
            s.set("DEFAULT_USER_ROLE", text("user"));
            s.start_save(Page::Authentication, None).unwrap();
            let mut r = result(outcome);
            let mut after = settings(false, "pending", false);
            after.settings[4].value = text("office@example.test");
            r.read = Some(after);
            match outcome {
                AdminSettingsOutcome::NotStored => r.not_stored = vec![key.into()],
                _ => r.not_known = vec![key.into()],
            }
            assert!(s.adopt_save(r), "{outcome:?}");
            assert_eq!(s.changed(), vec![key.to_string()], "{outcome:?}");
            assert!(
                s.save_offered(Page::Authentication),
                "{outcome:?}: Save offered for it again"
            );
            let named = match s.notice_on(Page::Authentication).cloned() {
                Some(SettingsNotice::NotStored(k) | SettingsNotice::NotKnown(k)) => k,
                other => panic!("{other:?}"),
            };
            assert_eq!(named, vec![key.to_string()], "{outcome:?}");
            assert_eq!(s.leaving(), Leaving::Ask, "{outcome:?}");
        }
        // Not known with no read after: nothing is known to be made, so
        // every change stays.
        let mut s = read(false, "pending");
        s.set("ADMIN_EMAIL", text(" office@example.test "));
        s.start_save(Page::Authentication, None).unwrap();
        let mut r = result(AdminSettingsOutcome::Unknown);
        r.not_known = vec!["ADMIN_EMAIL".into()];
        assert!(s.adopt_save(r));
        assert_eq!(s.changed(), vec!["ADMIN_EMAIL".to_string()]);
    }

    #[test]
    fn a_read_that_fails_after_the_first_is_said_over_what_was_read() {
        // (what the read after the first brings) → said
        let mut failed = settings(true, "admin", true);
        failed.failure = Some(AdminReadFailure::Unreachable);
        let rows = [
            (
                failed,
                Some(ReadSaid::Failed(AdminReadFailure::Unreachable)),
            ),
            (
                groups_unread(settings(false, "pending", false)),
                Some(ReadSaid::GroupsUnread),
            ),
            (settings(false, "pending", false), None),
        ];
        for (reply, said) in rows {
            let mut s = read(false, "pending");
            s.set("DEFAULT_GROUP_ID", text("g-crew"));
            let (g, _) = s.request(AdminSettingsObject::Config, 2).unwrap();
            assert!(s.adopt(g, reply));
            assert_eq!(s.said_of(AdminSettingsObject::Config), said, "{said:?}");
            // The draft is kept, and the values shown are the last read.
            assert_eq!(s.value("DEFAULT_GROUP_ID"), Some(text("g-crew")));
            assert_eq!(s.value("ENABLE_SIGNUP"), Some(flag(false)));
            // Only the newest outcome is said: a good read clears it.
            let (g, _) = s.request(AdminSettingsObject::Config, 3).unwrap();
            assert!(s.adopt(g, settings(false, "pending", false)));
            assert_eq!(s.said_of(AdminSettingsObject::Config), None);
            assert!(s.group_pickable());
        }
        // The first read failing: nothing to draw, said.
        let mut s = SettingsState::new(ACCOUNT.into());
        let (g, _) = s.request(AdminSettingsObject::Config, 1).unwrap();
        let mut f = settings(false, "pending", false);
        f.failure = Some(AdminReadFailure::Unreachable);
        assert!(s.adopt(g, f));
        assert!(s.reads[0].is_none());
        assert_eq!(
            s.said_of(AdminSettingsObject::Config),
            Some(ReadSaid::Failed(AdminReadFailure::Unreachable))
        );
    }

    #[test]
    fn the_page_reads_on_each_entry_unless_a_draft_is_open() {
        let mut s = SettingsState::new(ACCOUNT.into());
        assert!(s.reads_on_entry(Page::Authentication), "never read");
        let (g, _) = s.request(AdminSettingsObject::Config, 1).unwrap();
        s.adopt(g, settings(false, "pending", false));
        assert!(
            s.reads_on_entry(Page::Authentication),
            "read, nothing changed"
        );
        s.set("ENABLE_SIGNUP", flag(true));
        assert!(
            !s.reads_on_entry(Page::Authentication),
            "a draft open: only Try Again or a save"
        );
        s.start_save(Page::Authentication, None);
        assert!(!s.reads_on_entry(Page::Authentication), "a save out");
        s.adopt_save(result(AdminSettingsOutcome::Made));
        s.not_admin = true;
        assert!(!s.reads_on_entry(Page::Authentication), "not an admin");
    }

    #[test]
    fn a_setting_changed_elsewhere_shows_the_servers_value_until_saved_or_reverted() {
        let mut s = read(false, "pending");
        s.set("DEFAULT_USER_ROLE", text("user"));
        s.set("ADMIN_EMAIL", text("office@example.test"));
        s.start_save(Page::Authentication, None).unwrap();
        let mut r = result(AdminSettingsOutcome::Refused);
        r.refusal = Some(AdminRefusal::ChangedElsewhere);
        r.changed_elsewhere = vec!["DEFAULT_USER_ROLE".into()];
        r.read = Some(settings(false, "admin", false));
        s.adopt_save(r);
        // The server's value is shown under the setting; the draft keeps the
        // admin's; the retry is based on the value shown, and only on it.
        assert_eq!(s.on_server("DEFAULT_USER_ROLE"), Some(text("admin")));
        assert_eq!(s.on_server("ADMIN_EMAIL"), None);
        assert_eq!(s.value("DEFAULT_USER_ROLE"), Some(text("user")));
        let edit = s.clone().start_save(Page::Authentication, None).unwrap();
        let seen = |key: &str| {
            edit.changes
                .iter()
                .find(|c| c.key == key)
                .unwrap()
                .seen
                .clone()
        };
        assert_eq!(seen("DEFAULT_USER_ROLE"), text("admin"));
        assert_eq!(seen("ADMIN_EMAIL"), text(""));
        // Shown until reverted.
        assert!(s.set("DEFAULT_USER_ROLE", text("admin")));
        assert_eq!(s.on_server("DEFAULT_USER_ROLE"), None);
        // Not read again with the refusal: nothing shown, nothing re-based,
        // so the retry is refused again.
        let mut s = read(false, "pending");
        s.set("DEFAULT_USER_ROLE", text("user"));
        s.start_save(Page::Authentication, None).unwrap();
        let mut r = result(AdminSettingsOutcome::Refused);
        r.refusal = Some(AdminRefusal::ChangedElsewhere);
        r.changed_elsewhere = vec!["DEFAULT_USER_ROLE".into()];
        s.adopt_save(r);
        assert_eq!(s.on_server("DEFAULT_USER_ROLE"), None);
        assert_eq!(
            s.start_save(Page::Authentication, None).unwrap().changes[0].seen,
            text("pending")
        );
    }

    #[test]
    fn check_again_after_a_save_not_known_settles_each_setting_by_the_daemons_lists() {
        // (the settings the check names as not held as sent) → the draft left,
        // the notice. A title typed with outer spaces that the server holds
        // trimmed is named (core sends text as typed), so it stays; an email
        // typed with them and stored trimmed is not, so it leaves.
        let rows: [(&[&str], &[&str], Option<SettingsNotice>); 2] = [
            (
                &["PENDING_USER_OVERLAY_TITLE"],
                &["PENDING_USER_OVERLAY_TITLE"],
                None,
            ),
            (&[], &[], Some(SettingsNotice::Saved)),
        ];
        for (named, left, notice) in rows {
            let mut s = read(false, "pending");
            s.reads[0].as_mut().unwrap().settings.push(AdminSetting {
                key: "PENDING_USER_OVERLAY_TITLE".into(),
                value: text(""),
                asks_when: None,
            });
            s.set("ADMIN_EMAIL", text(" office@example.test "));
            s.set("PENDING_USER_OVERLAY_TITLE", text(" Welcome "));
            s.start_save(Page::Authentication, None).unwrap();
            let mut r = result(AdminSettingsOutcome::Unknown);
            r.not_known = vec!["PENDING_USER_OVERLAY_TITLE".into(), "ADMIN_EMAIL".into()];
            s.adopt_save(r);
            assert!(s.check_offered(Page::Authentication));
            let edit = s.check_again(Page::Authentication).unwrap();
            assert_eq!(edit.changes.len(), 2, "the check names both settings");
            assert!(
                !s.check_offered(Page::Authentication),
                "one check at a time"
            );
            let mut after = settings(false, "pending", false);
            after.settings[4].value = text("office@example.test");
            after.settings.push(AdminSetting {
                key: "PENDING_USER_OVERLAY_TITLE".into(),
                value: text("Welcome"),
                asks_when: None,
            });
            let mut checked = result(if named.is_empty() {
                AdminSettingsOutcome::Made
            } else {
                AdminSettingsOutcome::NotStored
            });
            checked.not_stored = named.iter().map(|k| k.to_string()).collect();
            if named.is_empty() {
                after.settings.last_mut().unwrap().value = text(" Welcome ");
            }
            checked.read = Some(after);
            assert!(s.adopt_check(checked));
            assert_eq!(
                s.changed(),
                left.iter().map(|k| k.to_string()).collect::<Vec<_>>()
            );
            assert_eq!(
                s.notice_on(Page::Authentication).cloned(),
                notice,
                "{named:?}"
            );
            if !named.is_empty() {
                // Stays with the server's value shown, the retry based on it.
                assert_eq!(
                    s.on_server("PENDING_USER_OVERLAY_TITLE"),
                    Some(text("Welcome"))
                );
                assert_eq!(
                    s.start_save(Page::Authentication, None).unwrap().changes[0].seen,
                    text("Welcome")
                );
            }
        }
        // A check whose read failed settles nothing.
        let mut s = read(false, "pending");
        s.set("ADMIN_EMAIL", text("office@example.test"));
        s.start_save(Page::Authentication, None).unwrap();
        let mut r = result(AdminSettingsOutcome::Unknown);
        r.not_known = vec!["ADMIN_EMAIL".into()];
        s.adopt_save(r);
        s.check_again(Page::Authentication).unwrap();
        let mut failed = result(AdminSettingsOutcome::Refused);
        failed.refusal = Some(AdminRefusal::NotSent);
        assert!(s.adopt_check(failed));
        assert_eq!(s.changed(), vec!["ADMIN_EMAIL".to_string()]);
        assert!(
            s.check_offered(Page::Authentication),
            "Check Again still offered"
        );

        // A save left the contact email not known.
        let not_known = || {
            let mut s = read(false, "pending");
            s.set("ADMIN_EMAIL", text("office@example.test"));
            s.start_save(Page::Authentication, None).unwrap();
            let mut r = result(AdminSettingsOutcome::Unknown);
            r.not_known = vec!["ADMIN_EMAIL".into()];
            s.adopt_save(r);
            s
        };
        // A check whose call ended with no answer settles nothing either, and
        // says so over the rows, the draft and Check Again kept.
        let mut s = not_known();
        s.check_again(Page::Authentication).unwrap();
        s.check_failed();
        assert_eq!(s.changed(), vec!["ADMIN_EMAIL".to_string()]);
        assert_eq!(
            s.said_of(AdminSettingsObject::Config),
            Some(ReadSaid::Failed(AdminReadFailure::Unreachable))
        );
        assert!(
            s.check_offered(Page::Authentication),
            "Check Again still offered"
        );
        // An edit made while a check is out isn't the check's to settle: its
        // answer (the server holds the address checked) leaves the newer one.
        let mut s = not_known();
        s.check_again(Page::Authentication).unwrap();
        assert!(s.set("ADMIN_EMAIL", text("desk@example.test")));
        let mut after = settings(false, "pending", false);
        after.settings[4].value = text("office@example.test");
        let mut checked = result(AdminSettingsOutcome::Made);
        checked.read = Some(after);
        assert!(s.adopt_check(checked));
        assert_eq!(s.value("ADMIN_EMAIL"), Some(text("desk@example.test")));
        assert_eq!(s.changed(), vec!["ADMIN_EMAIL".to_string()]);
        assert_eq!(s.notice_on(Page::Authentication).cloned(), None);
        // A read asked while a check is out replaces it (the window keeps one
        // of the two): Check Again is offered again, and the check's answer,
        // should it still come, is dropped.
        let mut s = not_known();
        s.check_again(Page::Authentication).unwrap();
        assert!(s.request(AdminSettingsObject::Config, 8).is_some());
        assert!(
            s.check_offered(Page::Authentication),
            "Check Again offered after the read"
        );
        assert!(!s.adopt_check(result(AdminSettingsOutcome::Made)));

        // A later read shows the server holds the setting the save left not
        // known: nothing is left to check, so the page no longer says its
        // save couldn't be verified.
        let mut s = not_known();
        assert!(matches!(
            s.notice_on(Page::Authentication),
            Some(SettingsNotice::NotKnown(_))
        ));
        let (g, _) = s.request(AdminSettingsObject::Config, 9).unwrap();
        let mut held = settings(false, "pending", false);
        held.settings[4].value = text("office@example.test");
        assert!(s.adopt(g, held));
        assert!(!s.unsaved());
        assert!(!s.check_offered(Page::Authentication));
        assert_eq!(s.notice_on(Page::Authentication), None);
    }

    /// The settings with some of General's too.
    fn with_general(mut s: AdminSettings) -> AdminSettings {
        for (key, value) in [
            ("ENABLE_CHANNELS", flag(true)),
            ("TOOL_OUTPUT_MAX_CHARS", text("")),
            ("WEBUI_URL", text("https://chat.example.test")),
        ] {
            s.settings.push(AdminSetting {
                key: key.into(),
                value,
                asks_when: None,
            });
        }
        s
    }

    fn read_both() -> SettingsState {
        let mut s = SettingsState::new(ACCOUNT.into());
        let (g, _) = s.request(AdminSettingsObject::Config, 1).unwrap();
        assert!(s.adopt(g, with_general(settings(false, "pending", false))));
        s
    }

    /// `read` with `key` holding `value`.
    fn holding(mut read: AdminSettings, key: &str, value: AdminSettingValue) -> AdminSettings {
        read.settings
            .iter_mut()
            .find(|s| s.key == key)
            .unwrap()
            .value = value;
        read
    }

    fn ids(list: &[&str]) -> AdminSettingValue {
        AdminSettingValue {
            flag: None,
            text: None,
            ids: Some(list.iter().map(|i| i.to_string()).collect()),
        }
    }

    /// The models config as read: these default models, none pinned.
    fn models_read(defaults: &[&str]) -> AdminSettings {
        AdminSettings {
            account_id: ACCOUNT.into(),
            object: AdminSettingsObject::Models,
            settings: vec![
                AdminSetting {
                    key: "DEFAULT_MODELS".into(),
                    value: ids(defaults),
                    asks_when: None,
                },
                AdminSetting {
                    key: "DEFAULT_PINNED_MODELS".into(),
                    value: ids(&[]),
                    asks_when: None,
                },
            ],
            groups: vec![],
            groups_unread: false,
            server_models: vec![],
            server_models_unread: false,
            failure: None,
        }
    }

    /// Both objects read: the admin config as [`read_both`], the models
    /// config with `defaults`.
    fn read_all(defaults: &[&str]) -> SettingsState {
        let mut s = read_both();
        let (g, _) = s.request(AdminSettingsObject::Models, 2).unwrap();
        assert!(s.adopt(g, models_read(defaults)));
        s
    }

    /// A page's save left its one change not known.
    fn not_known_on(page: Page) -> (SettingsState, &'static str) {
        let (key, value) = match page {
            Page::General => ("WEBUI_URL", text("")),
            Page::Authentication => ("ADMIN_EMAIL", text("office@example.test")),
            Page::Models => ("DEFAULT_MODELS", ids(&["model-heron"])),
        };
        let mut s = read_all(&["model-lark"]);
        s.set(key, value);
        s.start_save(page, None).unwrap();
        let mut r = result(AdminSettingsOutcome::Unknown);
        r.not_known = vec![key.into()];
        assert!(s.adopt_save(r));
        (s, key)
    }

    #[test]
    fn the_models_page_is_its_own_object_read_saved_and_told_apart_from_the_admin_config() {
        use Page::{General, Models};
        let mut s = read_all(&["model-lark"]);
        assert!(s.set("WEBUI_URL", text("")));
        assert!(s.set("DEFAULT_MODELS", ids(&["model-lark", "model-heron"])));
        // Entering a page reads its object unless that object has a draft.
        assert!(!s.reads_on_entry(Models));
        assert!(!s.reads_on_entry(General));
        let mut models_only = read_all(&["model-lark"]);
        models_only.set("DEFAULT_MODELS", ids(&[]));
        assert!(models_only.reads_on_entry(General));
        // A read of the admin config judges only its own settings: the
        // models change stays.
        let (g, _) = s.request(AdminSettingsObject::Config, 5).unwrap();
        assert!(s.adopt(g, with_general(settings(false, "pending", false))));
        assert_eq!(s.ids("DEFAULT_MODELS"), ["model-lark", "model-heron"]);
        // The models config's read failing is said on Models only.
        let (g, _) = s.request(AdminSettingsObject::Models, 6).unwrap();
        let mut failed = models_read(&[]);
        failed.failure = Some(AdminReadFailure::Unreachable);
        assert!(s.adopt(g, failed));
        assert_eq!(
            s.said_of(AdminSettingsObject::Models),
            Some(ReadSaid::Failed(AdminReadFailure::Unreachable))
        );
        assert_eq!(s.said_of(AdminSettingsObject::Config), None);
        // Models' Save sends its object and its change only.
        let edit = s.start_save(Models, None).unwrap();
        assert_eq!(edit.object, AdminSettingsObject::Models);
        let keys: Vec<&str> = edit.changes.iter().map(|c| c.key.as_str()).collect();
        assert_eq!(keys, ["DEFAULT_MODELS"]);
        // Its answer brings a models read; one of the other object isn't
        // taken for it.
        let mut wrong = result(AdminSettingsOutcome::Made);
        wrong.read = Some(with_general(settings(false, "pending", false)));
        assert!(s.adopt_save(wrong));
        assert_eq!(s.changed(), ["DEFAULT_MODELS", "WEBUI_URL"]);
        s.start_save(Models, None).unwrap();
        let mut made = result(AdminSettingsOutcome::Made);
        made.read = Some(models_read(&["model-lark", "model-heron"]));
        assert!(s.adopt_save(made));
        assert_eq!(s.changed(), ["WEBUI_URL"]);
        assert_eq!(s.notice_on(Models), Some(&SettingsNotice::Saved));
        assert_eq!(s.notice_on(General), None);
        // Check Again asks about the page's object.
        let (mut s, _) = not_known_on(Models);
        assert_eq!(
            s.check_again(Models).unwrap().object,
            AdminSettingsObject::Models
        );
    }

    #[test]
    fn the_servers_models_follow_the_latest_answer_and_are_asked_on_each_entry() {
        let lark = || AdminModelRef {
            id: "model-lark".into(),
            name: "Lark".into(),
        };
        let with_models = |unread: bool| {
            let mut r = models_read(&[]);
            r.server_models = if unread { vec![] } else { vec![lark()] };
            r.server_models_unread = unread;
            r
        };
        let mut s = read_both();
        assert_eq!(s.catalog(), Catalog::NotAsked);
        assert!(s.catalog_askable());
        // The admin config's read brings none.
        let (g, _) = s.request(AdminSettingsObject::Config, 2).unwrap();
        assert!(s.adopt(g, settings(false, "pending", false)));
        assert_eq!(s.catalog(), Catalog::NotAsked);
        // Asked: not asked again while out.
        let (g, _) = s.request(AdminSettingsObject::Models, 3).unwrap();
        assert_eq!(s.catalog(), Catalog::Asked);
        assert!(!s.catalog_askable());
        // Another account's late answer is dropped.
        let mut other = with_models(false);
        other.account_id = "account-other".into();
        assert!(!s.adopt(g, other));
        assert_eq!(s.catalog(), Catalog::Asked);
        // The config read but the models not: unread, asked again on entry.
        assert!(s.adopt(g, with_models(true)));
        assert_eq!(s.catalog(), Catalog::Unread);
        assert!(s.catalog_askable());
        // A read that failed says the same.
        let (g, _) = s.request(AdminSettingsObject::Models, 4).unwrap();
        let mut failed = with_models(false);
        failed.failure = Some(AdminReadFailure::Unreachable);
        assert!(s.adopt(g, failed));
        assert_eq!(s.catalog(), Catalog::Unread);
        // Read, and asked again on entry with the list held (the server may
        // have added a model), but not during a save or once not an admin.
        let (g, _) = s.request(AdminSettingsObject::Models, 6).unwrap();
        assert!(s.adopt(g, with_models(false)));
        assert_eq!(s.catalog(), Catalog::Read(&[lark()]));
        assert!(s.catalog_askable());
        s.saving = true;
        assert!(!s.catalog_askable());
        s.saving = false;
        // A later ask that couldn't list them: the last list kept, said
        // with Try Again; the next good answer reads again.
        let (g, _) = s.request(AdminSettingsObject::Models, 7).unwrap();
        assert_eq!(s.catalog(), Catalog::Read(&[lark()]));
        assert!(s.adopt(g, with_models(true)));
        assert_eq!(s.catalog(), Catalog::Kept(&[lark()]));
        assert!(s.catalog().failed());
        assert!(s.catalog_askable());
        let (g, _) = s.request(AdminSettingsObject::Models, 9).unwrap();
        assert!(s.adopt(g, with_models(false)));
        assert_eq!(s.catalog(), Catalog::Read(&[lark()]));
        s.not_admin = true;
        assert!(!s.catalog_askable());
        // A read that ended unanswered (the session went): unread too.
        let mut ended = read_both();
        ended.request(AdminSettingsObject::Models, 8).unwrap();
        ended.read_ended(8);
        assert_eq!(ended.catalog(), Catalog::Unread);
    }

    #[test]
    fn a_model_list_is_edited_by_id_so_a_move_or_remove_never_lands_on_another() {
        let mut s = read_all(&["model-lark", "model-wren", "model-heron"]);
        // (step, done, the list after)
        type Step = fn(&mut SettingsState) -> bool;
        let rows: [(&str, Step, bool, &[&str]); 8] = [
            (
                "heron up",
                |s| s.move_id("DEFAULT_MODELS", "model-heron", -1),
                true,
                &["model-lark", "model-heron", "model-wren"],
            ),
            (
                "lark up, already first",
                |s| s.move_id("DEFAULT_MODELS", "model-lark", -1),
                false,
                &["model-lark", "model-heron", "model-wren"],
            ),
            (
                "wren down, already last",
                |s| s.move_id("DEFAULT_MODELS", "model-wren", 1),
                false,
                &["model-lark", "model-heron", "model-wren"],
            ),
            (
                "lark removed",
                |s| s.remove_id("DEFAULT_MODELS", "model-lark"),
                true,
                &["model-heron", "model-wren"],
            ),
            // Asked for an id no longer there (the list changed under it):
            // nothing else moves or goes.
            (
                "lark moved after it went",
                |s| s.move_id("DEFAULT_MODELS", "model-lark", 1),
                false,
                &["model-heron", "model-wren"],
            ),
            (
                "lark removed again",
                |s| s.remove_id("DEFAULT_MODELS", "model-lark"),
                false,
                &["model-heron", "model-wren"],
            ),
            (
                "wren added again",
                |s| s.add_id("DEFAULT_MODELS", "model-wren"),
                false,
                &["model-heron", "model-wren"],
            ),
            (
                "kite added",
                |s| s.add_id("DEFAULT_MODELS", "model-kite"),
                true,
                &["model-heron", "model-wren", "model-kite"],
            ),
        ];
        for (label, step, done, after) in rows {
            assert_eq!(step(&mut s), done, "{label}");
            assert_eq!(s.ids("DEFAULT_MODELS"), after, "{label}");
        }
        // Put back as the server holds it: no change.
        s.remove_id("DEFAULT_MODELS", "model-kite");
        s.move_id("DEFAULT_MODELS", "model-heron", 1);
        s.add_id("DEFAULT_MODELS", "model-lark");
        s.move_id("DEFAULT_MODELS", "model-lark", -1);
        s.move_id("DEFAULT_MODELS", "model-lark", -1);
        assert_eq!(
            s.ids("DEFAULT_MODELS"),
            ["model-lark", "model-wren", "model-heron"]
        );
        assert!(!s.unsaved());
        // Nothing edits while a save is out.
        s.add_id("DEFAULT_PINNED_MODELS", "model-lark");
        s.start_save(Page::Models, None).unwrap();
        assert!(!s.add_id("DEFAULT_PINNED_MODELS", "model-wren"));
    }

    #[test]
    fn a_save_on_one_page_never_changes_what_the_other_page_says_or_offers() {
        use Page::{Authentication, General};
        // (page left not known, the other page) × the other page's outcome.
        for (first, other, other_key, value) in [
            (
                General,
                Authentication,
                "ADMIN_EMAIL",
                text("desk@example.test"),
            ),
            (Authentication, General, "WEBUI_URL", text("")),
        ] {
            let outcomes = [
                ("saved", AdminSettingsOutcome::Made, None),
                (
                    "not sent",
                    AdminSettingsOutcome::Refused,
                    Some(AdminRefusal::NotSent),
                ),
                ("not known", AdminSettingsOutcome::Unknown, None),
                (
                    "refused",
                    AdminSettingsOutcome::Refused,
                    Some(AdminRefusal::Other),
                ),
            ];
            for (label, outcome, refusal) in outcomes {
                let (mut s, key) = not_known_on(first);
                assert!(s.set(other_key, value.clone()));
                s.start_save(other, None).unwrap();
                let mut r = result(outcome);
                r.refusal = refusal;
                if outcome == AdminSettingsOutcome::Unknown {
                    r.not_known = vec![other_key.into()];
                }
                if outcome == AdminSettingsOutcome::Made {
                    let read = with_general(settings(false, "pending", false));
                    r.read = Some(holding(read, other_key, value.clone()));
                }
                assert!(s.adopt_save(r));
                let at = format!("{first:?} not known, then {other:?} {label}");
                assert_eq!(
                    s.notice_on(first),
                    Some(&SettingsNotice::NotKnown(vec![key.into()])),
                    "{at}"
                );
                assert!(s.check_offered(first), "{at}");
                let edit = s.check_again(first).unwrap();
                let keys: Vec<&str> = edit.changes.iter().map(|c| c.key.as_str()).collect();
                assert_eq!(keys, [key], "{at}");
            }
        }
    }

    #[test]
    fn a_checks_answer_or_failure_counts_only_for_its_pages_draft_as_asked() {
        type Since = fn(&mut SettingsState);
        // (what happened since General's check was asked, whether its
        // failure is said)
        let rows: [(&str, Since, bool); 5] = [
            ("nothing", |_| {}, true),
            (
                "an edit on its page",
                |s| {
                    s.set("ENABLE_CHANNELS", flag(false));
                },
                false,
            ),
            (
                "a save out",
                |s| {
                    s.set("ADMIN_EMAIL", text("desk@example.test"));
                    s.start_save(Page::Authentication, None).unwrap();
                },
                false,
            ),
            (
                "a save made since",
                |s| {
                    s.set("ADMIN_EMAIL", text("desk@example.test"));
                    s.start_save(Page::Authentication, None).unwrap();
                    let mut made = result(AdminSettingsOutcome::Made);
                    let read = with_general(settings(false, "pending", false));
                    made.read = Some(holding(read, "ADMIN_EMAIL", text("desk@example.test")));
                    assert!(s.adopt_save(made));
                },
                false,
            ),
            // An edit on the other page leaves this page's draft as asked.
            (
                "an edit on the other page",
                |s| {
                    s.set("DEFAULT_USER_ROLE", text("user"));
                },
                true,
            ),
        ];
        for (label, since, said) in rows {
            let (mut s, _) = not_known_on(Page::General);
            s.check_again(Page::General).unwrap();
            since(&mut s);
            s.check_failed();
            let failed = Some(ReadSaid::Failed(AdminReadFailure::Unreachable));
            assert_eq!(
                s.said_of(AdminSettingsObject::Config) == failed,
                said,
                "{label}"
            );
        }
        // The check's answer after an edit on the other page still settles
        // this page's setting.
        let (mut s, _) = not_known_on(Page::General);
        s.check_again(Page::General).unwrap();
        s.set("DEFAULT_USER_ROLE", text("user"));
        let mut made = result(AdminSettingsOutcome::Made);
        let read = with_general(settings(false, "pending", false));
        made.read = Some(holding(read, "WEBUI_URL", text("")));
        assert!(s.adopt_check(made));
        assert_eq!(s.changed(), vec!["DEFAULT_USER_ROLE".to_string()]);
        assert_eq!(s.notice_on(Page::General), Some(&SettingsNotice::Saved));
    }

    #[test]
    fn each_page_saves_and_reverts_only_its_own_changes() {
        use Page::{Authentication, General};
        let mut s = read_both();
        s.set("ENABLE_SIGNUP", flag(true));
        s.set("ENABLE_CHANNELS", flag(false));
        assert!(s.save_offered(General) && s.save_offered(Authentication));
        // Authentication's change asks first; General's Save doesn't ask.
        assert_eq!(s.ask(General), None);
        assert_eq!(s.asks(Authentication), vec![Ask::SignUps]);
        // Revert on one page leaves the other's change.
        let mut reverted = s.clone();
        assert!(reverted.revert(General));
        assert_eq!(reverted.changed(), vec!["ENABLE_SIGNUP".to_string()]);
        assert!(!reverted.revert_offered(General));
        // General's Save sends its change only, and the answer leaves
        // Authentication's in the draft, the notice said on General.
        let edit = s.start_save(General, None).unwrap();
        let keys: Vec<&str> = edit.changes.iter().map(|c| c.key.as_str()).collect();
        assert_eq!(keys, ["ENABLE_CHANNELS"]);
        let mut made = result(AdminSettingsOutcome::Made);
        let mut after = with_general(settings(false, "pending", false));
        after.settings[5].value = flag(false);
        made.read = Some(after);
        assert!(s.adopt_save(made));
        assert_eq!(s.changed(), vec!["ENABLE_SIGNUP".to_string()]);
        assert_eq!(s.notice_on(General), Some(&SettingsNotice::Saved));
        assert_eq!(s.notice_on(Authentication), None);
        // An edit on the other page keeps the notice; one on its page ends it.
        s.set("DEFAULT_USER_ROLE", text("user"));
        assert_eq!(s.notice_on(General), Some(&SettingsNotice::Saved));
        s.set("WEBUI_URL", text(""));
        assert_eq!(s.notice_on(General), None);
        // Either page's change holds the window's close.
        assert_eq!(s.leaving(), Leaving::Ask);
        // A save with no answer leaves only its own settings not known.
        s.start_save(General, None).unwrap();
        s.save_failed();
        assert_eq!(
            s.notice_on(General),
            Some(&SettingsNotice::NotKnown(vec!["WEBUI_URL".into()]))
        );
        assert_eq!(s.check_again(General).unwrap().changes.len(), 1);
    }

    #[test]
    fn turning_channels_off_asks_once_on_its_own_page_with_a_yes_good_for_that_draft() {
        use Page::{Authentication, General};
        // The read names off as the value that asks for both switches,
        // whatever either holds (core's table).
        let held = |channels: bool, encrypted: bool| {
            let mut r = with_general(settings(false, "pending", false));
            r = holding(r, "ENABLE_CHANNELS", flag(channels));
            r.settings[5].asks_when = Some(flag(false));
            r.settings.push(AdminSetting {
                key: "ENABLE_ENCRYPTED_CHANNELS".into(),
                value: flag(encrypted),
                asks_when: Some(flag(false)),
            });
            let mut s = SettingsState::new(ACCOUNT.into());
            let (g, _) = s.request(AdminSettingsObject::Config, 1).unwrap();
            assert!(s.adopt(g, r));
            s
        };
        let both_on = || held(true, true);
        // (held: Channels, Encrypted Channels; turned off) → asks
        type Row = ((bool, bool), &'static [&'static str], &'static [Ask]);
        let rows: [Row; 6] = [
            ((true, true), &["ENABLE_CHANNELS"], &[Ask::EncryptedChats]),
            (
                (true, true),
                &["ENABLE_ENCRYPTED_CHANNELS"],
                &[Ask::EncryptedChats],
            ),
            (
                (true, true),
                &["ENABLE_CHANNELS", "ENABLE_ENCRYPTED_CHANNELS"],
                &[Ask::EncryptedChats],
            ),
            // The other one off on the server still asks: it may be turned
            // on elsewhere before Save.
            ((true, false), &["ENABLE_CHANNELS"], &[Ask::EncryptedChats]),
            (
                (false, true),
                &["ENABLE_ENCRYPTED_CHANNELS"],
                &[Ask::EncryptedChats],
            ),
            ((true, true), &[], &[]),
        ];
        for ((channels, encrypted), off, asks) in rows {
            let mut s = held(channels, encrypted);
            s.set("WEBUI_URL", text(""));
            for key in off {
                assert!(s.set(key, flag(false)));
            }
            assert_eq!(s.asks(General), asks, "{channels} {encrypted} {off:?}");
        }
        // Turned on, or turned off and back on: nothing asks.
        let mut s = held(false, false);
        s.set("ENABLE_CHANNELS", flag(true));
        assert!(s.asks(General).is_empty());
        let mut s = both_on();
        s.set("ENABLE_CHANNELS", flag(false));
        s.set("ENABLE_CHANNELS", flag(true));
        s.set("WEBUI_URL", text(""));
        assert!(s.asks(General).is_empty());
        // Each page's Save asks only that page's questions.
        let mut s = both_on();
        s.set("ENABLE_SIGNUP", flag(true));
        s.set("ENABLE_CHANNELS", flag(false));
        assert_eq!(s.ask(General).unwrap().asks, vec![Ask::EncryptedChats]);
        assert_eq!(s.ask(Authentication).unwrap().asks, vec![Ask::SignUps]);
        // The Yes is good only for the draft it asked about.
        let asked = s.ask(General).unwrap();
        let mut edited = s.clone();
        edited.set("WEBUI_URL", text(""));
        assert_eq!(edited.start_save(General, Some(&asked)), None);
        let mut ended = s.clone();
        ended.change_ended();
        assert_eq!(ended.start_save(General, Some(&asked)), None);
        assert_eq!(s.clone().start_save(General, None), None);
        // An edit on the other page leaves this page's draft as asked.
        let mut other = s.clone();
        other.set("DEFAULT_USER_ROLE", text("user"));
        assert!(other.start_save(General, Some(&asked)).is_some());
        let edit = s.start_save(General, Some(&asked)).unwrap();
        let keys: Vec<&str> = edit.changes.iter().map(|c| c.key.as_str()).collect();
        assert_eq!(keys, ["ENABLE_CHANNELS"]);
    }

    #[test]
    fn a_limit_that_cant_be_sent_holds_its_pages_save() {
        // (typed, can be sent)
        let rows = [
            ("", true),
            ("4000", true),
            (" 12 ", true),
            ("0", false),
            ("-1", false),
            ("1.5", false),
            ("4k", false),
            ("99999999999999999999", false),
        ];
        for (typed, ok) in rows {
            let mut s = read_both();
            // Some text first, so the empty row is a change too.
            s.reads[0].as_mut().unwrap().settings[6].value = text("8000");
            s.set("ENABLE_SIGNUP", flag(true));
            assert!(s.set("TOOL_OUTPUT_MAX_CHARS", text(typed)), "{typed:?}");
            assert_eq!(s.invalid("TOOL_OUTPUT_MAX_CHARS"), !ok, "{typed:?}");
            assert_eq!(s.save_offered(Page::General), ok, "{typed:?}");
            assert!(s.save_offered(Page::Authentication), "{typed:?}");
        }
    }

    #[test]
    fn a_later_read_brings_each_shown_server_value_up_to_date() {
        let mut s = read(false, "pending");
        s.set("DEFAULT_USER_ROLE", text("user"));
        s.start_save(Page::Authentication, None).unwrap();
        let mut r = result(AdminSettingsOutcome::Refused);
        r.refusal = Some(AdminRefusal::ChangedElsewhere);
        r.changed_elsewhere = vec!["DEFAULT_USER_ROLE".into()];
        r.read = Some(settings(false, "admin", false));
        s.adopt_save(r);
        assert_eq!(s.on_server("DEFAULT_USER_ROLE"), Some(text("admin")));
        // Changed again on the server; the next read shows that value and
        // the retry is based on it.
        let (g, _) = s.request(AdminSettingsObject::Config, 5).unwrap();
        assert!(s.adopt(g, settings(false, "pending", false)));
        assert_eq!(s.on_server("DEFAULT_USER_ROLE"), Some(text("pending")));
        assert_eq!(
            s.clone()
                .start_save(Page::Authentication, None)
                .unwrap()
                .changes[0]
                .seen,
            text("pending")
        );
        // The server now holds the draft's value: no change, no note.
        let (g, _) = s.request(AdminSettingsObject::Config, 6).unwrap();
        assert!(s.adopt(g, settings(false, "user", false)));
        assert!(!s.unsaved());
        assert_eq!(s.on_server("DEFAULT_USER_ROLE"), None);
    }

    #[test]
    fn a_menu_pick_lands_only_while_its_menu_is_enabled() {
        // (state, menu) → enabled, and a pick from that menu changes the draft
        // exactly then (a menu opened before can still answer after).
        type Setup = fn(&mut SettingsState);
        let rows: [(&str, Setup, &str, &str, bool); 5] = [
            ("read", |_| {}, "DEFAULT_GROUP_ID", "g-crew", true),
            ("read", |_| {}, "DEFAULT_USER_ROLE", "user", true),
            (
                "groups unread",
                |s| {
                    let (g, _) = s.request(AdminSettingsObject::Config, 9).unwrap();
                    s.adopt(g, groups_unread(settings(false, "pending", false)));
                },
                "DEFAULT_GROUP_ID",
                "g-crew",
                false,
            ),
            (
                "groups unread",
                |s| {
                    let (g, _) = s.request(AdminSettingsObject::Config, 9).unwrap();
                    s.adopt(g, groups_unread(settings(false, "pending", false)));
                },
                "DEFAULT_USER_ROLE",
                "user",
                true,
            ),
            (
                "a save out",
                |s| {
                    s.set("ADMIN_EMAIL", text("office@example.test"));
                    s.start_save(Page::Authentication, None);
                },
                "DEFAULT_USER_ROLE",
                "user",
                false,
            ),
        ];
        for (label, setup, key, value, enabled) in rows {
            let mut s = read(false, "pending");
            setup(&mut s);
            assert_eq!(s.menu_enabled(key), enabled, "{label} {key}");
            assert_eq!(s.pick(key, text(value)), enabled, "{label} {key}");
            assert_eq!(s.value(key) == Some(text(value)), enabled, "{label} {key}");
        }
    }
}
