//! What Settings › Hermes Agent › Model's Fallback Models holds, apart from
//! drawing it and asking the daemon.
//!
//! The list is read with the default model and changed whole through
//! `hermes.gatewayFallbacks.set`: each row is sent as the place it was
//! shown at (the daemon keeps everything that entry holds) or as a model
//! added. The daemon refuses a change, unsent, once the list read right
//! before it is not the one shown, and decides the outcome from a read
//! made after it.
//!
//! | State | Fields | Allows |
//! |---|---|---|
//! | unread | `section` = `None` | a read |
//! | reading | `section` = `Loading`, read out | a newer read; nothing changes |
//! | shown | `section` = `Ready` | an edit ([`FallbackModels::rows_for`]), with none out; a read; a read asked before the last change ended leaves the list alone |
//! | change out | `change` = seq | no second change; a read leaves the list (and its notice) alone |
//! | read-only | `read_only` = read seq | no change, until a read asked after it lands |
//! | failed / unavailable | `section` = `Failed` / `Unavailable` | a read (Try Again) |
//!
//! An edit names its row by place and model, so one asked from a menu
//! opened on a row that moved or went since does nothing.

use conduit_protocol::{
    ErrorCode, HermesFallbackRowDto, HermesGatewayFallbacksChange, HermesGatewayFallbacksDto,
    HermesGatewayModelChoiceDto, HermesSettingOutcome, HermesSettingReason, RpcError,
};

use crate::stores::hermes_agent_settings::Section;
use crate::stores::hermes_default_model::ModelNotice;

/// How many fallback models an Add may leave.
pub const FALLBACK_LIMIT: usize = 10;

/// What the user asks of the list: a row (its place and model, as drawn)
/// moved or removed, or a model added at the end.
#[derive(Clone, Debug, PartialEq)]
pub enum FallbackEdit {
    MoveUp(usize, HermesGatewayModelChoiceDto),
    MoveDown(usize, HermesGatewayModelChoiceDto),
    Remove(usize, HermesGatewayModelChoiceDto),
    Add(HermesGatewayModelChoiceDto),
}

/// A read of the list, as asked.
#[derive(Clone, Copy, Debug)]
pub struct FallbacksReadTicket {
    seq: u64,
}

/// A change of the list, as asked: the list shown and the rows sent.
#[derive(Clone, Debug)]
pub struct FallbacksTicket {
    seq: u64,
    pub seen: Vec<HermesGatewayModelChoiceDto>,
    pub rows: Vec<HermesFallbackRowDto>,
}

#[derive(Clone, Debug, Default)]
pub struct FallbackModels {
    pub section: Option<Section>,
    entries: Vec<HermesGatewayModelChoiceDto>,
    legacy: Vec<HermesGatewayModelChoiceDto>,
    /// The change out: its seq, and the list shown just before it (put
    /// back when it ends with nothing read after).
    change: Option<(u64, Vec<HermesGatewayModelChoiceDto>)>,
    notice: Option<ModelNotice>,
    /// The read sequence current when the last change ended.
    ended: Option<u64>,
    read_only: Option<u64>,
    reads_asked: u64,
    reads_taken: u64,
    changes_asked: u64,
}

impl FallbackModels {
    /// The models Hermes tries, in order (a change's list while it is out).
    pub fn entries(&self) -> &[HermesGatewayModelChoiceDto] {
        &self.entries
    }

    /// Older entries Hermes still tries after them, not edited here.
    pub fn legacy(&self) -> &[HermesGatewayModelChoiceDto] {
        &self.legacy
    }

    pub fn notice(&self) -> Option<&ModelNotice> {
        self.notice.as_ref()
    }

    pub fn busy(&self) -> bool {
        self.change.is_some()
    }

    pub fn read_only(&self) -> bool {
        self.read_only.is_some()
    }

    /// The rows `edit` sends, or none when it would send nothing now: the
    /// list unread, a change out, the Model section read-only (`locked`),
    /// a row no longer where it was drawn, a move past an end, or an Add
    /// at the limit, of a model listed already or of the default
    /// (`default`), or while a change of the default is out
    /// (`default_changing`: the default shown is then the pick, and the
    /// one it replaces may stay). The one test for a control's enabled
    /// state and for the send.
    pub fn rows_for(
        &self,
        edit: &FallbackEdit,
        default: Option<&HermesGatewayModelChoiceDto>,
        locked: bool,
        default_changing: bool,
    ) -> Option<Vec<HermesFallbackRowDto>> {
        if self.section != Some(Section::Ready)
            || self.change.is_some()
            || self.read_only.is_some()
            || locked
        {
            return None;
        }
        let at = |i: usize, choice: &HermesGatewayModelChoiceDto| {
            self.entries.get(i).filter(|c| *c == choice).is_some()
        };
        let mut order: Vec<usize> = (0..self.entries.len()).collect();
        let mut added = None;
        match edit {
            FallbackEdit::MoveUp(i, c) if *i > 0 && at(*i, c) => order.swap(*i - 1, *i),
            FallbackEdit::MoveDown(i, c) if *i + 1 < self.entries.len() && at(*i, c) => {
                order.swap(*i, *i + 1)
            }
            FallbackEdit::Remove(i, c) if at(*i, c) => {
                order.remove(*i);
            }
            FallbackEdit::Add(c)
                if !default_changing
                    && self.entries.len() < FALLBACK_LIMIT
                    && !self.entries.contains(c)
                    && default != Some(c) =>
            {
                added = Some(c.clone());
            }
            _ => return None,
        }
        let mut rows: Vec<HermesFallbackRowDto> = order
            .into_iter()
            .map(|from| HermesFallbackRowDto {
                from: Some(from as i64),
                added: None,
            })
            .collect();
        if let Some(c) = added {
            rows.push(HermesFallbackRowDto {
                from: None,
                added: Some(c),
            });
        }
        Some(rows)
    }

    /// A read about to be asked.
    pub fn ask_read(&mut self) -> FallbacksReadTicket {
        self.reads_asked += 1;
        if self.section != Some(Section::Ready) {
            self.section = Some(Section::Loading);
        }
        FallbacksReadTicket {
            seq: self.reads_asked,
        }
    }

    /// The read `ticket` asked answered: taken unless a newer read was
    /// taken first. Whether it was.
    pub fn answer_read(
        &mut self,
        ticket: FallbacksReadTicket,
        answer: Result<HermesGatewayFallbacksDto, RpcError>,
    ) -> bool {
        if ticket.seq <= self.reads_taken {
            return false;
        }
        self.reads_taken = ticket.seq;
        match answer {
            Ok(dto) if !dto.available => {
                self.section = Some(Section::Unavailable);
                self.entries.clear();
                self.legacy.clear();
            }
            Ok(dto) => {
                // A change out keeps what it shows, and one that ended after
                // this read was asked keeps what it left.
                let left_alone =
                    self.change.is_some() || self.ended.is_some_and(|at| at >= ticket.seq);
                if !left_alone {
                    self.entries = dto.entries;
                    self.legacy = dto.legacy;
                    self.notice = None;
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

    /// A change for `edit`: none when it would send nothing now
    /// ([`Self::rows_for`]). The list shows the result while it is out.
    pub fn begin_change(
        &mut self,
        edit: &FallbackEdit,
        default: Option<&HermesGatewayModelChoiceDto>,
        locked: bool,
        default_changing: bool,
    ) -> Option<FallbacksTicket> {
        let rows = self.rows_for(edit, default, locked, default_changing)?;
        self.changes_asked += 1;
        let seq = self.changes_asked;
        let seen = self.entries.clone();
        self.entries = rows
            .iter()
            .filter_map(|row| match (row.from, &row.added) {
                (Some(from), None) => seen.get(from as usize).cloned(),
                (None, Some(added)) => Some(added.clone()),
                _ => None,
            })
            .collect();
        self.change = Some((seq, seen.clone()));
        self.notice = None;
        Some(FallbacksTicket { seq, seen, rows })
    }

    /// The change `ticket` asked ended. Whether its answer was taken (an
    /// answer for a change no longer the one out is dropped).
    pub fn end_change(
        &mut self,
        ticket: &FallbacksTicket,
        answer: Result<HermesGatewayFallbacksChange, RpcError>,
    ) -> bool {
        match self.change {
            Some((seq, _)) if seq == ticket.seq => {}
            _ => return false,
        }
        let (_, rollback) = self.change.take().expect("checked above");
        self.ended = Some(self.reads_asked);
        let read = |dto: Option<HermesGatewayFallbacksDto>| dto.map(|d| (d.entries, d.legacy));
        let (shown, notice) = match answer {
            Ok(change) => match change.outcome {
                HermesSettingOutcome::Made => (read(change.current), None),
                // No read after it: what was shown stays.
                HermesSettingOutcome::Unknown
                    if change.reason == Some(HermesSettingReason::Unverified) =>
                {
                    (None, Some(ModelNotice::OutcomeUnverified))
                }
                HermesSettingOutcome::Unknown => {
                    (read(change.current), Some(ModelNotice::OutcomeUnknown))
                }
                HermesSettingOutcome::Refused => {
                    let notice = match change.reason {
                        Some(HermesSettingReason::ChangedElsewhere) => {
                            ModelNotice::ChangedElsewhere
                        }
                        Some(HermesSettingReason::NotStored) => ModelNotice::NotStored,
                        _ => ModelNotice::SaveFailed,
                    };
                    (read(change.current), Some(notice))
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
                (None, Some(ModelNotice::OutcomeUnverified))
            }
            Err(_) => (None, Some(ModelNotice::SaveFailed)),
        };
        if notice == Some(ModelNotice::NotStored) {
            self.read_only = Some(self.reads_asked);
        }
        match shown {
            Some((entries, legacy)) => {
                self.entries = entries;
                self.legacy = legacy;
            }
            None => self.entries = rollback,
        }
        self.notice = notice;
        true
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn c(model: &str) -> HermesGatewayModelChoiceDto {
        HermesGatewayModelChoiceDto {
            provider: "harbor-labs".into(),
            model: model.into(),
        }
    }

    fn list(models: &[&str]) -> HermesGatewayFallbacksDto {
        HermesGatewayFallbacksDto {
            available: true,
            entries: models.iter().map(|m| c(m)).collect(),
            legacy: vec![],
        }
    }

    fn shown(models: &[&str]) -> FallbackModels {
        let mut s = FallbackModels::default();
        let t = s.ask_read();
        assert!(s.answer_read(t, Ok(list(models))));
        s
    }

    /// The places a request would send, kept (`k`) or added (`+`).
    fn sent(s: &FallbackModels, edit: FallbackEdit) -> Option<String> {
        let rows = s.rows_for(&edit, Some(&c("main")), false, false)?;
        Some(
            rows.iter()
                .map(|r| match (r.from, &r.added) {
                    (Some(i), None) => format!("k{i}"),
                    (None, Some(a)) => format!("+{}", a.model),
                    _ => "?".into(),
                })
                .collect::<Vec<_>>()
                .join(" "),
        )
    }

    /// Each control is enabled exactly when its request would be made, and
    /// a request sends the whole list.
    #[test]
    fn an_edit_is_offered_exactly_when_it_would_be_sent() {
        use FallbackEdit::*;
        let s = shown(&["a", "b", "c"]);
        let table: Vec<(FallbackEdit, Option<&str>)> = vec![
            (MoveUp(0, c("a")), None),
            (MoveUp(1, c("b")), Some("k1 k0 k2")),
            (MoveDown(1, c("b")), Some("k0 k2 k1")),
            (MoveDown(2, c("c")), None),
            (Remove(1, c("b")), Some("k0 k2")),
            (Add(c("d")), Some("k0 k1 k2 +d")),
            // A model listed already, or the default.
            (Add(c("a")), None),
            (Add(c("main")), None),
        ];
        for (edit, want) in table {
            assert_eq!(sent(&s, edit.clone()).as_deref(), want, "{edit:?}");
        }
        // Read-only, unread, or with a change out: nothing.
        assert!(s.rows_for(&MoveUp(1, c("b")), None, true, false).is_none());
        assert!(
            FallbackModels::default()
                .rows_for(&Add(c("d")), None, false, false)
                .is_none()
        );
        let mut out = shown(&["a", "b"]);
        assert!(
            out.begin_change(&Remove(0, c("a")), None, false, false)
                .is_some()
        );
        assert!(out.rows_for(&Add(c("d")), None, false, false).is_none());
        // While the default is changing, no Add; moves and removes still.
        let s = shown(&["a", "b", "c"]);
        assert!(
            s.rows_for(&Add(c("d")), Some(&c("main")), false, true)
                .is_none()
        );
        assert!(s.rows_for(&MoveUp(1, c("b")), None, false, true).is_some());
        assert!(s.rows_for(&Remove(0, c("a")), None, false, true).is_some());
        // At the limit, no Add; moves still.
        let names: Vec<String> = (0..FALLBACK_LIMIT).map(|i| format!("m{i}")).collect();
        let full = shown(&names.iter().map(String::as_str).collect::<Vec<_>>());
        assert!(full.rows_for(&Add(c("d")), None, false, false).is_none());
        assert!(
            full.rows_for(&MoveUp(1, c("m1")), None, false, false)
                .is_some()
        );
    }

    /// Two rows that read the same (one model under two endpoints) still
    /// move: the request is sent by place, and the list stays as shown.
    #[test]
    fn a_move_between_two_rows_that_read_the_same_is_still_sent() {
        let mut s = shown(&["a", "a"]);
        assert_eq!(
            sent(&s, FallbackEdit::MoveDown(0, c("a"))).as_deref(),
            Some("k1 k0")
        );
        let t = s
            .begin_change(&FallbackEdit::MoveDown(0, c("a")), None, false, false)
            .unwrap();
        assert!(s.busy());
        assert!(s.end_change(
            &t,
            Ok(HermesGatewayFallbacksChange {
                outcome: HermesSettingOutcome::Refused,
                reason: Some(HermesSettingReason::NotStored),
                current: Some(list(&["a", "a"])),
            })
        ));
        assert_eq!(s.notice(), Some(&ModelNotice::NotStored));
        assert!(s.read_only());
    }

    /// A row's menu acts on the row it was opened on: once the list was
    /// read again under it, a row that moved or went sends nothing.
    #[test]
    fn a_menu_acts_only_on_the_row_it_was_opened_on() {
        let mut s = shown(&["a", "b", "c"]);
        let t = s.ask_read();
        assert!(s.answer_read(t, Ok(list(&["b", "a"]))));
        assert!(
            s.rows_for(&FallbackEdit::MoveUp(1, c("b")), None, false, false)
                .is_none()
        );
        assert!(
            s.rows_for(&FallbackEdit::Remove(2, c("c")), None, false, false)
                .is_none()
        );
        assert_eq!(
            sent(&s, FallbackEdit::MoveUp(1, c("a"))).as_deref(),
            Some("k1 k0")
        );
    }

    /// A late answer changes nothing it wasn't asked about: an older read
    /// is dropped, a read never overwrites a change out or one that ended
    /// after it was asked, and an answer for another change is dropped.
    #[test]
    fn a_late_answer_changes_nothing_it_was_not_asked_about() {
        let mut s = shown(&["a", "b"]);
        let older = s.ask_read();
        let newer = s.ask_read();
        assert!(s.answer_read(newer, Ok(list(&["b"]))));
        assert!(!s.answer_read(older, Ok(list(&["x"]))));
        assert_eq!(s.entries(), &[c("b")]);

        let mut s = shown(&["a", "b"]);
        let before = s.ask_read();
        let ticket = s
            .begin_change(&FallbackEdit::MoveDown(0, c("a")), None, false, false)
            .unwrap();
        assert_eq!(s.entries(), &[c("b"), c("a")]);
        // A read while it is out leaves what it shows alone.
        let during = s.ask_read();
        assert!(s.answer_read(during, Ok(list(&["a", "b"]))));
        assert_eq!(s.entries(), &[c("b"), c("a")]);
        assert!(s.busy());
        assert!(s.end_change(
            &ticket,
            Ok(HermesGatewayFallbacksChange {
                outcome: HermesSettingOutcome::Made,
                reason: None,
                current: Some(list(&["b", "a"])),
            })
        ));
        assert!(!s.busy());
        // A read asked before it ended leaves what it ended with.
        assert!(!s.answer_read(before, Ok(list(&["a", "b"]))));
        assert_eq!(s.entries(), &[c("b"), c("a")]);
        // An answer for a change no longer out is dropped.
        assert!(!s.end_change(
            &ticket,
            Ok(HermesGatewayFallbacksChange {
                outcome: HermesSettingOutcome::Made,
                reason: None,
                current: Some(list(&["x"])),
            })
        ));
    }

    /// How a change ended shows in the list and its notice; one the gateway
    /// didn't keep leaves it read-only until a later read lands.
    #[test]
    fn a_change_ends_by_its_answer() {
        let change = |outcome, reason, current: Option<&[&str]>| HermesGatewayFallbacksChange {
            outcome,
            reason,
            current: current.map(list),
        };
        use HermesSettingOutcome as O;
        use HermesSettingReason as R;
        /// An answer, what the list then shows, and its notice.
        type Case = (
            Result<HermesGatewayFallbacksChange, RpcError>,
            &'static [&'static str],
            Option<ModelNotice>,
        );
        let cases: Vec<Case> = vec![
            (Ok(change(O::Made, None, Some(&["b"]))), &["b"], None),
            (
                Ok(change(O::Refused, Some(R::Failed), None)),
                &["a", "b"],
                Some(ModelNotice::SaveFailed),
            ),
            (
                Ok(change(
                    O::Refused,
                    Some(R::ChangedElsewhere),
                    Some(&["a", "x", "b"]),
                )),
                &["a", "x", "b"],
                Some(ModelNotice::ChangedElsewhere),
            ),
            (
                Ok(change(O::Unknown, Some(R::Unverified), None)),
                &["a", "b"],
                Some(ModelNotice::OutcomeUnverified),
            ),
            (
                Err(RpcError::new(ErrorCode::Timeout)),
                &["a", "b"],
                Some(ModelNotice::OutcomeUnverified),
            ),
        ];
        for (answer, shows, notice) in cases {
            let mut s = shown(&["a", "b"]);
            let t = s
                .begin_change(&FallbackEdit::Remove(0, c("a")), None, false, false)
                .unwrap();
            assert!(s.end_change(&t, answer.clone()));
            let want: Vec<_> = shows.iter().map(|m| c(m)).collect();
            assert_eq!(s.entries(), want.as_slice(), "{answer:?}");
            assert_eq!(s.notice(), notice.as_ref(), "{answer:?}");
            assert!(!s.read_only());
        }

        let mut s = shown(&["a", "b"]);
        let t = s
            .begin_change(&FallbackEdit::Remove(0, c("a")), None, false, false)
            .unwrap();
        assert!(s.end_change(
            &t,
            Ok(change(O::Refused, Some(R::NotStored), Some(&["a", "b"])))
        ));
        assert!(s.read_only());
        assert!(
            s.rows_for(&FallbackEdit::Remove(0, c("a")), None, false, false)
                .is_none()
        );
        let again = s.ask_read();
        assert!(s.answer_read(again, Ok(list(&["a", "b"]))));
        assert!(!s.read_only());
    }
}
