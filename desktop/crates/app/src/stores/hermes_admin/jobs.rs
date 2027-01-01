//! The jobs the pages show, and their switches.

use std::collections::HashSet;

use conduit_protocol::{
    HermesJobDto, HermesJobNotice, HermesJobRef, HermesJobToggle, HermesJobs, NoticeLevel, methods,
};
use gpui_kit::{AsyncApp, Context, WeakEntity};

use super::follow::tell;
use super::{HermesAdminStore, Loaded, Order};
use crate::l10n::ActiveL10n as _;
use crate::stores::Stores;

/// `job` as it is once it is `on`, or paused.
fn turn(job: &mut HermesJobDto, on: bool) {
    if job.enabled == on {
        return;
    }
    job.enabled = on;
    let state = if on { "scheduled" } else { "paused" };
    job.state = job.state.take().map(|_| state.to_string());
}

/// What a job is called: its name, or else the start of its prompt.
pub fn job_name(job: &HermesJobDto) -> String {
    (job.name.clone())
        .filter(|n| !n.trim().is_empty())
        .unwrap_or_else(|| job.prompt.lines().next().unwrap_or_default().to_string())
}

impl HermesAdminStore {
    /// Pauses or resumes job `id`: shown at once, and as it was again where that is
    /// refused.
    pub fn set_job_enabled(&mut self, stores: &Stores, id: &str, on: bool, cx: &mut Context<Self>) {
        let Some(rpc) = self.rpc() else { return };
        let number = self.jobs_pressed.press(id, on, !on);
        self.show_job(id, on, cx);
        let ticket = self.ask_jobs();
        let call = rpc.call::<methods::HermesSetJobEnabled>(&HermesJobToggle {
            id: id.to_string(),
            enabled: on,
            connection: self.connection(),
        });
        let id = id.to_string();
        let (stores, opened) = (stores.clone(), self.opened());
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            let result = call.await;
            let _ = this.update(cx, |s, cx| {
                // Another connection's jobs now.
                if !s.is_current(ticket.generation) {
                    return;
                }
                let last = s.jobs_pressed.answered(&id, number);
                let l = cx.l10n().clone();
                let (level, text) = match result {
                    Ok(jobs) => {
                        s.answer_jobs(ticket, jobs, cx);
                        let done = if on {
                            l.hermes_job_resumed()
                        } else {
                            l.hermes_job_paused_success()
                        };
                        (NoticeLevel::Success, done)
                    }
                    Err(e) => {
                        log::info!("hermes.jobs.setEnabled: {e}");
                        if let Some(said) = last {
                            s.show_job(&id, said, cx);
                        }
                        let failed = if on {
                            l.hermes_job_resume_failed()
                        } else {
                            l.hermes_job_pause_failed()
                        };
                        (NoticeLevel::Error, failed)
                    }
                };
                // Of the last press alone.
                if last.is_some() {
                    cx.defer(move |cx| tell(&stores, &opened, level, text, cx));
                }
            });
        })
        .detach();
    }

    /// Deletes job `id`: gone at once, and back in its place where that is refused.
    pub fn delete_job(&mut self, stores: &Stores, id: &str, cx: &mut Context<Self>) {
        let Some(rpc) = self.rpc() else { return };
        if !self.jobs_leaving.leave(id) {
            return;
        }
        let mut name = id.to_string();
        if let Some(Loaded::Ready(list)) = &mut self.jobs {
            if let Some(job) = list.jobs.iter().find(|job| job.id == id) {
                name = job_name(job);
            }
            self.jobs_leaving.hide(&mut list.jobs, |job| &job.id);
        }
        self.changed(cx);
        let ticket = self.ask_jobs();
        let call = rpc.call::<methods::HermesDeleteJob>(&HermesJobRef {
            id: id.to_string(),
            connection: self.connection(),
        });
        let id = id.to_string();
        let (stores, opened) = (stores.clone(), self.opened());
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            let result = call.await;
            let _ = this.update(cx, |s, cx| {
                // Another connection's jobs now.
                if !s.is_current(ticket.generation) {
                    return;
                }
                match result {
                    Ok(jobs) => {
                        s.jobs_leaving.gone(&id);
                        s.answer_jobs(ticket, jobs, cx);
                    }
                    Err(e) => {
                        log::info!("hermes.deleteJob: {e}");
                        match &mut s.jobs {
                            Some(Loaded::Ready(list)) => {
                                (s.jobs_leaving).back(&id, &mut list.jobs, |job| &job.id);
                            }
                            _ => {
                                s.jobs_leaving.gone(&id);
                            }
                        }
                        s.changed(cx);
                        let text = cx.l10n().delete_refused(&name);
                        cx.defer(move |cx| tell(&stores, &opened, NoticeLevel::Error, text, cx));
                    }
                }
            });
        })
        .detach();
    }

    fn show_job(&mut self, id: &str, on: bool, cx: &mut Context<Self>) {
        if let Some(Loaded::Ready(list)) = &mut self.jobs
            && let Some(job) = list.jobs.iter_mut().find(|j| j.id == id)
        {
            turn(job, on);
        }
        if let Some(job) = self.jobs_leaving.saved(id) {
            turn(job, on);
        }
        self.changed(cx);
    }

    /// Jobs that answered just now (newer than any read still out).
    pub fn adopt_jobs(&mut self, jobs: HermesJobs, cx: &mut Context<Self>) {
        let ticket = self.ask_jobs();
        self.answer_jobs(ticket, jobs, cx);
    }

    /// The jobs, as they were `read` or kept from before a read that failed.
    pub(super) fn take_jobs(&mut self, mut jobs: HermesJobs, read: bool, cx: &mut Context<Self>) {
        self.jobs_leaving.hide(&mut jobs.jobs, |job| &job.id);
        for job in &mut jobs.jobs {
            turn(job, self.jobs_pressed.shown(&job.id, job.enabled));
        }
        // A run that ended has its final title in the history.
        let was_running: HashSet<String> = self
            .jobs
            .as_ref()
            .and_then(Loaded::ready)
            .into_iter()
            .flat_map(|j| j.jobs.iter().filter(|j| j.running))
            .map(|j| j.id.clone())
            .collect();
        let again: Vec<String> = jobs
            .jobs
            .iter()
            .filter(|j| {
                !j.running && was_running.contains(&j.id) || read && self.runs_unread(&j.id)
            })
            .map(|j| j.id.clone())
            .collect();
        self.jobs = Some(Loaded::Ready(jobs));
        for id in again {
            if self.runs_open.contains(&id) {
                self.load_runs(&id, cx);
            } else {
                self.runs.remove(&id);
            }
        }
        self.changed(cx);
        self.sync_poll(cx);
    }

    /// Whether job `id`'s open history could not be read, and is not being
    /// read: read again with the list, which says the gateway is there.
    fn runs_unread(&self, id: &str) -> bool {
        self.runs_open.contains(id)
            && matches!(self.runs.get(id), Some(Loaded::Failed(_)))
            && !self.runs_order.get(id).is_some_and(Order::waiting)
    }

    /// The notices the window has not said yet.
    pub fn take_notices(&mut self) -> Vec<HermesJobNotice> {
        std::mem::take(&mut self.pending_notices)
    }
}
