//! What Settings › Hermes Agent's gateway settings (Chat, Safety,
//! Archiving) hold, apart from drawing them and asking the daemon.
//!
//! The section is read whole; each setting is changed on its own, and the
//! daemon decides a change's outcome from a read of the gateway made after
//! it. Each thing that can be busy has its own completion: a setting's
//! change owns only that setting's value, notice and busy flag; a read of
//! the section owns the values of the settings with no change out.
//!
//! | State | Fields | Allows |
//! |---|---|---|
//! | unread | `section` = `None` | a read |
//! | reading | `section` = `Loading`, read out | a newer read; nothing changes |
//! | shown | `section` = `Ready` | a change of any setting with none out; a read; a read asked before a setting's last change ended leaves that setting alone |
//! | change out | `saves[key]` = seq | no second change of `key`; other settings change; a read leaves `key` alone |
//! | read-only | `read_only` = read seq | no change, until a read asked after it lands |
//! | failed / unavailable | `section` = `Failed` / `Unavailable` | a read (Try Again) |
//! | draft (the view's [`AgentFields`]) | one uncommitted edit per field: the value shown when it began, its connection and profile (the store's epoch), its problem | sent against that value; ends when sent, typed back, or the epoch moves; none while the field's change is out or the section is read-only (the field takes no typing) |
//! | sheet asked | `Opened` with the epoch | Yes changes only under the same connection and profile; every Off of approvals and every turning-off of Hide Secrets is asked, whatever is shown |
//!
//! A change goes out as one request at most, checked against the
//! connection right before it leaves; the daemon compares the value shown
//! exactly, an unreadable one by its fingerprint.
//!
//! [`AgentFields`]: crate::views::settings::hermes_agent::AgentFields
//!
//! A change ends with an answer or an error, and either way only its own
//! setting is let go: its `saves` entry goes, its value becomes what the
//! read after it showed (or, with none, what the store held just before
//! it: the last read, not the older value an edit began against) and its
//! notice says how it ended. An answer for a change that is no longer the
//! one out for its setting is dropped. A read is taken only if it is the
//! newest taken; it never touches a setting with a change out, nor one
//! whose last change ended after the read was asked (`ended`: the read
//! sequence current when it ended), and it clears the notices of the
//! settings it sets. Another connection in use
//! starts from nothing ([`AgentSettings::default`]), and the store's
//! generation drops every answer asked before.

use std::collections::HashMap;

use conduit_protocol::{
    ErrorCode, HermesSettingChange, HermesSettingDto, HermesSettingOutcome, HermesSettingReason,
    HermesSettingValueDto, HermesSettingsDto, RpcError,
};

/// The settings' keys in the gateway's config.
pub mod keys {
    pub const PERSONALITY: &str = "display.personality";
    pub const TIMEZONE: &str = "timezone";
    pub const SHOW_REASONING: &str = "display.show_reasoning";
    pub const IMAGE_INPUT: &str = "agent.image_input_mode";
    pub const APPROVAL_MODE: &str = "approvals.mode";
    pub const APPROVAL_TIMEOUT: &str = "approvals.timeout";
    pub const ALLOWED_COMMANDS: &str = "command_allowlist";
    pub const REDACT_SECRETS: &str = "security.redact_secrets";
    pub const CHECKPOINTS: &str = "checkpoints.enabled";
    pub const AUTO_ARCHIVE: &str = "sessions.auto_archive";
    pub const AUTO_ARCHIVE_DAYS: &str = "sessions.auto_archive_days";
    /// The default model's (Model): 0 is automatic.
    pub const CONTEXT_LENGTH: &str = "model_context_length";
    /// Blank until set: Hermes then uses medium.
    pub const REASONING_EFFORT: &str = "agent.reasoning_effort";
    pub const SERVICE_TIER: &str = "agent.service_tier";
    /// The settings drawn in the Model section, which follow its read-only
    /// state ([`crate::stores::hermes_admin::HermesAdminStore::model_section_read_only`]).
    pub const MODEL_SECTION: [&str; 3] = [CONTEXT_LENGTH, REASONING_EFFORT, SERVICE_TIER];
}

/// A number setting's bounds, as core checks them.
pub fn bounds(key: &str) -> Option<(i64, i64)> {
    match key {
        keys::APPROVAL_TIMEOUT => Some((1, 3600)),
        keys::AUTO_ARCHIVE_DAYS => Some((1, 3650)),
        keys::CONTEXT_LENGTH => Some((1024, 10_000_000)),
        _ => None,
    }
}

/// The section as the last read taken left it.
#[derive(Clone, Debug, PartialEq)]
pub enum Section {
    Loading,
    Ready,
    /// The connection is not a Desktop Gateway (an API server).
    Unavailable,
    Failed,
}

/// What a setting says under it after a change, or after a value typed
/// in could not be sent.
#[derive(Clone, Debug, PartialEq)]
pub enum Notice {
    /// The gateway refused the change, or couldn't be asked.
    SaveFailed,
    /// Not confirmed; the setting shows what the gateway has now.
    OutcomeUnknown,
    /// Not confirmed, and the gateway couldn't be read again.
    OutcomeUnverified,
    /// Changed on the gateway meanwhile; the setting shows what it has now.
    ChangedElsewhere,
    /// The gateway didn't keep it (said once; the section is read-only).
    NotStored,
    TimeZoneUnknown(String),
    OutOfRange {
        min: i64,
        max: i64,
    },
    CommandInvalid,
}

/// One setting as shown.
#[derive(Clone, Debug, PartialEq)]
pub struct Field {
    pub key: String,
    pub value: HermesSettingValueDto,
    pub choices: Vec<String>,
}

/// A read of the section, as asked.
#[derive(Clone, Copy, Debug)]
pub struct ReadTicket {
    seq: u64,
}

/// A change of one setting, as asked.
#[derive(Clone, Debug)]
pub struct SaveTicket {
    pub key: String,
    seq: u64,
    pub value: HermesSettingValueDto,
    pub seen: HermesSettingValueDto,
}

#[derive(Clone, Debug)]
struct Save {
    seq: u64,
    /// What the store held just before the change showed its value (the
    /// last read): put back when the change ends with nothing read after.
    /// Not `seen`, the value the edit began against, which may be older.
    rollback: HermesSettingValueDto,
}

#[derive(Clone, Debug, Default)]
pub struct AgentSettings {
    pub section: Option<Section>,
    fields: Vec<Field>,
    saves: HashMap<String, Save>,
    notices: HashMap<String, Notice>,
    /// Each setting's last change: the read sequence current when it
    /// ended. A read asked at or before it never draws that setting.
    ended: HashMap<String, u64>,
    /// Set by a change the gateway didn't keep: the read seq asked last
    /// then. Only a read asked after it lets changes go again.
    read_only: Option<u64>,
    reads_asked: u64,
    reads_taken: u64,
    saves_asked: u64,
}

impl AgentSettings {
    pub fn field(&self, key: &str) -> Option<&Field> {
        self.fields.iter().find(|f| f.key == key)
    }

    pub fn notice(&self, key: &str) -> Option<&Notice> {
        self.notices.get(key)
    }

    /// A change of `key` is out: its control waits.
    pub fn busy(&self, key: &str) -> bool {
        self.saves.contains_key(key)
    }

    /// Changes wait until the section is read again.
    pub fn read_only(&self) -> bool {
        self.read_only.is_some()
    }

    /// Whether `key` can be changed now.
    pub fn can_change(&self, key: &str) -> bool {
        self.section == Some(Section::Ready)
            && self.read_only.is_none()
            && !self.busy(key)
            && self.field(key).is_some()
    }

    /// A read of the section about to be asked.
    pub fn ask_read(&mut self) -> ReadTicket {
        self.reads_asked += 1;
        if self.section != Some(Section::Ready) {
            self.section = Some(Section::Loading);
        }
        ReadTicket {
            seq: self.reads_asked,
        }
    }

    /// The read `ticket` asked answered: taken unless a newer read was
    /// taken first. Whether it was.
    pub fn answer_read(
        &mut self,
        ticket: ReadTicket,
        answer: Result<HermesSettingsDto, RpcError>,
    ) -> bool {
        if ticket.seq <= self.reads_taken {
            return false;
        }
        self.reads_taken = ticket.seq;
        match answer {
            Ok(dto) if !dto.available => {
                self.section = Some(Section::Unavailable);
                self.fields.clear();
            }
            Ok(dto) => {
                let read: Vec<Field> = dto.settings.into_iter().map(field_from).collect();
                // A setting with a change out keeps what it shows; the
                // change's own ending sets it. One whose last change ended
                // after this read was asked keeps what that change left.
                let left_alone = |key: &str| {
                    self.saves.contains_key(key)
                        || self.ended.get(key).is_some_and(|&at| at >= ticket.seq)
                };
                let kept: HashMap<String, Field> = self
                    .fields
                    .iter()
                    .filter(|f| left_alone(&f.key))
                    .map(|f| (f.key.clone(), f.clone()))
                    .collect();
                self.notices.retain(|key, _| left_alone(key));
                self.fields = read
                    .into_iter()
                    .map(|f| kept.get(&f.key).cloned().unwrap_or(f))
                    .collect();
                self.section = Some(Section::Ready);
                if self.read_only.is_some_and(|since| ticket.seq > since) {
                    self.read_only = None;
                }
            }
            Err(_) => {
                if self.section != Some(Section::Ready) {
                    self.section = Some(Section::Failed);
                }
            }
        }
        true
    }

    /// A change of `key` to `value`, made where the setting showed `seen`:
    /// none when it can't be changed now. The setting shows `value` while
    /// the change is out.
    pub fn begin_save(
        &mut self,
        key: &str,
        value: HermesSettingValueDto,
        seen: HermesSettingValueDto,
    ) -> Option<SaveTicket> {
        if !self.can_change(key) {
            return None;
        }
        self.saves_asked += 1;
        let seq = self.saves_asked;
        let rollback = self.field(key).map(|f| f.value.clone())?;
        self.saves.insert(key.to_string(), Save { seq, rollback });
        self.notices.remove(key);
        if let Some(field) = self.fields.iter_mut().find(|f| f.key == key) {
            field.value = value.clone();
        }
        Some(SaveTicket {
            key: key.to_string(),
            seq,
            value,
            seen,
        })
    }

    /// A value typed in for `key` that can't be sent: said, nothing sent.
    pub fn refuse_typed(&mut self, key: &str, notice: Notice) {
        if !self.busy(key) {
            self.notices.insert(key.to_string(), notice);
        }
    }

    /// What was typed for `key` ended on a value that can be sent, or went
    /// back to what is shown: its problem goes (a change's notice stays).
    pub fn clear_typed(&mut self, key: &str) {
        if matches!(
            self.notices.get(key),
            Some(Notice::OutOfRange { .. } | Notice::CommandInvalid)
        ) {
            self.notices.remove(key);
        }
    }

    /// The change `ticket` asked ended. Whether it was taken (it is the
    /// change out for its setting).
    pub fn end_save(
        &mut self,
        ticket: &SaveTicket,
        answer: Result<HermesSettingChange, RpcError>,
    ) -> bool {
        let Some(save) = self.saves.get(&ticket.key) else {
            return false;
        };
        if save.seq != ticket.seq {
            return false;
        }
        let save = self.saves.remove(&ticket.key).expect("checked above");
        self.ended.insert(ticket.key.clone(), self.reads_asked);
        let (value, notice) = match answer {
            Ok(change) => {
                let read = change.setting.as_ref().map(|s| s.value.clone());
                if let Some(setting) = &change.setting
                    && let Some(field) = self.fields.iter_mut().find(|f| f.key == ticket.key)
                {
                    field.choices = setting.choices.clone();
                }
                let notice = match (change.outcome, change.reason) {
                    (HermesSettingOutcome::Made, _) => None,
                    (HermesSettingOutcome::Unknown, Some(HermesSettingReason::Unverified)) => {
                        Some(Notice::OutcomeUnverified)
                    }
                    (HermesSettingOutcome::Unknown, _) => Some(Notice::OutcomeUnknown),
                    (HermesSettingOutcome::Refused, reason) => {
                        Some(refusal(reason, &ticket.key, &ticket.value))
                    }
                };
                if notice == Some(Notice::NotStored) {
                    self.read_only = Some(self.reads_asked);
                }
                (read.unwrap_or(save.rollback), notice)
            }
            // The daemon couldn't be asked, or lost the answer.
            Err(e)
                if matches!(
                    e.code,
                    ErrorCode::Timeout
                        | ErrorCode::ConnectionFailed
                        | ErrorCode::Offline
                        | ErrorCode::DaemonUnavailable
                        | ErrorCode::ShuttingDown
                ) =>
            {
                (save.rollback, Some(Notice::OutcomeUnverified))
            }
            Err(_) => (save.rollback, Some(Notice::SaveFailed)),
        };
        if let Some(field) = self.fields.iter_mut().find(|f| f.key == ticket.key) {
            field.value = value;
        }
        match notice {
            Some(n) => {
                self.notices.insert(ticket.key.clone(), n);
            }
            None => {
                self.notices.remove(&ticket.key);
            }
        }
        true
    }
}

fn field_from(dto: HermesSettingDto) -> Field {
    Field {
        key: dto.key,
        value: dto.value,
        choices: dto.choices,
    }
}

fn refusal(
    reason: Option<HermesSettingReason>,
    key: &str,
    value: &HermesSettingValueDto,
) -> Notice {
    match reason {
        Some(HermesSettingReason::ChangedElsewhere) => Notice::ChangedElsewhere,
        Some(HermesSettingReason::NotStored) => Notice::NotStored,
        Some(HermesSettingReason::TimeZoneUnknown) => {
            Notice::TimeZoneUnknown(value.text.clone().unwrap_or_default())
        }
        Some(HermesSettingReason::OutOfRange) => match bounds(key) {
            Some((min, max)) => Notice::OutOfRange { min, max },
            None => Notice::SaveFailed,
        },
        Some(HermesSettingReason::CommandInvalid) => Notice::CommandInvalid,
        _ => Notice::SaveFailed,
    }
}

/// A value that holds a number.
pub fn number(n: i64) -> HermesSettingValueDto {
    HermesSettingValueDto {
        number: Some(n),
        ..Default::default()
    }
}

/// A value that holds a flag.
pub fn flag(on: bool) -> HermesSettingValueDto {
    HermesSettingValueDto {
        flag: Some(on),
        ..Default::default()
    }
}

/// A value that holds a name.
pub fn text(s: impl Into<String>) -> HermesSettingValueDto {
    HermesSettingValueDto {
        text: Some(s.into()),
        ..Default::default()
    }
}

/// A value that holds a list.
pub fn items(list: Vec<String>) -> HermesSettingValueDto {
    HermesSettingValueDto {
        items: Some(list),
        ..Default::default()
    }
}

/// Why `command` can't be added to `list`, or none when it can.
pub fn command_problem(list: &[String], command: &str) -> Option<Notice> {
    let bad = command.trim().is_empty()
        || command != command.trim()
        || command.contains(['\n', '\r'])
        || list.iter().any(|c| c == command);
    bad.then_some(Notice::CommandInvalid)
}

/// `typed` as a value for number setting `key`, or why it can't be sent.
/// The context length left empty is automatic (0).
pub fn parse_number(key: &str, typed: &str) -> Result<HermesSettingValueDto, Notice> {
    let (min, max) = bounds(key).unwrap_or((i64::MIN, i64::MAX));
    if key == keys::CONTEXT_LENGTH && typed.trim().is_empty() {
        return Ok(number(0));
    }
    typed
        .trim()
        .parse::<i64>()
        .ok()
        .filter(|n| (min..=max).contains(n))
        .map(number)
        .ok_or(Notice::OutOfRange { min, max })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn dto(pairs: &[(&str, HermesSettingValueDto)]) -> HermesSettingsDto {
        HermesSettingsDto {
            available: true,
            settings: pairs
                .iter()
                .map(|(k, v)| HermesSettingDto {
                    key: k.to_string(),
                    value: v.clone(),
                    choices: vec![],
                })
                .collect(),
        }
    }

    fn shown() -> AgentSettings {
        let mut s = AgentSettings::default();
        let t = s.ask_read();
        assert!(s.answer_read(
            t,
            Ok(dto(&[
                (keys::APPROVAL_TIMEOUT, number(300)),
                (keys::CHECKPOINTS, flag(false)),
            ]))
        ));
        s
    }

    fn change(
        outcome: HermesSettingOutcome,
        reason: Option<HermesSettingReason>,
        value: Option<HermesSettingValueDto>,
    ) -> HermesSettingChange {
        HermesSettingChange {
            outcome,
            reason,
            setting: value.map(|value| HermesSettingDto {
                key: keys::APPROVAL_TIMEOUT.into(),
                value,
                choices: vec![],
            }),
        }
    }

    fn value(s: &AgentSettings, key: &str) -> HermesSettingValueDto {
        s.field(key).unwrap().value.clone()
    }

    fn rpc_error(code: ErrorCode) -> RpcError {
        RpcError::new(code)
    }

    #[test]
    fn a_change_is_busy_only_while_its_call_is_out_on_every_ending() {
        let endings: Vec<Result<HermesSettingChange, RpcError>> = vec![
            Ok(change(HermesSettingOutcome::Made, None, Some(number(60)))),
            Ok(change(
                HermesSettingOutcome::Refused,
                Some(HermesSettingReason::Failed),
                None,
            )),
            Ok(change(
                HermesSettingOutcome::Unknown,
                Some(HermesSettingReason::Unverified),
                None,
            )),
            Err(rpc_error(ErrorCode::ConnectionFailed)),
            Err(rpc_error(ErrorCode::SessionExpired)),
        ];
        for ending in endings {
            let mut s = shown();
            let t = s
                .begin_save(keys::APPROVAL_TIMEOUT, number(60), number(300))
                .unwrap();
            assert!(s.busy(keys::APPROVAL_TIMEOUT));
            assert!(
                s.begin_save(keys::APPROVAL_TIMEOUT, number(61), number(60))
                    .is_none()
            );
            assert!(s.end_save(&t, ending));
            assert!(!s.busy(keys::APPROVAL_TIMEOUT));
            assert!(s.can_change(keys::APPROVAL_TIMEOUT));
        }
    }

    #[test]
    fn a_change_ends_on_what_the_read_after_it_showed_or_on_the_value_it_replaced() {
        let mut s = shown();
        let t = s
            .begin_save(keys::APPROVAL_TIMEOUT, number(60), number(300))
            .unwrap();
        assert_eq!(
            value(&s, keys::APPROVAL_TIMEOUT),
            number(60),
            "shown while out"
        );
        s.end_save(
            &t,
            Ok(change(
                HermesSettingOutcome::Unknown,
                None,
                Some(number(45)),
            )),
        );
        assert_eq!(value(&s, keys::APPROVAL_TIMEOUT), number(45));
        assert_eq!(
            s.notice(keys::APPROVAL_TIMEOUT),
            Some(&Notice::OutcomeUnknown)
        );

        let t = s
            .begin_save(keys::APPROVAL_TIMEOUT, number(90), number(45))
            .unwrap();
        assert_eq!(
            s.notice(keys::APPROVAL_TIMEOUT),
            None,
            "a new change clears it"
        );
        s.end_save(
            &t,
            Ok(change(
                HermesSettingOutcome::Unknown,
                Some(HermesSettingReason::Unverified),
                None,
            )),
        );
        assert_eq!(value(&s, keys::APPROVAL_TIMEOUT), number(45));
        assert_eq!(
            s.notice(keys::APPROVAL_TIMEOUT),
            Some(&Notice::OutcomeUnverified)
        );

        let t = s
            .begin_save(keys::APPROVAL_TIMEOUT, number(90), number(45))
            .unwrap();
        s.end_save(
            &t,
            Ok(change(
                HermesSettingOutcome::Refused,
                Some(HermesSettingReason::ChangedElsewhere),
                Some(number(30)),
            )),
        );
        assert_eq!(value(&s, keys::APPROVAL_TIMEOUT), number(30));
        assert_eq!(
            s.notice(keys::APPROVAL_TIMEOUT),
            Some(&Notice::ChangedElsewhere)
        );
    }

    #[test]
    fn a_read_never_frees_or_overwrites_a_change_and_a_change_never_touches_another_setting() {
        let mut s = shown();
        let t = s
            .begin_save(keys::APPROVAL_TIMEOUT, number(60), number(300))
            .unwrap();
        // A read lands meanwhile, with another setting changed elsewhere.
        let r = s.ask_read();
        s.answer_read(
            r,
            Ok(dto(&[
                (keys::APPROVAL_TIMEOUT, number(300)),
                (keys::CHECKPOINTS, flag(true)),
            ])),
        );
        assert!(
            s.busy(keys::APPROVAL_TIMEOUT),
            "the read didn't free the change"
        );
        assert_eq!(value(&s, keys::APPROVAL_TIMEOUT), number(60));
        assert_eq!(value(&s, keys::CHECKPOINTS), flag(true));
        // The change ends; its read-after carries only its own setting.
        s.end_save(
            &t,
            Ok(change(HermesSettingOutcome::Made, None, Some(number(60)))),
        );
        assert_eq!(
            value(&s, keys::CHECKPOINTS),
            flag(true),
            "untouched by the change"
        );
    }

    /// A read asked before a setting's last change ended never draws that
    /// setting: neither a made change's value nor the gateway's value a
    /// refused one ended on is put back by the older read.
    #[test]
    fn a_read_asked_before_a_change_ended_leaves_that_setting_alone() {
        let mut s = shown();
        let read = s.ask_read();
        let t = s
            .begin_save(keys::APPROVAL_TIMEOUT, number(60), number(300))
            .unwrap();
        s.end_save(
            &t,
            Ok(change(HermesSettingOutcome::Made, None, Some(number(60)))),
        );
        s.answer_read(
            read,
            Ok(dto(&[
                (keys::APPROVAL_TIMEOUT, number(300)),
                (keys::CHECKPOINTS, flag(true)),
            ])),
        );
        assert_eq!(value(&s, keys::APPROVAL_TIMEOUT), number(60));
        assert_eq!(
            value(&s, keys::CHECKPOINTS),
            flag(true),
            "other settings are drawn"
        );

        let read = s.ask_read();
        let t = s
            .begin_save(keys::APPROVAL_TIMEOUT, number(90), number(60))
            .unwrap();
        s.end_save(
            &t,
            Ok(change(
                HermesSettingOutcome::Refused,
                Some(HermesSettingReason::ChangedElsewhere),
                Some(number(45)),
            )),
        );
        s.answer_read(read, Ok(dto(&[(keys::APPROVAL_TIMEOUT, number(60))])));
        assert_eq!(value(&s, keys::APPROVAL_TIMEOUT), number(45));
        assert_eq!(
            s.notice(keys::APPROVAL_TIMEOUT),
            Some(&Notice::ChangedElsewhere),
            "the older read cleared the change's notice"
        );

        // A read asked after the change ended draws it.
        let read = s.ask_read();
        s.answer_read(read, Ok(dto(&[(keys::APPROVAL_TIMEOUT, number(30))])));
        assert_eq!(value(&s, keys::APPROVAL_TIMEOUT), number(30));
    }

    /// A change that fails puts back what the store held just before it
    /// (the last read), not the value the edit was begun against.
    #[test]
    fn a_failed_change_puts_back_the_last_value_read() {
        let endings: Vec<Result<HermesSettingChange, RpcError>> = vec![
            Err(rpc_error(ErrorCode::ServerError)),
            Ok(change(
                HermesSettingOutcome::Refused,
                Some(HermesSettingReason::Failed),
                None,
            )),
        ];
        for ending in endings {
            let mut s = shown();
            // A read lands while 60 is typed against the 300 shown.
            let r = s.ask_read();
            s.answer_read(r, Ok(dto(&[(keys::APPROVAL_TIMEOUT, number(120))])));
            let t = s
                .begin_save(keys::APPROVAL_TIMEOUT, number(60), number(300))
                .unwrap();
            assert_eq!(t.seen, number(300), "sent against the value shown");
            s.end_save(&t, ending);
            assert_eq!(value(&s, keys::APPROVAL_TIMEOUT), number(120));
        }
    }

    #[test]
    fn an_older_answer_is_dropped() {
        let mut s = shown();
        let older = s.ask_read();
        let newer = s.ask_read();
        assert!(s.answer_read(newer, Ok(dto(&[(keys::CHECKPOINTS, flag(true))]))));
        assert!(!s.answer_read(older, Ok(dto(&[(keys::CHECKPOINTS, flag(false))]))));
        assert_eq!(value(&s, keys::CHECKPOINTS), flag(true));

        let mut s = shown();
        let first = s
            .begin_save(keys::CHECKPOINTS, flag(true), flag(false))
            .unwrap();
        s.end_save(&first, Err(rpc_error(ErrorCode::ServerError)));
        let second = s
            .begin_save(keys::CHECKPOINTS, flag(true), flag(false))
            .unwrap();
        // The first change's answer, again: not the change out.
        assert!(!s.end_save(&first, Ok(change(HermesSettingOutcome::Made, None, None))));
        assert!(s.busy(keys::CHECKPOINTS));
        assert!(s.end_save(&second, Ok(change(HermesSettingOutcome::Made, None, None))));
    }

    #[test]
    fn a_change_not_stored_makes_the_section_read_only_until_a_read_asked_after_it() {
        let mut s = shown();
        let before = s.ask_read();
        let t = s
            .begin_save(keys::CHECKPOINTS, flag(true), flag(false))
            .unwrap();
        s.end_save(
            &t,
            Ok(change(
                HermesSettingOutcome::Refused,
                Some(HermesSettingReason::NotStored),
                None,
            )),
        );
        assert_eq!(s.notice(keys::CHECKPOINTS), Some(&Notice::NotStored));
        assert_eq!(value(&s, keys::CHECKPOINTS), flag(false));
        assert!(s.read_only());
        assert!(
            s.begin_save(keys::APPROVAL_TIMEOUT, number(60), number(300))
                .is_none()
        );
        // A read asked before the change ended doesn't lift it.
        s.answer_read(before, Ok(dto(&[(keys::CHECKPOINTS, flag(false))])));
        assert!(s.read_only());
        let after = s.ask_read();
        s.answer_read(after, Ok(dto(&[(keys::CHECKPOINTS, flag(false))])));
        assert!(!s.read_only());
    }

    #[test]
    fn a_failed_read_keeps_what_is_shown_and_an_api_server_is_unavailable() {
        let mut s = shown();
        let r = s.ask_read();
        s.answer_read(r, Err(rpc_error(ErrorCode::ServerError)));
        assert_eq!(s.section, Some(Section::Ready));
        let mut fresh = AgentSettings::default();
        let r = fresh.ask_read();
        fresh.answer_read(r, Err(rpc_error(ErrorCode::ServerError)));
        assert_eq!(fresh.section, Some(Section::Failed));
        let r = fresh.ask_read();
        fresh.answer_read(r, Ok(HermesSettingsDto::default()));
        assert_eq!(fresh.section, Some(Section::Unavailable));
        assert!(!fresh.can_change(keys::CHECKPOINTS));
    }

    #[test]
    fn typed_values_are_checked_before_anything_is_sent() {
        assert_eq!(
            parse_number(keys::APPROVAL_TIMEOUT, " 120 "),
            Ok(number(120))
        );
        assert_eq!(
            parse_number(keys::APPROVAL_TIMEOUT, "0"),
            Err(Notice::OutOfRange { min: 1, max: 3600 })
        );
        assert_eq!(
            parse_number(keys::AUTO_ARCHIVE_DAYS, "soon"),
            Err(Notice::OutOfRange { min: 1, max: 3650 })
        );
        // The context length: empty is automatic; otherwise within bounds.
        assert_eq!(parse_number(keys::CONTEXT_LENGTH, "  "), Ok(number(0)));
        assert_eq!(
            parse_number(keys::CONTEXT_LENGTH, "512"),
            Err(Notice::OutOfRange {
                min: 1024,
                max: 10_000_000
            })
        );
        assert_eq!(
            parse_number(keys::CONTEXT_LENGTH, "32768"),
            Ok(number(32768))
        );
        let list = vec!["ls".to_string()];
        assert_eq!(command_problem(&list, "ls"), Some(Notice::CommandInvalid));
        assert_eq!(command_problem(&list, " git"), Some(Notice::CommandInvalid));
        assert_eq!(command_problem(&list, "git status"), None);
    }
}
