//! The Admin Panel's CSV import (people to the server, or existing people
//! to a group), apart from drawing it ([`super::import_view`]).
//!
//! The daemon reads the file and holds its rows, passwords included; the
//! window only ever has each row's line, name, email, role and whether it
//! has a password. Rows go one at a time, in file order, each by its line
//! and the import's id; every call carries a number from the window's one
//! read counter, and an answer to any other is dropped.
//!
//! | State | Fields | Allows |
//! |---|---|---|
//! | reading | `reading` = the preview read's number | nothing |
//! | preview | `preview`, no `run` | Import, when rows are ready and unsent ([`ImportState::import_of`]) |
//! | running | `run` = what is sent and what is left | Stop ([`ImportState::stop_of`]); one row out at a time |
//! | stopped or done | `outcomes` | Import for rows still unsent, Check Again for rows not known, Retry for rows found not added |
//! | gone | `gone`: the daemon answered a row or a check with no such import | nothing but choosing a file again; each row keeps its outcome |

use std::collections::{BTreeMap, VecDeque};

use conduit_protocol::{
    AdminChangeOutcome, AdminImportFile, AdminImportKey, AdminImportKind, AdminImportPreview,
    AdminImportRowKey, AdminImportRowResult, AdminRefusal,
};

use super::defaults::Leaving;

/// A row's outcome, said only from its answer.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum RowOutcome {
    Added,
    /// Refused, with the server's reason when it gave one: not offered
    /// again.
    NotAdded(Option<AdminRefusal>),
    /// Its answer never came: it may have been made. Check Again looks it
    /// up before anything is sent again.
    NotKnown,
    /// Nothing of it was sent (its lookup failed), or Check Again found no
    /// one with its email (or not in the group), when an add may already
    /// have gone out: Retry sends it again.
    Retry(Option<AdminRefusal>),
}

/// What a run sends for each of its rows.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum RunKind {
    /// The row itself (a change).
    Send,
    /// Whether a row not known was made (a read).
    Check,
}

/// The question before a run of changes: its Yes is good only for the
/// import and the rows it named.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct AskedImport {
    pub import_id: String,
    pub lines: Vec<i64>,
}

/// One import, from its preview to its last answer.
#[derive(Clone)]
pub struct ImportState {
    pub account_id: String,
    pub kind: AdminImportKind,
    pub group_id: Option<String>,
    /// The preview read out, by its number; 0 with none.
    reading: u64,
    pub preview: Option<AdminImportPreview>,
    /// The read ended with no preview from the daemon; nothing of it is
    /// held there.
    pub not_read: bool,
    pub outcomes: BTreeMap<i64, RowOutcome>,
    run: Option<(RunKind, VecDeque<i64>)>,
    /// How many rows the run set out with.
    run_size: usize,
    /// The call out: its number and row.
    out: Option<(u64, i64)>,
    stopping: bool,
    /// The account is no longer an admin: nothing more is sent.
    pub not_admin: bool,
    /// The daemon holds no such import any more (its window's session
    /// ended, it restarted, or the import ended there): nothing of it can
    /// be sent or checked.
    pub gone: bool,
    /// The members import's group is no longer on the server (also
    /// [`Self::gone`]): said once in the pane.
    pub group_gone: bool,
}

impl ImportState {
    pub fn new(account_id: String, kind: AdminImportKind, group_id: Option<String>) -> Self {
        Self {
            account_id,
            kind,
            group_id,
            reading: 0,
            preview: None,
            not_read: false,
            outcomes: BTreeMap::new(),
            run: None,
            run_size: 0,
            out: None,
            stopping: false,
            not_admin: false,
            gone: false,
            group_gone: false,
        }
    }

    pub fn reading(&self) -> bool {
        self.reading != 0
    }

    pub fn running(&self) -> Option<RunKind> {
        self.run.as_ref().map(|(kind, _)| *kind)
    }

    /// A file chosen: read as `generation`. Not while a call is out.
    pub fn preview_request(&mut self, generation: u64, path: String) -> Option<AdminImportFile> {
        if self.out.is_some() || self.run.is_some() || self.reading() {
            return None;
        }
        self.reading = generation;
        self.preview = None;
        self.not_read = false;
        self.gone = false;
        self.group_gone = false;
        self.outcomes.clear();
        self.not_admin = false;
        Some(AdminImportFile {
            account_id: self.account_id.clone(),
            path,
            kind: self.kind,
            group_id: self.group_id.clone(),
        })
    }

    pub fn adopt_preview(&mut self, generation: u64, preview: AdminImportPreview) -> bool {
        if generation != self.reading || preview.account_id != self.account_id {
            return false;
        }
        self.reading = 0;
        if preview.failure == Some(conduit_protocol::AdminImportFailure::NotAdmin) {
            self.not_admin = true;
        }
        self.preview = Some(preview);
        true
    }

    /// The preview's read ended with no answer: nothing is held, and the
    /// pane says the file wasn't read.
    pub fn preview_failed(&mut self, generation: u64) {
        if generation == self.reading {
            self.reading = 0;
            self.not_read = true;
        }
    }

    fn import_id(&self) -> Option<&str> {
        self.preview
            .as_ref()
            .map(|p| p.import_id.as_str())
            .filter(|id| !id.is_empty())
    }

    /// Rows ready and never sent, in file order.
    pub fn unsent(&self) -> Vec<i64> {
        let Some(preview) = &self.preview else {
            return vec![];
        };
        if self.import_id().is_none() {
            return vec![];
        }
        preview
            .rows
            .iter()
            .filter(|r| r.problem.is_none() && !self.outcomes.contains_key(&r.line))
            .map(|r| r.line)
            .collect()
    }

    fn lines_where(&self, f: impl Fn(&RowOutcome) -> bool) -> Vec<i64> {
        self.outcomes
            .iter()
            .filter(|(_, o)| f(o))
            .map(|(l, _)| *l)
            .collect()
    }

    fn idle(&self, window_busy: bool) -> bool {
        !window_busy
            && !self.not_admin
            && !self.gone
            && self.out.is_none()
            && self.run.is_none()
            && !self.reading()
    }

    /// Import: the rows still unsent, once no row is not known (those are
    /// looked up first); offered exactly when its question would be asked.
    pub fn import_of(&self, window_busy: bool) -> Option<AskedImport> {
        let lines = self.unsent();
        let unknown = !self.lines_where(|o| *o == RowOutcome::NotKnown).is_empty();
        (self.idle(window_busy) && !unknown && !lines.is_empty()).then(|| AskedImport {
            import_id: self.import_id().unwrap_or_default().to_string(),
            lines,
        })
    }

    /// Retry: the rows looked up and found not added, and none not known
    /// (those are looked up first).
    pub fn retry_of(&self, window_busy: bool) -> Option<AskedImport> {
        let lines = self.lines_where(|o| matches!(o, RowOutcome::Retry(_)));
        let unknown = !self.lines_where(|o| *o == RowOutcome::NotKnown).is_empty();
        (self.idle(window_busy) && !unknown && !lines.is_empty()).then(|| AskedImport {
            import_id: self.import_id().unwrap_or_default().to_string(),
            lines,
        })
    }

    /// Check Again: offered exactly when a row is not known.
    pub fn check_of(&self, window_busy: bool) -> bool {
        self.idle(window_busy) && !self.lines_where(|o| *o == RowOutcome::NotKnown).is_empty()
    }

    /// The run under way: what it sends, how many rows it has answered and
    /// how many it set out with.
    pub fn progress(&self) -> Option<(RunKind, usize, usize)> {
        let (kind, queue) = self.run.as_ref()?;
        let left = queue.len() + usize::from(self.out.is_some());
        Some((*kind, self.run_size - left, self.run_size))
    }

    pub fn stop_of(&self) -> bool {
        self.running() == Some(RunKind::Send) && !self.stopping
    }

    /// Yes to the question: good only while it would still ask the same.
    pub fn start(&mut self, asked: &AskedImport, window_busy: bool) -> bool {
        let same = self.import_of(window_busy).as_ref() == Some(asked)
            || self.retry_of(window_busy).as_ref() == Some(asked);
        if !same {
            return false;
        }
        self.run = Some((RunKind::Send, asked.lines.iter().copied().collect()));
        self.run_size = asked.lines.len();
        self.stopping = false;
        true
    }

    pub fn start_check(&mut self, window_busy: bool) -> bool {
        if !self.check_of(window_busy) {
            return false;
        }
        let lines = self.lines_where(|o| *o == RowOutcome::NotKnown);
        self.run_size = lines.len();
        self.run = Some((RunKind::Check, lines.into()));
        self.stopping = false;
        true
    }

    /// The next call of the run, as `generation`; none while one is out,
    /// or once the run is over (or stopped).
    pub fn next_request(&mut self, generation: u64) -> Option<(RunKind, AdminImportRowKey)> {
        if self.out.is_some() {
            return None;
        }
        let import_id = self.import_id()?.to_string();
        let (kind, queue) = self.run.as_mut()?;
        let kind = *kind;
        let line = match queue.pop_front() {
            Some(line) if !self.stopping => line,
            _ => {
                self.run = None;
                self.stopping = false;
                return None;
            }
        };
        self.out = Some((generation, line));
        Some((
            kind,
            AdminImportRowKey {
                account_id: self.account_id.clone(),
                import_id,
                line,
            },
        ))
    }

    /// A row's answer; one for any other call changes nothing.
    pub fn adopt_row(&mut self, generation: u64, result: &AdminImportRowResult) -> bool {
        let Some((out, line)) = self.out else {
            return false;
        };
        if out != generation
            || result.line != line
            || result.account_id != self.account_id
            || Some(result.import_id.as_str()) != self.import_id()
        {
            return false;
        }
        self.out = None;
        if result.not_admin {
            self.not_admin = true;
            self.run = None;
            return true;
        }
        // The group is gone: the row stored nothing, and the import has
        // ended in the daemon too.
        if result.group_gone {
            self.group_gone = true;
            self.gone = true;
            self.run = None;
            self.stopping = false;
            return true;
        }
        let outcome = match result.outcome {
            AdminChangeOutcome::Made => RowOutcome::Added,
            AdminChangeOutcome::Unknown => RowOutcome::NotKnown,
            AdminChangeOutcome::Refused if result.retry => RowOutcome::Retry(result.refusal),
            AdminChangeOutcome::Refused => RowOutcome::NotAdded(result.refusal),
        };
        self.outcomes.insert(line, outcome);
        // Stopped, nothing left, or a row not known (the server didn't
        // answer in time, so the next would likely wait as long): the run
        // is over now.
        if self.stopping
            || outcome == RowOutcome::NotKnown
            || self.run.as_ref().is_some_and(|(_, q)| q.is_empty())
        {
            self.run = None;
            self.stopping = false;
        }
        true
    }

    /// The call `generation` ended with no answer: a row sent may have been
    /// made, so it is not known; a check leaves it as it was. The run ends.
    pub fn call_failed(&mut self, generation: u64) {
        let Some((out, line)) = self.out else {
            return;
        };
        if out != generation {
            return;
        }
        self.out = None;
        if self.running() == Some(RunKind::Send) {
            self.outcomes.insert(line, RowOutcome::NotKnown);
        }
        self.run = None;
    }

    /// The call `generation` was answered: no such import. The daemon
    /// refuses before anything is sent (a send is refused before its
    /// write), so the row out keeps the outcome it had; nothing more is
    /// offered.
    pub fn call_gone(&mut self, generation: u64) {
        if self.out.is_none_or(|(out, _)| out != generation) {
            return;
        }
        self.out = None;
        self.run = None;
        self.stopping = false;
        self.gone = true;
    }

    /// Stop: the row out ends; nothing after it is sent.
    pub fn stop(&mut self) {
        if !self.stop_of() {
            return;
        }
        if self.out.is_some() {
            self.stopping = true;
        } else {
            self.run = None;
        }
    }

    /// Leaving the import (its pane closed, the window closed, Quit): not
    /// while a call is out; asked first while ready rows are unsent.
    pub fn leaving(&self) -> Leaving {
        match () {
            _ if self.out.is_some() => Leaving::Refused,
            // Gone: nothing is held there, so nothing is lost by leaving.
            _ if self.gone => Leaving::Go,
            // Unsent, or never sent though answered (its lookup failed).
            _ if !self.unsent().is_empty()
                || !self
                    .lines_where(|o| *o == RowOutcome::Retry(Some(AdminRefusal::NotSent)))
                    .is_empty() =>
            {
                Leaving::Ask
            }
            _ => Leaving::Go,
        }
    }

    /// What drops the daemon's rows when the pane goes.
    pub fn cancel_of(&self) -> Option<AdminImportKey> {
        if self.gone {
            return None;
        }
        Some(AdminImportKey {
            account_id: self.account_id.clone(),
            import_id: self.import_id()?.to_string(),
        })
    }

    /// The server may no longer be as the window's lists show it: a row of
    /// this import added, not known, or out now, or its group gone (the
    /// Groups list still holds it, whether or not a row was written).
    pub fn may_have_written(&self) -> bool {
        self.group_gone
            || self.out.is_some()
            || self
                .outcomes
                .values()
                .any(|o| matches!(o, RowOutcome::Added | RowOutcome::NotKnown))
    }

    /// The preview's (ready, total), while it is one: none once the import
    /// is gone, as its rows are then not sent.
    pub fn ready_count(&self) -> Option<(usize, usize)> {
        let preview = self.preview.as_ref()?;
        if self.gone || preview.failure.is_some() {
            return None;
        }
        let ready = preview.rows.iter().filter(|r| r.problem.is_none()).count();
        Some((ready, preview.rows.len()))
    }

    /// (added, not added, not known, still unsent).
    pub fn summary(&self) -> (usize, usize, usize, usize) {
        let count = |f: fn(&RowOutcome) -> bool| self.outcomes.values().filter(|o| f(o)).count();
        (
            count(|o| *o == RowOutcome::Added),
            count(|o| matches!(o, RowOutcome::NotAdded(_) | RowOutcome::Retry(_))),
            count(|o| *o == RowOutcome::NotKnown),
            self.unsent().len(),
        )
    }
}

#[cfg(test)]
mod tests {
    use conduit_protocol::{AdminImportProblem, AdminImportRow};

    use super::*;

    const ME: &str = "account-avery";

    fn preview(id: &str, problems: &[Option<AdminImportProblem>]) -> AdminImportPreview {
        AdminImportPreview {
            account_id: ME.into(),
            import_id: id.into(),
            kind: AdminImportKind::Users,
            group_id: None,
            rows: problems
                .iter()
                .enumerate()
                .map(|(i, problem)| AdminImportRow {
                    line: i as i64 + 2,
                    name: format!("Person {i}"),
                    email: format!("person{i}@example.test"),
                    role: None,
                    has_password: true,
                    problem: *problem,
                })
                .collect(),
            failure: None,
        }
    }

    fn answer(
        id: &str,
        line: i64,
        outcome: AdminChangeOutcome,
        refusal: Option<AdminRefusal>,
        retry: bool,
    ) -> AdminImportRowResult {
        AdminImportRowResult {
            account_id: ME.into(),
            import_id: id.into(),
            line,
            outcome,
            refusal,
            retry,
            not_admin: false,
            group_gone: false,
        }
    }

    /// Read, previewed with `rows` (None = ready).
    fn previewed(id: &str, rows: &[Option<AdminImportProblem>]) -> ImportState {
        let mut s = ImportState::new(ME.into(), AdminImportKind::Users, None);
        s.preview_request(1, "/tmp/people.csv".into()).unwrap();
        assert!(s.adopt_preview(1, preview(id, rows)));
        s
    }

    /// Sends the next row as `generation` and answers it.
    fn send(s: &mut ImportState, generation: u64, outcome: AdminChangeOutcome, retry: bool) -> i64 {
        let (_, key) = s.next_request(generation).unwrap();
        assert!(s.adopt_row(
            generation,
            &answer(&key.import_id, key.line, outcome, None, retry)
        ));
        key.line
    }

    #[test]
    fn import_check_again_retry_and_stop_are_offered_exactly_when_their_request_would_be_made() {
        // (what happened, window busy) → (Import, Retry, Check Again, Stop)
        type Step = fn() -> ImportState;
        // (Import, Retry, Check Again, Stop)
        type Offered = (bool, bool, bool, bool);
        let rows: [(&str, Step, bool, Offered); 16] = [
            (
                "reading",
                || {
                    let mut s = ImportState::new(ME.into(), AdminImportKind::Users, None);
                    s.preview_request(1, "/tmp/p.csv".into());
                    s
                },
                false,
                (false, false, false, false),
            ),
            (
                "previewed",
                || previewed("i1", &[None, Some(AdminImportProblem::Role)]),
                false,
                (true, false, false, false),
            ),
            (
                "previewed, window busy",
                || previewed("i1", &[None]),
                true,
                (false, false, false, false),
            ),
            (
                "nothing ready",
                || previewed("", &[Some(AdminImportProblem::Role)]),
                false,
                (false, false, false, false),
            ),
            (
                "a row out",
                || {
                    let mut s = previewed("i1", &[None, None]);
                    let asked = s.import_of(false).unwrap();
                    s.start(&asked, false);
                    s.next_request(2);
                    s
                },
                false,
                (false, false, false, true),
            ),
            (
                "one not known",
                || {
                    let mut s = previewed("i1", &[None]);
                    let asked = s.import_of(false).unwrap();
                    s.start(&asked, false);
                    send(&mut s, 2, AdminChangeOutcome::Unknown, false);
                    s.next_request(3);
                    s
                },
                false,
                (false, false, true, false),
            ),
            (
                "one found not added",
                || {
                    let mut s = previewed("i1", &[None]);
                    let asked = s.import_of(false).unwrap();
                    s.start(&asked, false);
                    send(&mut s, 2, AdminChangeOutcome::Refused, true);
                    s.next_request(3);
                    s
                },
                false,
                (false, true, false, false),
            ),
            (
                "all added",
                || {
                    let mut s = previewed("i1", &[None, None]);
                    let asked = s.import_of(false).unwrap();
                    s.start(&asked, false);
                    send(&mut s, 2, AdminChangeOutcome::Made, false);
                    send(&mut s, 3, AdminChangeOutcome::Made, false);
                    s.next_request(4);
                    s
                },
                false,
                (false, false, false, false),
            ),
            (
                "no longer an admin",
                || {
                    let mut s = previewed("i1", &[None, None]);
                    let asked = s.import_of(false).unwrap();
                    s.start(&asked, false);
                    let (_, key) = s.next_request(2).unwrap();
                    let mut a = answer("i1", key.line, AdminChangeOutcome::Refused, None, false);
                    a.not_admin = true;
                    s.adopt_row(2, &a);
                    s
                },
                false,
                (false, false, false, false),
            ),
            (
                "a send with no answer",
                || {
                    let mut s = previewed("i1", &[None, None]);
                    let asked = s.import_of(false).unwrap();
                    s.start(&asked, false);
                    s.next_request(2);
                    s.call_failed(2);
                    s
                },
                false,
                (false, false, true, false),
            ),
            (
                "a send answered not known, rows after it",
                || {
                    let mut s = previewed("i1", &[None, None, None]);
                    let asked = s.import_of(false).unwrap();
                    s.start(&asked, false);
                    send(&mut s, 2, AdminChangeOutcome::Unknown, false);
                    s
                },
                false,
                (false, false, true, false),
            ),
            (
                "the not-known row found not there, rows after it",
                || {
                    let mut s = previewed("i1", &[None, None, None]);
                    let asked = s.import_of(false).unwrap();
                    s.start(&asked, false);
                    send(&mut s, 2, AdminChangeOutcome::Unknown, false);
                    assert!(s.start_check(false));
                    send(&mut s, 3, AdminChangeOutcome::Refused, true);
                    s
                },
                false,
                (true, true, false, false),
            ),
            (
                "a send answered no such import",
                || {
                    let mut s = previewed("i1", &[None, None]);
                    let asked = s.import_of(false).unwrap();
                    s.start(&asked, false);
                    s.next_request(2);
                    s.call_gone(2);
                    s
                },
                false,
                (false, false, false, false),
            ),
            (
                "a check answered no such import",
                || {
                    let mut s = previewed("i1", &[None]);
                    let asked = s.import_of(false).unwrap();
                    s.start(&asked, false);
                    send(&mut s, 2, AdminChangeOutcome::Unknown, false);
                    s.next_request(3);
                    assert!(s.start_check(false));
                    s.next_request(4);
                    s.call_gone(4);
                    s
                },
                false,
                (false, false, false, false),
            ),
            (
                "a send answered the group is gone",
                || {
                    let mut s = previewed("i1", &[None, None]);
                    let asked = s.import_of(false).unwrap();
                    s.start(&asked, false);
                    let (_, key) = s.next_request(2).unwrap();
                    let mut a = answer("i1", key.line, AdminChangeOutcome::Refused, None, false);
                    a.group_gone = true;
                    assert!(s.adopt_row(2, &a));
                    assert!(s.group_gone && s.gone && s.running().is_none());
                    assert!(s.outcomes.is_empty(), "the row stored nothing");
                    // The window's Groups list still shows the group that is
                    // gone: it is read again, though no row was written.
                    assert!(s.may_have_written());
                    assert_eq!(s.leaving(), Leaving::Go);
                    assert_eq!(s.cancel_of(), None);
                    s
                },
                false,
                (false, false, false, false),
            ),
            (
                "a retry answered no such import",
                || {
                    let mut s = previewed("i1", &[None]);
                    let asked = s.import_of(false).unwrap();
                    s.start(&asked, false);
                    send(&mut s, 2, AdminChangeOutcome::Refused, true);
                    s.next_request(3);
                    let asked = s.retry_of(false).unwrap();
                    s.start(&asked, false);
                    s.next_request(4);
                    s.call_gone(4);
                    s
                },
                false,
                (false, false, false, false),
            ),
        ];
        for (label, step, busy, (import, retry, check, stop)) in rows {
            let s = step();
            assert_eq!(s.import_of(busy).is_some(), import, "{label}: Import");
            assert_eq!(s.retry_of(busy).is_some(), retry, "{label}: Retry");
            assert_eq!(s.check_of(busy), check, "{label}: Check Again");
            assert_eq!(s.stop_of(), stop, "{label}: Stop");
        }
    }

    #[test]
    fn a_yes_is_good_only_for_the_import_and_rows_it_asked_about() {
        let mut s = previewed("i1", &[None, None, None]);
        let asked = s.import_of(false).unwrap();
        assert_eq!(asked.lines, vec![2, 3, 4]);
        // Another file read since: its Yes does nothing.
        s.preview_request(2, "/tmp/other.csv".into());
        s.adopt_preview(2, preview("i2", &[None, None, None]));
        assert!(!s.start(&asked, false));
        // A row answered since (the rows it named changed): nothing.
        let mut s = previewed("i1", &[None, None]);
        let asked = s.import_of(false).unwrap();
        assert!(s.start(&asked, false));
        send(&mut s, 2, AdminChangeOutcome::Made, false);
        s.stop();
        assert!(s.next_request(3).is_none());
        assert!(!s.start(&asked, false));
        // The window busy meanwhile: nothing.
        let mut s = previewed("i1", &[None]);
        let asked = s.import_of(false).unwrap();
        assert!(!s.start(&asked, true));
        assert!(s.running().is_none());
    }

    #[test]
    fn rows_go_one_at_a_time_and_a_late_answer_changes_nothing_it_was_not_asked_about() {
        let mut s = previewed("i1", &[None, None]);
        let asked = s.import_of(false).unwrap();
        s.start(&asked, false);
        let (_, first) = s.next_request(5).unwrap();
        // One out at a time.
        assert!(s.next_request(6).is_none());
        // Another number, another row, another import: dropped.
        assert!(!s.adopt_row(
            4,
            &answer("i1", first.line, AdminChangeOutcome::Made, None, false)
        ));
        assert!(!s.adopt_row(5, &answer("i1", 3, AdminChangeOutcome::Made, None, false)));
        assert!(!s.adopt_row(
            5,
            &answer("i0", first.line, AdminChangeOutcome::Made, None, false)
        ));
        assert!(s.outcomes.is_empty());
        // Its own answer: said from it, each kind.
        assert!(s.adopt_row(
            5,
            &answer(
                "i1",
                2,
                AdminChangeOutcome::Refused,
                Some(AdminRefusal::EmailTaken),
                false
            )
        ));
        assert_eq!(
            s.outcomes[&2],
            RowOutcome::NotAdded(Some(AdminRefusal::EmailTaken))
        );
        let (_, _) = s.next_request(7).unwrap();
        // No answer at all (the session ended): not known, and the run ends.
        s.call_failed(7);
        assert_eq!(s.outcomes[&3], RowOutcome::NotKnown);
        assert!(s.running().is_none());
        // A preview answered after another was asked for is dropped too.
        let mut s = ImportState::new(ME.into(), AdminImportKind::Users, None);
        s.preview_request(1, "/tmp/a.csv".into());
        assert!(!s.adopt_preview(0, preview("i1", &[None])));
        assert!(s.preview.is_none());
    }

    #[test]
    fn stop_ends_the_run_after_the_row_out_and_the_rest_stay_unsent_for_another_import() {
        let mut s = previewed("i1", &[None, None, None]);
        let asked = s.import_of(false).unwrap();
        s.start(&asked, false);
        let (_, key) = s.next_request(2).unwrap();
        s.stop();
        assert!(!s.stop_of());
        // The row out still ends with its own answer.
        assert!(s.adopt_row(
            2,
            &answer("i1", key.line, AdminChangeOutcome::Made, None, false)
        ));
        // And the run is over at once.
        assert!(s.running().is_none());
        assert!(s.next_request(3).is_none());
        assert_eq!(s.outcomes.len(), 1);
        assert_eq!(s.import_of(false).unwrap().lines, vec![3, 4]);
        assert_eq!(s.summary(), (1, 0, 0, 2));
        // Progress counts the run's own rows.
        let asked = s.import_of(false).unwrap();
        s.start(&asked, false);
        assert_eq!(s.progress(), Some((RunKind::Send, 0, 2)));
        send(&mut s, 3, AdminChangeOutcome::Made, false);
        assert_eq!(s.progress(), Some((RunKind::Send, 1, 2)));
    }

    #[test]
    fn check_again_runs_over_the_rows_not_known_and_a_retry_waits_for_it() {
        let mut s = previewed("i1", &[None, None]);
        let asked = s.import_of(false).unwrap();
        s.start(&asked, false);
        send(&mut s, 2, AdminChangeOutcome::Unknown, false);
        // The run ended there; a second row not known (its call got no
        // answer, say) is set directly.
        assert!(s.next_request(4).is_none());
        s.outcomes.insert(3, RowOutcome::NotKnown);
        assert!(s.start_check(false));
        assert_eq!(s.running(), Some(RunKind::Check));
        // Found: added. Not there: offered to send again, once all are known.
        let (kind, key) = s.next_request(5).unwrap();
        assert_eq!((kind, key.line), (RunKind::Check, 2));
        s.adopt_row(5, &answer("i1", 2, AdminChangeOutcome::Made, None, false));
        assert!(s.retry_of(false).is_none());
        let (_, key) = s.next_request(6).unwrap();
        s.adopt_row(
            6,
            &answer("i1", key.line, AdminChangeOutcome::Refused, None, true),
        );
        assert!(s.next_request(7).is_none());
        assert_eq!(s.outcomes[&2], RowOutcome::Added);
        assert_eq!(s.retry_of(false).unwrap().lines, vec![3]);
        // A check that gets no answer leaves the row as it was.
        let mut s = previewed("i1", &[None]);
        let asked = s.import_of(false).unwrap();
        s.start(&asked, false);
        send(&mut s, 2, AdminChangeOutcome::Unknown, false);
        s.next_request(3);
        s.start_check(false);
        s.next_request(4).unwrap();
        s.call_failed(4);
        assert_eq!(s.outcomes[&2], RowOutcome::NotKnown);
    }

    #[test]
    fn leaving_is_refused_while_a_row_is_out_and_asked_while_rows_are_unsent() {
        let mut s = previewed("i1", &[None, None]);
        assert_eq!(s.leaving(), Leaving::Ask);
        let asked = s.import_of(false).unwrap();
        s.start(&asked, false);
        s.next_request(2).unwrap();
        assert_eq!(s.leaving(), Leaving::Refused);
        s.adopt_row(2, &answer("i1", 2, AdminChangeOutcome::Made, None, false));
        s.stop();
        assert_eq!(s.leaving(), Leaving::Ask);
        let asked = s.import_of(false).unwrap();
        s.start(&asked, false);
        send(&mut s, 3, AdminChangeOutcome::Refused, false);
        assert_eq!(s.leaving(), Leaving::Go);
        // A row whose lookup failed before anything was sent is still to
        // do: asked, as an unsent row is. Found not there: also asked.
        let mut s = previewed("i1", &[None]);
        let asked = s.import_of(false).unwrap();
        s.start(&asked, false);
        let (_, key) = s.next_request(2).unwrap();
        s.adopt_row(
            2,
            &answer(
                &key.import_id,
                key.line,
                AdminChangeOutcome::Refused,
                Some(AdminRefusal::NotSent),
                true,
            ),
        );
        assert_eq!(s.leaving(), Leaving::Ask, "a row never sent left unasked");
        // Gone: nothing is held, so nothing to lose.
        s.gone = true;
        assert_eq!(s.leaving(), Leaving::Go);
        // Nothing ready at all: nothing to lose.
        assert_eq!(
            previewed("", &[Some(AdminImportProblem::Email)]).leaving(),
            Leaving::Go
        );
    }

    #[test]
    fn a_read_with_no_answer_says_the_file_was_not_read_and_a_new_read_clears_it() {
        let mut s = ImportState::new(ME.into(), AdminImportKind::Users, None);
        s.preview_request(4, "/tmp/p.csv".into()).unwrap();
        s.preview_failed(3);
        assert!(s.reading() && !s.not_read, "another read's failure");
        s.preview_failed(4);
        assert!(!s.reading() && s.not_read && s.preview.is_none());
        assert!(s.import_of(false).is_none());
        s.preview_request(5, "/tmp/p.csv".into()).unwrap();
        assert!(!s.not_read);
        // A file refused by the daemon is its own answer, adopted as one.
        let mut refused = preview("", &[]);
        refused.failure = Some(conduit_protocol::AdminImportFailure::TooLarge);
        assert!(s.adopt_preview(5, refused));
        assert!(!s.not_read);
    }

    #[test]
    fn an_import_the_daemon_no_longer_holds_keeps_each_rows_outcome_holds_nothing_and_a_new_file_clears_it()
     {
        let mut s = previewed("i1", &[None, None, None, None]);
        let asked = s.import_of(false).unwrap();
        s.start(&asked, false);
        send(&mut s, 2, AdminChangeOutcome::Made, false);
        // Line 3's answer never came: not known.
        s.next_request(3);
        s.call_failed(3);
        assert!(s.start_check(false));
        s.next_request(4);
        // The daemon answers the check: no such import.
        s.call_gone(4);
        assert!(s.gone);
        assert_eq!(s.outcomes.get(&2), Some(&RowOutcome::Added));
        assert_eq!(s.outcomes.get(&3), Some(&RowOutcome::NotKnown));
        assert_eq!(s.summary(), (1, 0, 1, 2));
        // Nothing is held there: no question, and no cancel to send.
        assert_eq!(s.leaving(), Leaving::Go);
        assert_eq!(s.cancel_of(), None);
        assert!(!s.start_check(false));
        assert!(s.next_request(5).is_none());

        // A send answered so: nothing was sent for its row.
        let mut s = previewed("i2", &[None, None]);
        let asked = s.import_of(false).unwrap();
        s.start(&asked, false);
        s.next_request(2);
        s.call_gone(2);
        assert!(s.outcomes.is_empty());
        assert_eq!(s.running(), None);
        assert!(!s.start(&asked, false));

        // Another call's answer changes nothing.
        let mut other = previewed("i3", &[None]);
        let asked = other.import_of(false).unwrap();
        other.start(&asked, false);
        other.next_request(2);
        other.call_gone(9);
        assert!(!other.gone);

        // Choosing the file again starts over.
        s.preview_request(3, "/tmp/people.csv".into()).unwrap();
        assert!(!s.gone);
    }

    #[test]
    fn a_row_answered_not_known_ends_the_run_and_a_check_that_cant_tell_ends_its_run() {
        let mut s = previewed("i1", &[None, None, None]);
        let asked = s.import_of(false).unwrap();
        s.start(&asked, false);
        send(&mut s, 2, AdminChangeOutcome::Unknown, false);
        assert_eq!(s.running(), None, "the run went on past a not-known row");
        assert!(s.next_request(3).is_none());
        assert_eq!(s.summary(), (0, 0, 1, 2));
        assert!(s.may_have_written());
        // The check couldn't tell either: it ends too, the row still not
        // known.
        assert!(s.start_check(false));
        send(&mut s, 4, AdminChangeOutcome::Unknown, false);
        assert_eq!(s.running(), None);
        assert_eq!(s.outcomes.get(&2), Some(&RowOutcome::NotKnown));
        assert_eq!(s.leaving(), Leaving::Ask);
    }

    #[test]
    fn the_ready_count_is_said_only_while_the_preview_is_one_and_a_write_may_have_happened_only_once_a_row_went()
     {
        let mut s = previewed("i1", &[None, Some(AdminImportProblem::Role)]);
        assert_eq!(s.ready_count(), Some((1, 2)));
        assert!(!s.may_have_written());
        let asked = s.import_of(false).unwrap();
        s.start(&asked, false);
        s.next_request(2);
        assert!(s.may_have_written(), "a row out");
        s.call_gone(2);
        assert_eq!(s.ready_count(), None, "rows not sent, said as ready");
        assert!(!s.may_have_written());
        let mut refused = previewed("", &[]);
        refused.preview.as_mut().unwrap().failure =
            Some(conduit_protocol::AdminImportFailure::Header);
        assert_eq!(refused.ready_count(), None);
    }
}
