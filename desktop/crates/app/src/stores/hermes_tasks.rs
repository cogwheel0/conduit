//! What Settings › Hermes Agent › Background Tasks holds, apart from
//! drawing it and asking the daemon.
//!
//! The tasks are read with the default model and changed one at a time
//! through `hermes.gatewayTasks.set` (one task) or
//! `hermes.gatewayTasks.useMainForAll` (every task). The daemon refuses a
//! change, unsent, once the task (or, for every task, the list) read right
//! before it is not the one shown, and decides the outcome from a read made
//! after it. The gateway may hold a model for a confirmation first: nothing
//! is written, and the change ends asking the view to put the question.
//!
//! | State | Fields | Allows |
//! |---|---|---|
//! | unread | `section` = `None` | a read |
//! | reading | `section` = `Loading`, read out | a newer read; nothing changes |
//! | shown | `section` = `Ready` | an edit ([`BackgroundTasks::can`]), with none out; a read; a read asked before the last change ended leaves the tasks alone |
//! | change out | `change` = seq | no second change; a read leaves the tasks (and the notice) alone |
//! | asked to confirm | the change ended `Confirm` | nothing out; the view asks, and Yes begins the same change again, confirmed |
//! | read-only | `read_only` = read seq | no change, until a read asked after it lands |
//! | failed / unavailable | `section` = `Failed` / `Unavailable` | a read (Try Again) |
//!
//! An edit names its task by key and the route it was drawn with, so one
//! asked from a menu opened on a task that changed or went since does
//! nothing.

use conduit_protocol::{
    ErrorCode, HermesGatewayTaskDto, HermesGatewayTasksChange, HermesGatewayTasksDto,
    HermesModelChangeOutcome, HermesModelChangeReason, HermesTaskRouteDto, RpcError,
};

use crate::stores::hermes_agent_settings::Section;
use crate::stores::hermes_default_model::ModelNotice;

/// The efforts a task takes: none (reasoning off), then Hermes's levels.
pub const TASK_EFFORTS: [&str; 8] = [
    "none", "minimal", "low", "medium", "high", "xhigh", "max", "ultra",
];

/// What the user asks of the tasks: one task (by key, with the route it
/// was drawn with) to use another route, or every task the main model.
#[derive(Clone, Debug, PartialEq)]
pub enum TaskEdit {
    Route {
        task: String,
        seen: HermesTaskRouteDto,
        target: HermesTaskRouteDto,
    },
    /// Every task the main model, for the tasks `seen` as the question
    /// showed them (each with its route).
    UseMainForAll { seen: Vec<HermesGatewayTaskDto> },
}

/// A read of the tasks, as asked.
#[derive(Clone, Copy, Debug)]
pub struct TasksReadTicket {
    seq: u64,
}

/// A change of the tasks, as asked: the edit, whether it was confirmed,
/// and the tasks shown when it began.
#[derive(Clone, Debug)]
pub struct TasksTicket {
    seq: u64,
    pub edit: TaskEdit,
    pub confirmed: bool,
    pub seen: Vec<HermesGatewayTaskDto>,
}

/// How a change ended, for its caller.
#[derive(Clone, Debug, PartialEq)]
pub enum TasksEnded {
    /// Not the change out (another came, or the store started again).
    Dropped,
    Taken,
    /// Nothing was written: the gateway asks first. The question is about
    /// `edit` (a task's route); `warning` is the gateway's own words.
    Confirm {
        edit: TaskEdit,
        warning: Option<String>,
    },
}

/// What the sheet says after a change: which task it was about (none for
/// every task) and how it ended.
#[derive(Clone, Debug, PartialEq)]
pub struct TasksNotice {
    pub task: Option<String>,
    pub notice: ModelNotice,
}

#[derive(Clone, Debug, Default)]
pub struct BackgroundTasks {
    pub section: Option<Section>,
    tasks: Vec<HermesGatewayTaskDto>,
    /// The change out: its seq, and the tasks shown just before it (put
    /// back when it ends with nothing read after).
    change: Option<(u64, Vec<HermesGatewayTaskDto>)>,
    notice: Option<TasksNotice>,
    /// The read sequence current when the last change ended.
    ended: Option<u64>,
    read_only: Option<u64>,
    reads_asked: u64,
    reads_taken: u64,
    changes_asked: u64,
}

impl BackgroundTasks {
    /// The tasks, in Hermes's order (a change's result while it is out).
    pub fn tasks(&self) -> &[HermesGatewayTaskDto] {
        &self.tasks
    }

    pub fn task(&self, key: &str) -> Option<&HermesGatewayTaskDto> {
        self.tasks.iter().find(|t| t.task == key)
    }

    pub fn notice(&self) -> Option<&TasksNotice> {
        self.notice.as_ref()
    }

    pub fn busy(&self) -> bool {
        self.change.is_some()
    }

    pub fn read_only(&self) -> bool {
        self.read_only.is_some()
    }

    /// Whether `edit` would send a request now: not while the tasks are
    /// unread, a change of them is out, or the Model section is read-only
    /// (`locked`) or has another change out (`section_busy`: the default
    /// model, the fallback list, or one of its settings); not for a task
    /// no longer drawn as it was, nor for a route that changes nothing or
    /// that Hermes doesn't take; and Use Main Model for All only for the
    /// tasks its question showed, while one of them is off its main route.
    /// The one test for a control's enabled state and for the send.
    pub fn can(&self, edit: &TaskEdit, locked: bool, section_busy: bool) -> bool {
        if self.section != Some(Section::Ready)
            || self.change.is_some()
            || self.read_only.is_some()
            || locked
            || section_busy
        {
            return false;
        }
        match edit {
            TaskEdit::UseMainForAll { seen } => {
                // While some task is off its main route, as core says (an
                // effort of its own counts; voice chat at the effort Hermes
                // ships doesn't).
                seen == &self.tasks && self.tasks.iter().any(|t| !t.on_main_route)
            }
            TaskEdit::Route { task, seen, target } => {
                self.task(task).is_some_and(|t| &t.route == seen) && route_allowed(seen, target)
            }
        }
    }

    /// Use Main Model for All for the tasks as shown now: what a question
    /// about it is good for.
    pub fn use_main_for_all(&self) -> TaskEdit {
        TaskEdit::UseMainForAll {
            seen: self.tasks.clone(),
        }
    }

    /// A read about to be asked.
    pub fn ask_read(&mut self) -> TasksReadTicket {
        self.reads_asked += 1;
        if self.section != Some(Section::Ready) {
            self.section = Some(Section::Loading);
        }
        TasksReadTicket {
            seq: self.reads_asked,
        }
    }

    /// The read `ticket` asked answered: taken unless a newer read was
    /// taken first. Whether it was.
    pub fn answer_read(
        &mut self,
        ticket: TasksReadTicket,
        answer: Result<HermesGatewayTasksDto, RpcError>,
    ) -> bool {
        if ticket.seq <= self.reads_taken {
            return false;
        }
        self.reads_taken = ticket.seq;
        // A change out keeps what it shows, and one that ended after this
        // read was asked keeps what it left.
        let left_alone = self.change.is_some() || self.ended.is_some_and(|at| at >= ticket.seq);
        match answer {
            // Unavailable (an API server): left alone too while it applies.
            Ok(dto) if !dto.available && !left_alone => {
                self.section = Some(Section::Unavailable);
                self.tasks.clear();
            }
            Ok(dto) => {
                if !left_alone {
                    self.tasks = dto.tasks;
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

    /// A change for `edit` (`confirmed`: after the gateway asked, and Yes
    /// was said): none when it would send nothing now ([`Self::can`]). The
    /// tasks show the result while it is out.
    pub fn begin_change(
        &mut self,
        edit: &TaskEdit,
        confirmed: bool,
        locked: bool,
        section_busy: bool,
    ) -> Option<TasksTicket> {
        if !self.can(edit, locked, section_busy) {
            // Free to change, but not what was shown when it was asked (a
            // read landed meanwhile): said, nothing sent.
            let free = self.section == Some(Section::Ready)
                && self.change.is_none()
                && self.read_only.is_none()
                && !locked
                && !section_busy;
            let moved = match edit {
                TaskEdit::Route { task, seen, .. } => {
                    self.task(task).is_some_and(|t| &t.route != seen)
                }
                TaskEdit::UseMainForAll { seen } => seen != &self.tasks,
            };
            if free && moved {
                self.notice = Some(TasksNotice {
                    task: match edit {
                        TaskEdit::Route { task, .. } => Some(task.clone()),
                        TaskEdit::UseMainForAll { .. } => None,
                    },
                    notice: ModelNotice::ChangedElsewhere,
                });
            }
            return None;
        }
        self.changes_asked += 1;
        let seq = self.changes_asked;
        let seen = self.tasks.clone();
        match edit {
            TaskEdit::Route { task, target, .. } => {
                if let Some(t) = self.tasks.iter_mut().find(|t| &t.task == task) {
                    t.route = target.clone();
                }
            }
            TaskEdit::UseMainForAll { .. } => {
                for t in &mut self.tasks {
                    t.route.choice = None;
                    t.on_main_route = true;
                }
            }
        }
        self.change = Some((seq, seen.clone()));
        self.notice = None;
        Some(TasksTicket {
            seq,
            edit: edit.clone(),
            confirmed,
            seen,
        })
    }

    /// The change `ticket` asked ended.
    pub fn end_change(
        &mut self,
        ticket: &TasksTicket,
        answer: Result<HermesGatewayTasksChange, RpcError>,
    ) -> TasksEnded {
        match self.change {
            Some((seq, _)) if seq == ticket.seq => {}
            _ => return TasksEnded::Dropped,
        }
        let (_, rollback) = self.change.take().expect("checked above");
        self.ended = Some(self.reads_asked);
        let mut ended = TasksEnded::Taken;
        let read = |dto: Option<HermesGatewayTasksDto>| dto.map(|d| d.tasks);
        let (shown, notice) = match answer {
            Ok(change) => match change.outcome {
                HermesModelChangeOutcome::Made => (read(change.current), None),
                HermesModelChangeOutcome::Confirm => {
                    ended = TasksEnded::Confirm {
                        edit: ticket.edit.clone(),
                        warning: change.warning,
                    };
                    (read(change.current), None)
                }
                // No read after it: what was shown stays.
                HermesModelChangeOutcome::Unknown
                    if change.reason == Some(HermesModelChangeReason::Unverified) =>
                {
                    (None, Some(ModelNotice::OutcomeUnverified))
                }
                HermesModelChangeOutcome::Unknown => {
                    (read(change.current), Some(ModelNotice::OutcomeUnknown))
                }
                HermesModelChangeOutcome::Refused => {
                    (read(change.current), Some(refusal(change.reason)))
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
        self.tasks = shown.unwrap_or(rollback);
        self.notice = notice.map(|notice| TasksNotice {
            task: match &ticket.edit {
                TaskEdit::Route { task, .. } => Some(task.clone()),
                TaskEdit::UseMainForAll { .. } => None,
            },
            notice,
        });
        ended
    }
}

/// Whether Hermes takes `target` for a task drawn with `seen`: a change at
/// all; the main model only from a model of the task's own, and with no
/// effort; a model with a provider and an id; an effort Hermes knows.
fn route_allowed(seen: &HermesTaskRouteDto, target: &HermesTaskRouteDto) -> bool {
    if target == seen {
        return false;
    }
    // An effort as written that Conduit doesn't list is kept as it is; only
    // a new one must be one Hermes knows.
    if let Some(effort) = &target.effort
        && target.effort != seen.effort
        && !TASK_EFFORTS.contains(&effort.as_str())
    {
        return false;
    }
    match &target.choice {
        None => seen.choice.is_some() && target.effort.is_none(),
        Some(c) => {
            !c.provider.trim().is_empty()
                && !c.provider.trim().eq_ignore_ascii_case("auto")
                && !c.model.trim().is_empty()
        }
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
    use conduit_protocol::HermesGatewayModelChoiceDto;

    use super::*;

    fn c(model: &str) -> HermesGatewayModelChoiceDto {
        HermesGatewayModelChoiceDto {
            provider: "harbor-labs".into(),
            model: model.into(),
        }
    }

    fn pinned(model: &str, effort: Option<&str>) -> HermesTaskRouteDto {
        HermesTaskRouteDto {
            choice: Some(c(model)),
            effort: effort.map(str::to_string),
        }
    }

    /// `key` with `route`; on its main route when it has neither a model
    /// nor an effort of its own (core says so for the daemon).
    fn task(key: &str, route: HermesTaskRouteDto) -> HermesGatewayTaskDto {
        HermesGatewayTaskDto {
            task: key.into(),
            label: None,
            plugin: false,
            inherits_from: None,
            on_main_route: route == HermesTaskRouteDto::default(),
            route,
        }
    }

    fn list(tasks: Vec<HermesGatewayTaskDto>) -> HermesGatewayTasksDto {
        HermesGatewayTasksDto {
            available: true,
            tasks,
        }
    }

    /// `vision` on kestrel with no effort; `compression` on the main
    /// model.
    fn shown() -> BackgroundTasks {
        let mut s = BackgroundTasks::default();
        let t = s.ask_read();
        assert!(s.answer_read(
            t,
            Ok(list(vec![
                task("vision", pinned("kestrel", None)),
                task("compression", HermesTaskRouteDto::default()),
            ]))
        ));
        s
    }

    fn route(task: &str, seen: HermesTaskRouteDto, target: HermesTaskRouteDto) -> TaskEdit {
        TaskEdit::Route {
            task: task.into(),
            seen,
            target,
        }
    }

    fn change(
        outcome: HermesModelChangeOutcome,
        reason: Option<HermesModelChangeReason>,
    ) -> HermesGatewayTasksChange {
        HermesGatewayTasksChange {
            outcome,
            reason,
            current: None,
            warning: None,
        }
    }

    /// Each control is enabled exactly when its request would be made.
    #[test]
    fn an_edit_is_offered_exactly_when_it_would_be_sent() {
        let s = shown();
        let main = HermesTaskRouteDto::default();
        let table: Vec<(TaskEdit, bool)> = vec![
            // Another model, an effort, back to the main model.
            (
                route("vision", pinned("kestrel", None), pinned("lumen", None)),
                true,
            ),
            (
                route(
                    "vision",
                    pinned("kestrel", None),
                    pinned("kestrel", Some("high")),
                ),
                true,
            ),
            (route("vision", pinned("kestrel", None), main.clone()), true),
            (
                route("compression", main.clone(), pinned("lumen", None)),
                true,
            ),
            // Nothing changes; the main model where it is already; the main
            // model with an effort; an effort Hermes doesn't know; an
            // automatic or blank model.
            (
                route("vision", pinned("kestrel", None), pinned("kestrel", None)),
                false,
            ),
            (route("compression", main.clone(), main.clone()), false),
            (
                route(
                    "vision",
                    pinned("kestrel", None),
                    HermesTaskRouteDto {
                        choice: None,
                        effort: Some("high".into()),
                    },
                ),
                false,
            ),
            (
                route(
                    "vision",
                    pinned("kestrel", None),
                    pinned("kestrel", Some("turbo")),
                ),
                false,
            ),
            (
                route(
                    "compression",
                    main.clone(),
                    HermesTaskRouteDto {
                        choice: Some(HermesGatewayModelChoiceDto {
                            provider: "auto".into(),
                            model: "m".into(),
                        }),
                        effort: None,
                    },
                ),
                false,
            ),
            (route("compression", main.clone(), pinned(" ", None)), false),
            // Drawn with another route than the task has now, or gone.
            (
                route("vision", pinned("other", None), pinned("lumen", None)),
                false,
            ),
            (route("curator", main.clone(), pinned("lumen", None)), false),
            (s.use_main_for_all(), true),
            // Use Main Model for All for tasks as they were before a read.
            (
                TaskEdit::UseMainForAll {
                    seen: vec![task("vision", main.clone())],
                },
                false,
            ),
        ];
        for (edit, want) in table {
            assert_eq!(s.can(&edit, false, false), want, "{edit:?}");
        }
        // Read-only, another change out in the section, unread: nothing.
        let any = route("vision", pinned("kestrel", None), pinned("lumen", None));
        assert!(!s.can(&any, true, false));
        assert!(!s.can(&any, false, true));
        assert!(!s.can(&s.use_main_for_all(), false, true));
        let unread = BackgroundTasks::default();
        assert!(!unread.can(&unread.use_main_for_all(), false, false));
        // A change of the tasks out: nothing else.
        let mut out = shown();
        assert!(out.begin_change(&any, false, false, false).is_some());
        assert!(!out.can(&out.use_main_for_all(), false, false));
        // An effort as written that Conduit doesn't list doesn't stop
        // another model; a new unlisted one is still refused.
        let mut odd = BackgroundTasks::default();
        let t = odd.ask_read();
        odd.answer_read(
            t,
            Ok(list(vec![task("vision", pinned("kestrel", Some("turbo")))])),
        );
        let seen = pinned("kestrel", Some("turbo"));
        assert!(odd.can(
            &route("vision", seen.clone(), pinned("lumen", Some("turbo"))),
            false,
            false
        ));
        assert!(!odd.can(
            &route("vision", seen, pinned("kestrel", Some("warp"))),
            false,
            false
        ));

        // Use Main Model for All once the tasks moved since its question:
        // refused, and said.
        let mut moved = shown();
        let asked = moved.use_main_for_all();
        let t = moved.ask_read();
        moved.answer_read(
            t,
            Ok(list(vec![
                task("vision", pinned("kestrel", None)),
                task("compression", pinned("lumen", Some("high"))),
            ])),
        );
        assert!(moved.begin_change(&asked, false, false, false).is_none());
        assert_eq!(
            moved.notice(),
            Some(&TasksNotice {
                task: None,
                notice: ModelNotice::ChangedElsewhere
            })
        );

        // Use Main Model for All is offered while some task is off its main
        // route, as core says: a task with only an effort of its own counts;
        // voice chat at the effort Hermes ships for it doesn't.
        let effort_only = HermesTaskRouteDto {
            choice: None,
            effort: Some("high".into()),
        };
        let voice_shipped = HermesGatewayTaskDto {
            on_main_route: true,
            ..task(
                "voice_chat",
                HermesTaskRouteDto {
                    choice: None,
                    effort: Some("none".into()),
                },
            )
        };
        let mut only_effort = BackgroundTasks::default();
        let t = only_effort.ask_read();
        only_effort.answer_read(
            t,
            Ok(list(vec![
                task("review", effort_only),
                voice_shipped.clone(),
            ])),
        );
        assert!(only_effort.can(&only_effort.use_main_for_all(), false, false));
        let mut only_shipped = BackgroundTasks::default();
        let t = only_shipped.ask_read();
        only_shipped.answer_read(t, Ok(list(vec![voice_shipped])));
        assert!(!only_shipped.can(&only_shipped.use_main_for_all(), false, false));

        // Every task on the main model: Use Main Model for All is off, and
        // Main Model isn't offered again, also to voice chat, whose effort
        // there is the one Hermes ships (none).
        let mut all_main = BackgroundTasks::default();
        let t = all_main.ask_read();
        let shipped = HermesTaskRouteDto {
            choice: None,
            effort: Some("none".into()),
        };
        all_main.answer_read(
            t,
            Ok(list(vec![
                task("vision", main.clone()),
                HermesGatewayTaskDto {
                    on_main_route: true,
                    ..task("voice_chat", shipped.clone())
                },
            ])),
        );
        assert!(!all_main.can(&all_main.use_main_for_all(), false, false));
        assert!(!all_main.can(&route("voice_chat", shipped, main.clone()), false, false));
    }

    /// A late answer changes nothing it wasn't asked about: an older read
    /// is dropped, a read never overwrites a change out or one that ended
    /// after it was asked, and an answer for another change is dropped.
    #[test]
    fn a_late_answer_changes_nothing_it_was_not_asked_about() {
        let mut s = shown();
        let older = s.ask_read();
        let newer = s.ask_read();
        assert!(s.answer_read(
            newer,
            Ok(list(vec![task("vision", HermesTaskRouteDto::default())]))
        ));
        assert!(!s.answer_read(older, Ok(list(vec![]))));
        assert_eq!(s.tasks().len(), 1);

        let mut s = shown();
        let edit = route("vision", pinned("kestrel", None), pinned("lumen", None));
        let first = s.begin_change(&edit, false, false, false).unwrap();
        let during = s.ask_read();
        // Asked while the change is out, first answered after it ended.
        let later = s.ask_read();
        assert!(s.answer_read(
            during,
            Ok(list(vec![task("vision", pinned("other", None))]))
        ));
        // The change out keeps what it shows.
        assert_eq!(s.task("vision").unwrap().route, pinned("lumen", None));
        let mut made = change(HermesModelChangeOutcome::Made, None);
        made.current = Some(list(vec![task("vision", pinned("lumen", None))]));
        let stale = TasksTicket {
            seq: 99,
            ..first.clone()
        };
        assert_eq!(s.end_change(&stale, Ok(made.clone())), TasksEnded::Dropped);
        assert!(s.busy());
        assert_eq!(s.end_change(&first, Ok(made)), TasksEnded::Taken);
        assert!(!s.busy());
        // A read asked before it ended leaves what it ended on alone.
        assert!(s.answer_read(later, Ok(list(vec![task("vision", pinned("other", None))]))));
        assert_eq!(s.task("vision").unwrap().route, pinned("lumen", None));

        // An unavailable answer while a change is out changes nothing either.
        let mut s = shown();
        let t = s.begin_change(&edit, false, false, false).unwrap();
        let during = s.ask_read();
        assert!(s.answer_read(
            during,
            Ok(HermesGatewayTasksDto {
                available: false,
                tasks: vec![]
            })
        ));
        let mut made = change(HermesModelChangeOutcome::Made, None);
        made.current = Some(list(vec![task("vision", pinned("lumen", None))]));
        s.end_change(&t, Ok(made));
        assert_eq!(s.section, Some(Section::Ready));
        assert_eq!(s.task("vision").unwrap().route, pinned("lumen", None));
    }

    /// A change ends by its answer: the read after it is shown, a refusal
    /// says why, not stored turns the section read-only until a read asked
    /// after it lands, the gateway's question is handed back (about the
    /// edit asked, nothing else), and with no answer what was shown stays.
    #[test]
    fn a_change_ends_by_its_answer() {
        let edit = route("vision", pinned("kestrel", None), pinned("lumen", None));

        let mut s = shown();
        let t = s.begin_change(&edit, false, false, false).unwrap();
        let mut asked = change(HermesModelChangeOutcome::Confirm, None);
        asked.warning = Some("synthetic warning".into());
        assert_eq!(
            s.end_change(&t, Ok(asked)),
            TasksEnded::Confirm {
                edit: edit.clone(),
                warning: Some("synthetic warning".into())
            }
        );
        assert_eq!(s.task("vision").unwrap().route, pinned("kestrel", None));
        assert!(s.can(&edit, false, false));

        let mut s = shown();
        let t = s.begin_change(&edit, false, false, false).unwrap();
        let mut kept = change(
            HermesModelChangeOutcome::Refused,
            Some(HermesModelChangeReason::NotStored),
        );
        kept.current = Some(list(vec![task("vision", pinned("kestrel", None))]));
        s.end_change(&t, Ok(kept));
        assert!(s.read_only());
        assert_eq!(
            s.notice(),
            Some(&TasksNotice {
                task: Some("vision".into()),
                notice: ModelNotice::NotStored
            })
        );
        assert!(!s.can(&edit, false, false));
        let after = s.ask_read();
        s.answer_read(
            after,
            Ok(list(vec![task("vision", pinned("kestrel", None))])),
        );
        assert!(!s.read_only());
        assert!(s.can(&edit, false, false));

        for (reason, notice) in [
            (
                HermesModelChangeReason::ChangedElsewhere,
                ModelNotice::ChangedElsewhere,
            ),
            (
                HermesModelChangeReason::RestartRequired,
                ModelNotice::RestartRequired,
            ),
            (HermesModelChangeReason::Rejected, ModelNotice::Rejected),
            (HermesModelChangeReason::Locked, ModelNotice::Locked),
            (HermesModelChangeReason::Failed, ModelNotice::SaveFailed),
        ] {
            let mut s = shown();
            let t = s
                .begin_change(&s.use_main_for_all(), false, false, false)
                .unwrap();
            s.end_change(
                &t,
                Ok(change(HermesModelChangeOutcome::Refused, Some(reason))),
            );
            assert_eq!(
                s.notice(),
                Some(&TasksNotice { task: None, notice }),
                "{reason:?}"
            );
            // No read came with it: what was shown before stays.
            assert_eq!(s.task("vision").unwrap().route, pinned("kestrel", None));
        }

        let mut s = shown();
        let t = s.begin_change(&edit, false, false, false).unwrap();
        s.end_change(&t, Err(RpcError::new(ErrorCode::Timeout)));
        assert_eq!(s.notice().unwrap().notice, ModelNotice::OutcomeUnverified);
        assert_eq!(s.task("vision").unwrap().route, pinned("kestrel", None));
    }
}
