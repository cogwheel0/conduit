//! The Admin Panel's settings pages: the server's admin config, as the
//! daemon reads it (`admin.settings.get`), and a draft of the admin's
//! changes over it, saved together (`admin.settings.save`).
//!
//! | State | Fields | Allows |
//! |---|---|---|
//! | not read | `read` none, no read out | the page reads ([`SettingsState::wanted`]) |
//! | read | `read` some | edits into the draft; Save when the draft has a change (asked first when [`SettingsState::asks`] names one), Revert |
//! | saving | `saving` | nothing else changes in the window; a read out is dropped, the save's answer brings the settings |
//!
//! Each change keeps the value shown when it was made (`seen`): a save is
//! refused, with nothing sent, when the server no longer holds it. The
//! draft keeps the admin's changes over whatever the server has now, as the
//! permissions editor does: a read never drops a change unless the server
//! now holds that very value.

use std::collections::BTreeMap;

use conduit_protocol::{
    AdminReadFailure, AdminRefusal, AdminSettingChange, AdminSettingValue, AdminSettings,
    AdminSettingsEdit, AdminSettingsOutcome, AdminSettingsQuery, AdminSettingsResult,
};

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

/// A change in the draft that asks first.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord)]
pub enum Ask {
    /// Sign-ups turned on.
    SignUps,
    /// The default role made Admin.
    AdminRole,
    /// The admin contact shown.
    Contact,
}

/// The question before a save: its Yes is good only for the draft it asked
/// about (no edit since) and while no change ended in the window since.
#[derive(Clone, Debug, PartialEq)]
pub struct AskedSettings {
    pub asks: Vec<Ask>,
    edits: u64,
    ended: u64,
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
    /// The settings as last read.
    pub read: Option<AdminSettings>,
    /// The first read failed: nothing to draw.
    pub failure: Option<AdminReadFailure>,
    /// A read after the last good one failed: the settings stay as read.
    pub refresh_failed: bool,
    changes: BTreeMap<String, Change>,
    /// The read out, by the window's counter (0: none).
    generation: u64,
    /// Bumped by every edit of the draft.
    edits: u64,
    /// Bumped when a change in the window ends.
    ended: u64,
    pub saving: bool,
    pub notice: Option<SettingsNotice>,
}

impl SettingsState {
    pub fn new(account_id: String) -> Self {
        Self {
            account_id,
            not_admin: false,
            busy_elsewhere: false,
            read: None,
            failure: None,
            refresh_failed: false,
            changes: BTreeMap::new(),
            generation: 0,
            edits: 0,
            ended: 0,
            saving: false,
            notice: None,
        }
    }

    /// Whether the page is to read now: never read, and no read out.
    pub fn wanted(&self) -> bool {
        !self.not_admin && self.read.is_none() && self.generation == 0 && !self.saving
    }

    /// A read numbered by the window's counter; none while a save is out
    /// (its answer brings the settings) or once the admin role is gone.
    pub fn request(&mut self, generation: u64) -> Option<(u64, AdminSettingsQuery)> {
        if self.not_admin || self.saving {
            return None;
        }
        self.generation = generation;
        Some((
            generation,
            AdminSettingsQuery {
                account_id: self.account_id.clone(),
            },
        ))
    }

    /// A read that ended without an answer (the session went): nothing is
    /// out any more.
    pub fn read_ended(&mut self, generation: u64) {
        if generation == self.generation {
            self.generation = 0;
        }
    }

    /// A read's answer; false when an older ask's, or another account's.
    pub fn adopt(&mut self, generation: u64, reply: AdminSettings) -> bool {
        if generation == 0 || generation != self.generation || reply.account_id != self.account_id {
            return false;
        }
        self.generation = 0;
        self.take_read(reply, false);
        true
    }

    /// `reply` becomes what the page shows. With `rebase`, each change's
    /// `seen` becomes what the server now holds (after a refusal that says
    /// so, or a save of this draft); otherwise it stays, so a value changed
    /// on the server since is refused at the next save, never written over
    /// unseen.
    fn take_read(&mut self, reply: AdminSettings, rebase: bool) {
        match reply.failure {
            Some(AdminReadFailure::NotAdmin) => {
                self.not_admin = true;
                self.failure = Some(AdminReadFailure::NotAdmin);
            }
            Some(_) if self.read.is_some() => self.refresh_failed = true,
            Some(f) => self.failure = Some(f),
            None => {
                self.failure = None;
                self.refresh_failed = false;
                let held = |key: &str| {
                    reply
                        .settings
                        .iter()
                        .find(|s| s.key == key)
                        .map(|s| s.value.clone())
                };
                // A change to a setting no longer drawn goes with it, and one
                // the server now holds is no change.
                self.changes.retain(|key, change| match held(key) {
                    Some(now) => {
                        if rebase {
                            change.seen = now.clone();
                        }
                        now != change.value
                    }
                    None => false,
                });
                self.read = Some(reply);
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
        self.read
            .as_ref()?
            .settings
            .iter()
            .find(|s| s.key == key)
            .map(|s| s.value.clone())
    }

    /// Whether the page draws `key` (the server holds it).
    pub fn shows(&self, key: &str) -> bool {
        self.held(key).is_some()
    }

    /// Whether the draft can be edited now.
    pub fn editable(&self) -> bool {
        self.read.is_some() && !self.saving && !self.not_admin
    }

    /// Sets `key` in the draft; false when nothing changed (not editable,
    /// not drawn, or already that value).
    pub fn set(&mut self, key: &str, value: AdminSettingValue) -> bool {
        if !self.editable() {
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
        self.edits += 1;
        self.notice = None;
        true
    }

    pub fn unsaved(&self) -> bool {
        !self.changes.is_empty()
    }

    /// The settings changed in the draft, by key.
    pub fn changed(&self) -> Vec<String> {
        self.changes.keys().cloned().collect()
    }

    pub fn revert_offered(&self) -> bool {
        self.unsaved() && !self.saving
    }

    /// Drops every change.
    pub fn revert(&mut self) -> bool {
        if !self.revert_offered() {
            return false;
        }
        self.changes.clear();
        self.edits += 1;
        self.notice = None;
        true
    }

    /// The save Save would send, exactly when it would send one: the page
    /// read, a change in the draft, no change out anywhere in the window.
    fn save_of(&self) -> Option<AdminSettingsEdit> {
        if self.read.is_none()
            || self.changes.is_empty()
            || self.saving
            || self.busy_elsewhere
            || self.not_admin
        {
            return None;
        }
        Some(AdminSettingsEdit {
            account_id: self.account_id.clone(),
            changes: self
                .changes
                .iter()
                .map(|(key, c)| AdminSettingChange {
                    key: key.clone(),
                    value: c.value.clone(),
                    seen: c.seen.clone(),
                })
                .collect(),
        })
    }

    /// Save is enabled exactly when pressing it sends the save, or asks
    /// about it first.
    pub fn save_offered(&self) -> bool {
        self.save_of().is_some()
    }

    /// The changes in the draft that ask first: each one whose value is the
    /// one the server names ([`AdminSetting::asks_when`]) and that the
    /// server doesn't hold already.
    ///
    /// [`AdminSetting::asks_when`]: conduit_protocol::AdminSetting
    pub fn asks(&self) -> Vec<Ask> {
        let Some(read) = self.read.as_ref() else {
            return vec![];
        };
        let mut asks: Vec<Ask> = read
            .settings
            .iter()
            .filter(|s| {
                let when = s.asks_when.as_ref();
                when.is_some()
                    && self.changes.get(&s.key).map(|c| &c.value) == when
                    && Some(&s.value) != when
            })
            .filter_map(|s| match s.key.as_str() {
                "ENABLE_SIGNUP" => Some(Ask::SignUps),
                "DEFAULT_USER_ROLE" => Some(Ask::AdminRole),
                "SHOW_ADMIN_DETAILS" => Some(Ask::Contact),
                _ => None,
            })
            .collect();
        asks.sort();
        asks
    }

    /// The question before a save, when the draft holds a change that asks
    /// first.
    pub fn ask(&self) -> Option<AskedSettings> {
        self.save_of()?;
        let asks = self.asks();
        (!asks.is_empty()).then_some(AskedSettings {
            asks,
            edits: self.edits,
            ended: self.ended,
        })
    }

    /// Starts the save: at once when nothing asks first, or with the Yes of
    /// a question still good (the same draft, nothing ended since).
    pub fn start_save(&mut self, asked: Option<&AskedSettings>) -> Option<AdminSettingsEdit> {
        let edit = self.save_of()?;
        let asks = self.asks();
        if !asks.is_empty() {
            let a = asked?;
            if a.edits != self.edits || a.ended != self.ended || a.asks != asks {
                return None;
            }
        }
        self.saving = true;
        // A read out is older than the save: its answer is dropped.
        self.generation = 0;
        self.notice = None;
        Some(edit)
    }

    /// The save's answer. False when none is out, or for another account.
    pub fn adopt_save(&mut self, result: AdminSettingsResult) -> bool {
        if !self.saving || result.account_id != self.account_id {
            return false;
        }
        self.saving = false;
        self.ended += 1;
        let read = result.read.filter(|r| r.account_id == self.account_id);
        let read_ok = read.as_ref().is_some_and(|r| r.failure.is_none());
        self.notice = match result.outcome {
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
        // A read the save brought: after this draft's own write, or after a
        // refusal that says the server changed, each change is now based on
        // it; after any other refusal it only shows what the server holds.
        let rebase = !matches!(result.outcome, AdminSettingsOutcome::Refused)
            || result.refusal == Some(AdminRefusal::ChangedElsewhere);
        if let Some(read) = read {
            self.take_read(read, rebase);
        }
        if result.outcome == AdminSettingsOutcome::Made {
            // Made: every change was read back as sent, so none is left.
            self.changes.clear();
        }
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
        self.notice = Some(SettingsNotice::NotKnown(self.changed()));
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
        self.generation = 0;
        if self.failure == Some(AdminReadFailure::NotAdmin) {
            self.failure = None;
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
            self.edits += 1;
        }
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
        }
    }

    fn text(t: &str) -> AdminSettingValue {
        AdminSettingValue {
            flag: None,
            text: Some(t.into()),
        }
    }

    fn settings(signup: bool, role: &str, contact: bool) -> AdminSettings {
        AdminSettings {
            account_id: ACCOUNT.into(),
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
            failure: None,
        }
    }

    fn read(signup: bool, role: &str) -> SettingsState {
        let mut s = SettingsState::new(ACCOUNT.into());
        let (g, _) = s.request(1).unwrap();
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
                    s.start_save(None);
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
            assert_eq!(s.save_offered(), offered, "{label}");
            // The predicate and the request agree.
            let mut sent = s.clone();
            assert_eq!(sent.start_save(None).is_some(), offered, "{label}");
        }
        // Never read: nothing to edit or save.
        let mut fresh = SettingsState::new(ACCOUNT.into());
        assert!(!fresh.set("ENABLE_SIGNUP", flag(true)));
        assert!(!fresh.save_offered());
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
        let (g, _) = s.request(2).unwrap();
        assert!(s.adopt(g, settings(false, "admin", false)));
        let edit = s.start_save(None).unwrap();
        assert_eq!(edit.changes.len(), 1);
        assert_eq!(edit.changes[0].value, text("user"));
        assert_eq!(edit.changes[0].seen, text("pending"));
    }

    #[test]
    fn changes_that_ask_first_need_a_yes_good_for_that_draft_with_nothing_ended_since() {
        let mut s = read(false, "pending");
        s.set("DEFAULT_GROUP_ID", text("g-crew"));
        assert_eq!(s.ask(), None, "nothing asks first");
        s.set("ENABLE_SIGNUP", flag(true));
        s.set("DEFAULT_USER_ROLE", text("admin"));
        let asked = s.ask().unwrap();
        assert_eq!(asked.asks, vec![Ask::SignUps, Ask::AdminRole]);
        // Not without the Yes.
        assert_eq!(s.clone().start_save(None), None);
        // An edit since: the Yes is no longer good.
        let mut edited = s.clone();
        edited.set("DEFAULT_GROUP_ID", text(""));
        assert_eq!(edited.start_save(Some(&asked)), None);
        // A change ended elsewhere since: no longer good either.
        let mut ended = s.clone();
        ended.change_ended();
        assert_eq!(ended.start_save(Some(&asked)), None);
        // Good.
        let edit = s.start_save(Some(&asked)).unwrap();
        assert_eq!(edit.changes.len(), 3);
        // Turning a setting off, or one the server already holds, doesn't ask.
        let mut on = SettingsState::new(ACCOUNT.into());
        let (g, _) = on.request(3).unwrap();
        on.adopt(g, settings(true, "admin", true));
        on.set("ENABLE_SIGNUP", flag(false));
        on.set("SHOW_ADMIN_DETAILS", flag(false));
        assert!(on.asks().is_empty());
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
            s.start_save(None).unwrap();
            assert!(s.adopt_save(r), "{label}");
            assert!(!s.saving, "{label}: busy ends");
            assert_eq!(s.notice, notice, "{label}");
            assert_eq!(s.changed().len(), left, "{label}: changes left");
        }
        // Changed elsewhere: the page shows the server's value, the change
        // kept and now based on it, so Save sends it.
        let mut s = read(false, "pending");
        s.set("DEFAULT_USER_ROLE", text("user"));
        s.start_save(None);
        let mut r = result(AdminSettingsOutcome::Refused);
        r.refusal = Some(AdminRefusal::ChangedElsewhere);
        r.read = Some(settings(false, "admin", false));
        s.adopt_save(r);
        assert_eq!(s.value("DEFAULT_USER_ROLE"), Some(text("user")));
        assert_eq!(s.start_save(None).unwrap().changes[0].seen, text("admin"));
        // Any other refusal shows the server's values without basing the
        // changes on them.
        let mut s = read(false, "pending");
        s.set("DEFAULT_USER_ROLE", text("user"));
        s.start_save(None);
        let mut r = result(AdminSettingsOutcome::Refused);
        r.refusal = Some(AdminRefusal::Other);
        r.read = Some(settings(false, "admin", false));
        s.adopt_save(r);
        assert_eq!(s.start_save(None).unwrap().changes[0].seen, text("pending"));
    }

    #[test]
    fn a_late_answer_changes_nothing_it_was_not_asked_about() {
        let mut s = read(false, "pending");
        // A read asked before a save started is dropped when it answers.
        let (old, _) = s.request(2).unwrap();
        s.set("DEFAULT_GROUP_ID", text("g-crew"));
        s.start_save(None);
        assert_eq!(s.request(3), None, "no read while a save is out");
        assert!(!s.adopt(old, settings(true, "admin", true)));
        assert_eq!(s.value("ENABLE_SIGNUP"), Some(flag(false)));
        // Another account's answer, or an answer with no save out, is dropped.
        let mut other = result(AdminSettingsOutcome::Made);
        other.account_id = "account-2".into();
        assert!(!s.adopt_save(other));
        assert!(s.adopt_save(result(AdminSettingsOutcome::Made)));
        assert!(!s.adopt_save(result(AdminSettingsOutcome::Made)));
        // An older read answering after a newer one is dropped.
        let (first, _) = s.request(4).unwrap();
        let (second, _) = s.request(5).unwrap();
        assert!(!s.adopt(first, settings(true, "admin", true)));
        assert!(s.adopt(second, settings(false, "user", false)));
        assert_eq!(s.value("DEFAULT_USER_ROLE"), Some(text("user")));
    }

    #[test]
    fn a_read_keeps_the_draft_and_fails_without_unreading() {
        let mut s = read(false, "pending");
        s.set("DEFAULT_GROUP_ID", text("g-crew"));
        let (g, _) = s.request(2).unwrap();
        let mut failed = settings(false, "pending", false);
        failed.failure = Some(AdminReadFailure::Unreachable);
        assert!(s.adopt(g, failed));
        assert!(s.refresh_failed);
        assert_eq!(s.value("DEFAULT_GROUP_ID"), Some(text("g-crew")));
        // The server now holds the very value: no change any more.
        let (g, _) = s.request(3).unwrap();
        let mut same = settings(false, "pending", false);
        same.settings[2].value = text("g-crew");
        assert!(s.adopt(g, same));
        assert!(!s.unsaved());
        // Not an admin: said by the read.
        let (g, _) = s.request(4).unwrap();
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
        saving.start_save(None);
        assert_eq!(saving.leaving(), Leaving::Refused);
        saving.discard();
        assert!(saving.unsaved(), "nothing discarded while saving");
        s.discard();
        assert_eq!(s.leaving(), Leaving::Go);
        // A call that failed with no answer: not known, never failed.
        let mut lost = read(false, "pending");
        lost.set("ADMIN_EMAIL", text("office@example.test"));
        lost.start_save(None);
        lost.save_failed();
        assert_eq!(
            lost.notice,
            Some(SettingsNotice::NotKnown(vec!["ADMIN_EMAIL".into()]))
        );
        assert!(!lost.saving);
    }
}
