//! What Settings › Hermes Agent › Model's Default Model holds, apart from
//! drawing it and asking the daemon.
//!
//! The default model is read with the models the gateway offers, and
//! changed through `hermes.gatewayModel.set`, whose outcome the daemon
//! decides from a read of the gateway made after it. The gateway may hold a
//! pick for a confirmation first: nothing is written, and the change ends
//! asking the view to put the question (its Yes sends the same pick again,
//! confirmed, for the connection and profile it was asked under).
//!
//! | State | Fields | Allows |
//! |---|---|---|
//! | unread | `section` = `None` | a read |
//! | reading | `section` = `Loading`, read out | a newer read; nothing changes |
//! | shown | `section` = `Ready` | a change, with none out; a read; a read asked before the last change ended leaves the model alone |
//! | change out | `change` = seq | no second change; a read leaves the model (and its notice and notes) alone |
//! | asked to confirm | the change ended `Confirm` | nothing out; the view asks, and Yes begins a change again |
//! | read-only | `read_only` = read seq | no change, until a read asked after it lands |
//! | failed / unavailable | `section` = `Failed` / `Unavailable` | a read (Try Again) |
//!
//! A change ends with an answer or an error, and either way only it lets
//! the model go: the model becomes what the read after it showed (or, with
//! none, what was shown just before it) and its notice says how it ended.
//! An answer for a change no longer the one out is dropped. A read is taken
//! only if it is the newest taken, and clears the notice and notes unless a
//! change is out or ended after it was asked.

use conduit_protocol::{
    ErrorCode, HermesGatewayModelChange, HermesGatewayModelChoiceDto, HermesGatewayModelDto,
    HermesGatewayModelOptionDto, HermesModelChangeOutcome, HermesModelChangeReason, RpcError,
};

use crate::stores::hermes_agent_settings::Section;

/// What the Default Model row says under it after a change.
#[derive(Clone, Debug, PartialEq)]
pub enum ModelNotice {
    /// The gateway refused the change, or couldn't be asked.
    SaveFailed,
    /// Not confirmed; the row shows what the gateway has now.
    OutcomeUnknown,
    /// Not confirmed, and the gateway couldn't be read again.
    OutcomeUnverified,
    /// Changed on the gateway meanwhile; the row shows what it has now.
    ChangedElsewhere,
    /// The gateway didn't keep it (the row is read-only until read again).
    NotStored,
    /// The gateway must be restarted to load an update first.
    RestartRequired,
    /// The gateway didn't take the model.
    Rejected,
    /// Set where the gateway's configuration is managed.
    Locked,
}

/// What the gateway reported with a change it made.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct ModelNotes {
    /// The background tasks Hermes named as still on another provider.
    pub stale_tasks: Vec<String>,
    /// Tools now routed through Nous.
    pub routed_tools: Vec<String>,
    /// The gateway's own note, cleaned by the daemon.
    pub notice: Option<String>,
}

/// A read of the default model, as asked.
#[derive(Clone, Copy, Debug)]
pub struct ModelReadTicket {
    seq: u64,
}

/// A change of the default model, as asked.
#[derive(Clone, Debug)]
pub struct ModelTicket {
    seq: u64,
    pub choice: HermesGatewayModelChoiceDto,
    pub seen: Option<HermesGatewayModelChoiceDto>,
    pub confirmed: bool,
}

/// A read of the new default's detected context length, as asked.
#[derive(Clone, Debug)]
pub struct DetectedTicket {
    seq: u64,
    model: Option<HermesGatewayModelChoiceDto>,
}

/// How a change's answer was taken.
#[derive(Clone, Debug, PartialEq)]
pub enum Ended {
    /// Not the change out (another came, or the store started again).
    Dropped,
    Taken,
    /// Nothing was written: the gateway asks first. The question is about
    /// `choice`, made where the row showed `seen`; `warning` is the
    /// gateway's own words.
    Confirm {
        choice: HermesGatewayModelChoiceDto,
        seen: Option<HermesGatewayModelChoiceDto>,
        warning: Option<String>,
    },
}

#[derive(Clone, Debug, Default)]
pub struct DefaultModel {
    pub section: Option<Section>,
    current: Option<HermesGatewayModelChoiceDto>,
    /// The default as the gateway last said it, by a read or a change's
    /// ending: what the default model's capabilities are taken from (not
    /// `current`, which shows a change's pick while it is out).
    verified: Option<HermesGatewayModelChoiceDto>,
    /// The default changed: the context length detected for the one before
    /// is gone, and the new one's is to be read.
    detected_wanted: bool,
    detected_asked: u64,
    options: Vec<HermesGatewayModelOptionDto>,
    detected: Option<i64>,
    /// The change out: its seq, and what was shown just before it (put
    /// back when it ends with nothing read after).
    change: Option<(u64, Option<HermesGatewayModelChoiceDto>)>,
    notice: Option<ModelNotice>,
    notes: Option<ModelNotes>,
    /// The read sequence current when the last change ended.
    ended: Option<u64>,
    read_only: Option<u64>,
    reads_asked: u64,
    reads_taken: u64,
    changes_asked: u64,
}

impl DefaultModel {
    /// The default model shown (none: the gateway has none).
    pub fn current(&self) -> Option<&HermesGatewayModelChoiceDto> {
        self.current.as_ref()
    }

    pub fn options(&self) -> &[HermesGatewayModelOptionDto] {
        &self.options
    }

    /// The context length the gateway detects for its default model.
    pub fn detected(&self) -> Option<i64> {
        self.detected
    }

    /// What the gateway says of the model shown, when it offers it.
    pub fn current_option(&self) -> Option<&HermesGatewayModelOptionDto> {
        let current = self.current.as_ref()?;
        self.options.iter().find(|o| o.choice == *current)
    }

    /// What the gateway says of the default it last confirmed: what the
    /// rows that depend on the model follow, a change's pick never.
    pub fn verified_option(&self) -> Option<&HermesGatewayModelOptionDto> {
        let verified = self.verified.as_ref()?;
        self.options.iter().find(|o| o.choice == *verified)
    }

    pub fn notice(&self) -> Option<&ModelNotice> {
        self.notice.as_ref()
    }

    pub fn notes(&self) -> Option<&ModelNotes> {
        self.notes.as_ref()
    }

    /// The tasks Hermes named as still on another provider, after the
    /// tasks changed: those `still` so stay. It only ever narrows: which
    /// tasks count is Hermes's to say (a model of a task's own on a local
    /// endpoint doesn't), and a model picked for another task since is a
    /// choice, not a leftover.
    pub fn keep_stale_tasks(&mut self, still: impl Fn(&str) -> bool) {
        if let Some(notes) = &mut self.notes {
            notes.stale_tasks.retain(|task| still(task));
        }
    }

    pub fn busy(&self) -> bool {
        self.change.is_some()
    }

    pub fn read_only(&self) -> bool {
        self.read_only.is_some()
    }

    /// Whether a change can be made now.
    pub fn can_change(&self) -> bool {
        self.section == Some(Section::Ready) && self.read_only.is_none() && self.change.is_none()
    }

    /// A read about to be asked.
    pub fn ask_read(&mut self) -> ModelReadTicket {
        self.reads_asked += 1;
        if self.section != Some(Section::Ready) {
            self.section = Some(Section::Loading);
        }
        ModelReadTicket {
            seq: self.reads_asked,
        }
    }

    /// The read `ticket` asked answered: taken unless a newer read was
    /// taken first. Whether it was.
    pub fn answer_read(
        &mut self,
        ticket: ModelReadTicket,
        answer: Result<HermesGatewayModelDto, RpcError>,
    ) -> bool {
        if ticket.seq <= self.reads_taken {
            return false;
        }
        self.reads_taken = ticket.seq;
        match answer {
            Ok(dto) if !dto.available => {
                self.section = Some(Section::Unavailable);
                self.current = None;
                self.options.clear();
            }
            Ok(dto) => {
                self.options = dto.options;
                // A change out keeps what it shows, and one that ended after
                // this read was asked keeps what it left.
                let left_alone =
                    self.change.is_some() || self.ended.is_some_and(|at| at >= ticket.seq);
                if !left_alone {
                    // The size detected for the default this read shows.
                    self.detected = dto.detected_context_length;
                    self.detected_wanted = false;
                    self.current = dto.current.clone();
                    self.verified = dto.current;
                    self.notice = None;
                    self.notes = None;
                }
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

    /// A read for the new default's detected context length, when a change
    /// left it to be read (taken once).
    pub fn ask_detected(&mut self) -> Option<DetectedTicket> {
        if !std::mem::take(&mut self.detected_wanted) {
            return None;
        }
        self.detected_asked += 1;
        Some(DetectedTicket {
            seq: self.detected_asked,
            model: self.verified.clone(),
        })
    }

    /// The detected-length read `ticket` asked answered: its size is taken
    /// only if it is the newest such read and is of the default the gateway
    /// last confirmed (also while a pick is out); nothing else of it is.
    pub fn answer_detected(
        &mut self,
        ticket: DetectedTicket,
        answer: Result<HermesGatewayModelDto, RpcError>,
    ) -> bool {
        let Ok(dto) = answer else { return false };
        // Taken while a change is out too: it is the size of the default
        // still confirmed, and a change that makes another default drops it.
        if ticket.seq != self.detected_asked
            || dto.current != ticket.model
            || self.verified != ticket.model
        {
            return false;
        }
        self.detected = dto.detected_context_length;
        true
    }

    /// A change to `choice` (confirmed, after the gateway asked): none when
    /// it can't be made now. The row shows `choice` while it is out.
    pub fn begin_change(
        &mut self,
        choice: HermesGatewayModelChoiceDto,
        seen: Option<HermesGatewayModelChoiceDto>,
        confirmed: bool,
    ) -> Option<ModelTicket> {
        if !self.can_change() {
            return None;
        }
        self.changes_asked += 1;
        let seq = self.changes_asked;
        self.change = Some((seq, self.current.clone()));
        self.notice = None;
        self.notes = None;
        self.current = Some(choice.clone());
        Some(ModelTicket {
            seq,
            choice,
            seen,
            confirmed,
        })
    }

    /// The change `ticket` asked ended.
    pub fn end_change(
        &mut self,
        ticket: &ModelTicket,
        answer: Result<HermesGatewayModelChange, RpcError>,
    ) -> Ended {
        let Some((seq, _)) = self.change else {
            return Ended::Dropped;
        };
        if seq != ticket.seq {
            return Ended::Dropped;
        }
        let (_, rollback) = self.change.take().expect("checked above");
        self.ended = Some(self.reads_asked);
        let mut ended = Ended::Taken;
        let (current, notice, notes) = match answer {
            Ok(change) => match change.outcome {
                HermesModelChangeOutcome::Made => (
                    change.current,
                    None,
                    Some(ModelNotes {
                        stale_tasks: change.stale_tasks,
                        routed_tools: change.routed_tools,
                        notice: change.notice,
                    }),
                ),
                // A read came with it, its default none or a model.
                HermesModelChangeOutcome::Confirm => {
                    ended = Ended::Confirm {
                        choice: ticket.choice.clone(),
                        seen: ticket.seen.clone(),
                        warning: change.warning,
                    };
                    (change.current, None, None)
                }
                // No read after it: what was shown stays.
                HermesModelChangeOutcome::Unknown
                    if change.reason == Some(HermesModelChangeReason::Unverified) =>
                {
                    (rollback, Some(ModelNotice::OutcomeUnverified), None)
                }
                HermesModelChangeOutcome::Unknown => {
                    (change.current, Some(ModelNotice::OutcomeUnknown), None)
                }
                // Refused before anything was read: what was shown stays.
                HermesModelChangeOutcome::Refused
                    if change.reason == Some(HermesModelChangeReason::Failed)
                        && change.current.is_none() =>
                {
                    (rollback, Some(ModelNotice::SaveFailed), None)
                }
                HermesModelChangeOutcome::Refused => {
                    let notice = refusal(change.reason);
                    (change.current, Some(notice), None)
                }
            },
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
                (rollback, Some(ModelNotice::OutcomeUnverified), None)
            }
            Err(_) => (rollback, Some(ModelNotice::SaveFailed), None),
        };
        if notice == Some(ModelNotice::NotStored) {
            self.read_only = Some(self.reads_asked);
        }
        // What the gateway now has (with no read, what was shown before).
        // Another default than the one confirmed before: the size detected
        // for that one is gone, and the new one's is to be read.
        if current != self.verified {
            self.detected = None;
            self.detected_wanted = true;
        }
        self.verified = current.clone();
        self.current = current;
        self.notice = notice;
        self.notes = notes;
        ended
    }
}

fn refusal(reason: Option<HermesModelChangeReason>) -> ModelNotice {
    match reason {
        Some(HermesModelChangeReason::ChangedElsewhere) => ModelNotice::ChangedElsewhere,
        Some(HermesModelChangeReason::NotStored) => ModelNotice::NotStored,
        Some(HermesModelChangeReason::RestartRequired) => ModelNotice::RestartRequired,
        Some(HermesModelChangeReason::Rejected) => ModelNotice::Rejected,
        Some(HermesModelChangeReason::Locked) => ModelNotice::Locked,
        _ => ModelNotice::SaveFailed,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn choice(model: &str) -> HermesGatewayModelChoiceDto {
        HermesGatewayModelChoiceDto {
            provider: "custom".into(),
            model: model.into(),
        }
    }

    fn read(current: &str) -> HermesGatewayModelDto {
        HermesGatewayModelDto {
            available: true,
            current: Some(choice(current)),
            options: vec![
                HermesGatewayModelOptionDto {
                    choice: choice("demo-model"),
                    name: "Demo Model".into(),
                    provider_name: "custom".into(),
                    reasoning: Some(false),
                    fast: false,
                },
                HermesGatewayModelOptionDto {
                    choice: choice("demo-fast"),
                    name: "demo-fast".into(),
                    provider_name: "custom".into(),
                    reasoning: Some(true),
                    fast: true,
                },
            ],
            detected_context_length: Some(131072),
        }
    }

    fn shown() -> DefaultModel {
        let mut s = DefaultModel::default();
        let t = s.ask_read();
        assert!(s.answer_read(t, Ok(read("demo-model"))));
        s
    }

    fn change(
        outcome: HermesModelChangeOutcome,
        reason: Option<HermesModelChangeReason>,
        current: Option<&str>,
    ) -> HermesGatewayModelChange {
        HermesGatewayModelChange {
            outcome,
            reason,
            current: current.map(choice),
            warning: None,
            stale_tasks: vec![],
            routed_tools: vec![],
            notice: None,
        }
    }

    fn rpc_error(code: ErrorCode) -> RpcError {
        serde_json::from_value(serde_json::json!({"code": code, "message": "x"})).unwrap()
    }

    #[test]
    fn a_change_is_busy_only_while_its_call_is_out_on_every_ending() {
        let endings: Vec<Result<HermesGatewayModelChange, RpcError>> = vec![
            Ok(change(
                HermesModelChangeOutcome::Made,
                None,
                Some("demo-fast"),
            )),
            Ok(change(
                HermesModelChangeOutcome::Confirm,
                None,
                Some("demo-model"),
            )),
            Ok(change(
                HermesModelChangeOutcome::Refused,
                Some(HermesModelChangeReason::RestartRequired),
                Some("demo-model"),
            )),
            Ok(change(HermesModelChangeOutcome::Unknown, None, None)),
            Err(rpc_error(ErrorCode::Timeout)),
            Err(rpc_error(ErrorCode::InvalidParams)),
        ];
        for ending in endings {
            let mut s = shown();
            let ticket = s
                .begin_change(choice("demo-fast"), Some(choice("demo-model")), false)
                .unwrap();
            assert!(s.busy() && !s.can_change());
            // A second change while one is out isn't begun.
            assert!(s.begin_change(choice("demo-model"), None, false).is_none());
            assert_ne!(s.end_change(&ticket, ending), Ended::Dropped);
            assert!(!s.busy() && s.can_change() || s.read_only());
        }
    }

    #[test]
    fn a_change_ends_on_the_read_after_it_or_on_what_was_shown_before() {
        // An answer, then the model and notice it leaves.
        type Case = (
            Result<HermesGatewayModelChange, RpcError>,
            Option<&'static str>,
            Option<ModelNotice>,
        );
        let cases: Vec<Case> = vec![
            (
                Ok(change(
                    HermesModelChangeOutcome::Made,
                    None,
                    Some("demo-fast"),
                )),
                Some("demo-fast"),
                None,
            ),
            (
                Ok(change(
                    HermesModelChangeOutcome::Refused,
                    Some(HermesModelChangeReason::ChangedElsewhere),
                    Some("other"),
                )),
                Some("other"),
                Some(ModelNotice::ChangedElsewhere),
            ),
            (
                Ok(change(
                    HermesModelChangeOutcome::Refused,
                    Some(HermesModelChangeReason::Rejected),
                    Some("demo-model"),
                )),
                Some("demo-model"),
                Some(ModelNotice::Rejected),
            ),
            (
                Ok(change(
                    HermesModelChangeOutcome::Refused,
                    Some(HermesModelChangeReason::Locked),
                    Some("demo-model"),
                )),
                Some("demo-model"),
                Some(ModelNotice::Locked),
            ),
            (
                Ok(change(
                    HermesModelChangeOutcome::Unknown,
                    Some(HermesModelChangeReason::Unverified),
                    None,
                )),
                Some("demo-model"),
                Some(ModelNotice::OutcomeUnverified),
            ),
            (
                Err(rpc_error(ErrorCode::InvalidParams)),
                Some("demo-model"),
                Some(ModelNotice::SaveFailed),
            ),
            // A read that found no default shows none.
            (
                Ok(change(
                    HermesModelChangeOutcome::Refused,
                    Some(HermesModelChangeReason::ChangedElsewhere),
                    None,
                )),
                None,
                Some(ModelNotice::ChangedElsewhere),
            ),
            (
                Ok(change(HermesModelChangeOutcome::Unknown, None, None)),
                None,
                Some(ModelNotice::OutcomeUnknown),
            ),
            // Refused before anything was read: what was shown stays.
            (
                Ok(change(
                    HermesModelChangeOutcome::Refused,
                    Some(HermesModelChangeReason::Failed),
                    None,
                )),
                Some("demo-model"),
                Some(ModelNotice::SaveFailed),
            ),
        ];
        for (answer, current, notice) in cases {
            let mut s = shown();
            let ticket = s
                .begin_change(choice("demo-fast"), Some(choice("demo-model")), false)
                .unwrap();
            assert_eq!(s.current(), Some(&choice("demo-fast")));
            s.end_change(&ticket, answer);
            assert_eq!(s.current().map(|c| c.model.as_str()), current);
            assert_eq!(s.notice(), notice.as_ref());
        }
    }

    #[test]
    fn a_change_the_gateway_holds_asks_about_that_pick_and_writes_nothing() {
        let mut s = shown();
        let ticket = s
            .begin_change(choice("demo-fast"), Some(choice("demo-model")), false)
            .unwrap();
        let ended = s.end_change(
            &ticket,
            Ok(HermesGatewayModelChange {
                warning: Some("Expensive.".into()),
                ..change(HermesModelChangeOutcome::Confirm, None, Some("demo-model"))
            }),
        );
        assert_eq!(
            ended,
            Ended::Confirm {
                choice: choice("demo-fast"),
                seen: Some(choice("demo-model")),
                warning: Some("Expensive.".into()),
            }
        );
        assert_eq!(s.current(), Some(&choice("demo-model")));
        assert_eq!(s.notice(), None);
        // Yes begins the same pick again, confirmed.
        let again = s
            .begin_change(choice("demo-fast"), Some(choice("demo-model")), true)
            .unwrap();
        assert!(again.confirmed);
    }

    #[test]
    fn a_made_change_keeps_what_the_gateway_reported_until_a_later_read() {
        let mut s = shown();
        let ticket = s.begin_change(choice("demo-fast"), None, false).unwrap();
        let asked_before = s.ask_read();
        s.end_change(
            &ticket,
            Ok(HermesGatewayModelChange {
                stale_tasks: vec!["vision".into(), "mcp".into()],
                routed_tools: vec!["web".into()],
                ..change(HermesModelChangeOutcome::Made, None, Some("demo-fast"))
            }),
        );
        // A read asked before the change ended leaves the model and its
        // notes alone.
        assert!(s.answer_read(asked_before, Ok(read("demo-model"))));
        assert_eq!(s.current(), Some(&choice("demo-fast")));
        assert_eq!(s.notes().map(|n| n.stale_tasks.len()), Some(2));
        let after = s.ask_read();
        assert!(s.answer_read(after, Ok(read("demo-fast"))));
        assert_eq!(s.notes(), None);
    }

    #[test]
    fn the_rows_follow_the_confirmed_default_and_a_new_one_has_its_size_read() {
        let made = |model: &str| {
            Ok(HermesGatewayModelChange {
                stale_tasks: vec!["vision".into()],
                ..change(HermesModelChangeOutcome::Made, None, Some(model))
            })
        };
        let sized = |model: &str, size: i64| {
            let mut answer = read(model);
            answer.detected_context_length = Some(size);
            Ok(answer)
        };
        let mut s = shown();
        let ticket = s.begin_change(choice("demo-fast"), None, false).unwrap();
        // The pick is shown while it is out; what depends on the model
        // still follows the default the gateway confirmed.
        assert_eq!(s.current(), Some(&choice("demo-fast")));
        assert_eq!(
            s.verified_option().map(|o| o.choice.model.as_str()),
            Some("demo-model")
        );
        assert!(s.ask_detected().is_none());
        s.end_change(&ticket, made("demo-fast"));
        assert_eq!(
            s.verified_option().map(|o| o.choice.model.as_str()),
            Some("demo-fast")
        );
        // The old model's size is gone; the new one's is read once, and the
        // change's notes stay.
        assert_eq!(s.detected(), None);
        let detected = s.ask_detected().expect("the new size is read");
        assert!(s.ask_detected().is_none());
        assert!(s.answer_detected(detected, sized("demo-fast", 32768)));
        assert_eq!(s.detected(), Some(32768));
        assert_eq!(s.notes().map(|n| n.stale_tasks.len()), Some(1));

        // Another default made; a second pick goes out before its size
        // comes, and is rejected: the size of the default still confirmed
        // is taken, and kept.
        let ticket = s.begin_change(choice("demo-model"), None, false).unwrap();
        s.end_change(&ticket, made("demo-model"));
        let detected = s.ask_detected().expect("the new size is read");
        let second = s.begin_change(choice("demo-fast"), None, false).unwrap();
        assert!(s.answer_detected(detected, sized("demo-model", 65536)));
        assert_eq!(s.detected(), Some(65536));
        s.end_change(
            &second,
            Ok(change(
                HermesModelChangeOutcome::Refused,
                Some(HermesModelChangeReason::Rejected),
                Some("demo-model"),
            )),
        );
        assert_eq!(s.detected(), Some(65536));
        assert!(s.ask_detected().is_none());

        // A size read for another default than the one confirmed is dropped.
        let ticket = s.begin_change(choice("demo-fast"), None, false).unwrap();
        s.end_change(&ticket, made("demo-fast"));
        let detected = s.ask_detected().unwrap();
        assert!(!s.answer_detected(detected, sized("other", 1024)));
        assert_eq!(s.detected(), None);
    }

    #[test]
    fn a_read_never_overwrites_a_change_out_and_an_older_answer_is_dropped() {
        let mut s = shown();
        let ticket = s.begin_change(choice("demo-fast"), None, false).unwrap();
        let t = s.ask_read();
        assert!(s.answer_read(t, Ok(read("other"))));
        assert_eq!(s.current(), Some(&choice("demo-fast")));
        assert!(s.busy());
        // An answer for a change no longer out is dropped.
        s.end_change(&ticket, Err(rpc_error(ErrorCode::InvalidParams)));
        assert_eq!(
            s.end_change(&ticket, Err(rpc_error(ErrorCode::InvalidParams))),
            Ended::Dropped
        );
        let (older, newer) = (s.ask_read(), s.ask_read());
        assert!(s.answer_read(newer, Ok(read("demo-model"))));
        assert!(!s.answer_read(older, Ok(read("other"))));
        assert_eq!(s.current(), Some(&choice("demo-model")));
    }

    #[test]
    fn a_change_not_stored_makes_the_row_read_only_until_a_read_asked_after_it() {
        let mut s = shown();
        let before = s.ask_read();
        let ticket = s.begin_change(choice("demo-fast"), None, false).unwrap();
        s.end_change(
            &ticket,
            Ok(change(
                HermesModelChangeOutcome::Refused,
                Some(HermesModelChangeReason::NotStored),
                Some("demo-model"),
            )),
        );
        assert!(s.read_only() && !s.can_change());
        assert!(s.answer_read(before, Ok(read("demo-model"))));
        assert!(s.read_only());
        let after = s.ask_read();
        assert!(s.answer_read(after, Ok(read("demo-model"))));
        assert!(!s.read_only() && s.can_change());
    }

    #[test]
    fn a_failed_read_keeps_what_is_shown_and_an_api_server_is_unavailable() {
        let mut s = shown();
        let t = s.ask_read();
        assert!(s.answer_read(t, Err(rpc_error(ErrorCode::ConnectionFailed))));
        assert_eq!(s.section, Some(Section::Ready));
        assert_eq!(s.current(), Some(&choice("demo-model")));
        let mut fresh = DefaultModel::default();
        let t = fresh.ask_read();
        fresh.answer_read(t, Ok(HermesGatewayModelDto::default()));
        assert_eq!(fresh.section, Some(Section::Unavailable));
        assert!(!fresh.can_change());
    }
}
