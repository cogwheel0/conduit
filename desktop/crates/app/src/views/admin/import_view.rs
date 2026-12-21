//! The CSV import pane: its file, preview, question, one-row-at-a-time
//! run and the way out. What it holds is in [`super::import`].

use std::rc::Rc;

use conduit_components::ActiveConduitTheme as _;
use conduit_components::views::kit::Button;
use conduit_protocol::{
    AdminImportFailure, AdminImportKind, AdminImportProblem, AdminRefusal, methods,
};
use gpui_kit::prelude::*;
use gpui_kit::{
    AnyElement, Context, FontWeight, PathPromptOptions, Role, SharedString, Window, div, px,
};

use super::defaults::Leaving;
use super::groups::GroupAction;
use super::import::{AskedImport, ImportState, RowOutcome, RunKind};
use super::state::Action;
use super::{AdminWindow, Section};
use crate::l10n::{ActiveL10n as _, L10n};
use crate::shell::sheet::SheetSpec;

/// What one of the pane's buttons does.
type PaneAction = Rc<dyn Fn(&mut AdminWindow, &mut Window, &mut Context<AdminWindow>)>;

/// The app's latest preview, by number: a preview that times out after a
/// newer one was asked needs no cancel (the newer one made it install
/// nothing), and one with no id would end the newer import. App-wide, as
/// the daemon's rule is per connection and a closed window can't say.
#[derive(Default)]
struct LatestPreview(u64);

impl gpui_kit::Global for LatestPreview {}

impl AdminWindow {
    /// A change of the window's is out: nothing of the import starts.
    pub(super) fn import_window_busy(&self) -> bool {
        self.users.changing.is_some() || self.groups.changing.is_some() || self.settings.saving
    }

    /// Import Users… or Import Members…: the pane opens, empty. Import
    /// Users… covers the people's forms: their drafts end as a new Add
    /// User's do, fields emptied. A group's switches stay its own draft,
    /// asked about when the window closes.
    pub(super) fn open_import(
        &mut self,
        kind: AdminImportKind,
        group_id: Option<String>,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        let offered = match kind {
            AdminImportKind::Users => self.users.can_change(Action::Add),
            AdminImportKind::Members => self.groups.can(GroupAction::AddMembers),
            AdminImportKind::Unknown => false,
        };
        if self.import.is_some() || !offered {
            return;
        }
        let account = self.users.account_id.clone();
        if kind == AdminImportKind::Users {
            self.users.end_drafts();
            self.tidy_forms(window, cx);
        }
        self.import = Some(ImportState::new(account, kind, group_id));
        cx.notify();
    }

    /// Choose a CSV File…: the file panel, then the daemon reads it.
    fn choose_import_file(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        let paths = cx.prompt_for_paths(PathPromptOptions {
            files: true,
            directories: false,
            multiple: false,
            prompt: None,
        });
        cx.spawn_in(window, async move |this, cx| {
            let Ok(Ok(Some(mut picked))) = paths.await else {
                return;
            };
            let Some(path) = picked.pop() else { return };
            let _ = this.update(cx, |this, cx| {
                this.read_import(path.to_string_lossy().to_string(), cx)
            });
        })
        .detach();
    }

    /// The daemon reads the file. The read outlives the pane and the window:
    /// an answer no import takes (the pane closed, another file chosen, the
    /// window gone) has its rows dropped at once, and a call that gave up
    /// while still the app's latest preview (the daemon may still be
    /// reading) cancels whatever the app holds or reads there, so none stay
    /// held. An older one needs nothing: the newer preview, sent first on
    /// the same connection, already made it install nothing.
    pub(super) fn read_import(&mut self, path: String, cx: &mut Context<Self>) {
        let generation = self.groups.next_read();
        let Some(request) = self
            .import
            .as_mut()
            .and_then(|i| i.preview_request(generation, path))
        else {
            return;
        };
        let rpc = self.rpc(cx);
        let account_id = request.account_id.clone();
        let mine = {
            let latest = cx.default_global::<LatestPreview>();
            latest.0 += 1;
            latest.0
        };
        let call = cx.background_spawn(rpc.call::<methods::AdminImportPreview>(&request));
        cx.spawn(async move |this, cx| {
            let result = call.await;
            let taken = this
                .update(cx, |this, cx| {
                    let Some(import) = this.import.as_mut() else {
                        return false;
                    };
                    let taken = match &result {
                        Ok(preview) => import.adopt_preview(generation, preview.clone()),
                        Err(e) => {
                            log::warn!("admin.import.preview: {}", e.code.as_str());
                            import.preview_failed(generation);
                            false
                        }
                    };
                    cx.notify();
                    taken
                })
                .unwrap_or(false);
            let latest =
                cx.update(|cx| cx.try_global::<LatestPreview>().map(|l| l.0)) == Some(mine);
            let key = match &result {
                Ok(preview) if !taken && !preview.import_id.is_empty() => {
                    Some(conduit_protocol::AdminImportKey {
                        account_id: preview.account_id.clone(),
                        import_id: preview.import_id.clone(),
                    })
                }
                // No import id ever came: whatever the window has there.
                Err(e) if latest && e.code == conduit_protocol::ErrorCode::Timeout => {
                    Some(conduit_protocol::AdminImportKey {
                        account_id,
                        import_id: String::new(),
                    })
                }
                _ => None,
            };
            if let Some(key) = key {
                let _ = rpc.call::<methods::AdminImportCancel>(&key).await;
            }
        })
        .detach();
        cx.notify();
    }

    /// Import (or Retry): asked first; the Yes is good only for the import
    /// and rows it asked about.
    fn ask_import(&mut self, asked: AskedImport, window: &mut Window, cx: &mut Context<Self>) {
        let Some(import) = self.import.as_ref() else {
            return;
        };
        let l = cx.l10n().clone();
        let title = match import.kind {
            AdminImportKind::Members => l.desktop_admin_import_ask_members_title(),
            _ => l.desktop_admin_import_ask_users_title(),
        };
        let spec = SheetSpec::new(
            title,
            l.desktop_admin_import_ask_message(asked.lines.len() as i64, &self.server(cx)),
            l.desktop_workspace_import_run(),
            l.cancel(),
        )
        .cancel_default();
        let ask = crate::views::sheet::ask_for_account(&self.stores, window, spec, cx);
        cx.spawn_in(window, async move |this, cx| {
            if !ask.await {
                return;
            }
            let _ = this.update(cx, |this, cx| {
                let busy = this.import_window_busy();
                if this.import.as_mut().is_some_and(|i| i.start(&asked, busy)) {
                    this.drive_import(cx);
                }
            });
        })
        .detach();
    }

    pub(super) fn check_import_again(&mut self, cx: &mut Context<Self>) {
        let busy = self.import_window_busy();
        if self.import.as_mut().is_some_and(|i| i.start_check(busy)) {
            self.drive_import(cx);
        }
    }

    /// The run's next call, then the one after its answer: one at a time.
    fn drive_import(&mut self, cx: &mut Context<Self>) {
        let generation = self.groups.next_read();
        let Some((kind, key)) = self
            .import
            .as_mut()
            .and_then(|i| i.next_request(generation))
        else {
            self.import_ended(cx);
            return;
        };
        let rpc = self.rpc(cx);
        let call = cx.background_spawn(async move {
            match kind {
                RunKind::Send => rpc.call::<methods::AdminImportRow>(&key).await,
                RunKind::Check => rpc.call::<methods::AdminImportCheck>(&key).await,
            }
        });
        self._import = Some(cx.spawn(async move |this, cx| {
            let result = call.await;
            let _ = this.update(cx, |this, cx| {
                let Some(import) = this.import.as_mut() else {
                    return;
                };
                match result {
                    Ok(answer) => {
                        if !import.adopt_row(generation, &answer) {
                            return;
                        }
                    }
                    Err(e) if e.code == conduit_protocol::ErrorCode::NotFound => {
                        log::warn!("admin.import.row: {}", e.code.as_str());
                        import.call_gone(generation);
                    }
                    Err(e) => {
                        log::warn!("admin.import.row: {}", e.code.as_str());
                        import.call_failed(generation);
                    }
                }
                this.drive_import(cx);
            });
        }));
        cx.notify();
    }

    /// A run over with someone added: the section it was made in reads
    /// again now, and the other when next shown (a members import changes
    /// people's groups; a users import, Add Members' people).
    pub(super) fn import_ended(&mut self, cx: &mut Context<Self>) {
        self.import_may_have_written(cx);
        cx.notify();
    }

    fn stop_import(&mut self, cx: &mut Context<Self>) {
        if let Some(import) = self.import.as_mut() {
            import.stop();
        }
        cx.notify();
    }

    /// Every way out of an open import (its Close, another section, the
    /// window's close, Quit): refused with a beep while a row is out, asked
    /// first while ready rows are unsent; then the daemon's rows are
    /// dropped and `then` runs.
    pub(super) fn leaving_import(
        &mut self,
        window: &mut Window,
        cx: &mut Context<Self>,
        then: impl FnOnce(&mut Self, &mut Window, &mut Context<Self>) + 'static,
    ) {
        let Some(import) = self.import.as_ref() else {
            then(self, window, cx);
            return;
        };
        match import.leaving() {
            Leaving::Refused => {
                crate::shell::sheet::beep(cx);
                return;
            }
            Leaving::Go => {
                self.drop_import(cx);
                then(self, window, cx);
                return;
            }
            Leaving::Ask => {}
        }
        let l = cx.l10n().clone();
        let spec = SheetSpec::new(
            l.desktop_discard_changes_title(),
            l.desktop_discard_changes_message(),
            l.desktop_discard(),
            l.cancel(),
        )
        .destructive();
        let ask = crate::views::sheet::ask_for_account(&self.stores, window, spec, cx);
        cx.spawn_in(window, async move |this, cx| {
            if !ask.await {
                return;
            }
            let _ = this.update_in(cx, |this, window, cx| {
                if this
                    .import
                    .as_ref()
                    .is_some_and(|i| i.leaving() == Leaving::Refused)
                {
                    return;
                }
                this.drop_import(cx);
                then(this, window, cx);
            });
        })
        .detach();
    }

    /// Something of the import may have reached the server (a row added,
    /// not known, or out): the section shown reads again now, and the others
    /// when next shown. A row stays not known until a check settles it.
    fn import_may_have_written(&mut self, cx: &mut Context<Self>) {
        let Some(import) = self.import.as_ref() else {
            return;
        };
        if !import.may_have_written() {
            return;
        }
        let made_in = match import.kind {
            AdminImportKind::Members => Section::Groups,
            _ => Section::Users,
        };
        let shown = self.section;
        self.fresh.change_ended(made_in, shown);
        self.refresh_section(shown, cx);
    }

    pub(super) fn drop_import(&mut self, cx: &mut Context<Self>) {
        self.import_may_have_written(cx);
        if let Some(cancel) = self.import.take().and_then(|i| i.cancel_of()) {
            let call = self.rpc(cx).call::<methods::AdminImportCancel>(&cancel);
            cx.background_spawn(async move {
                let _ = call.await;
            })
            .detach();
        }
        self._import = None;
        cx.notify();
    }

    /// Another section chosen: through the import's way out, if one is open.
    pub(super) fn choose_section(
        &mut self,
        section: Section,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        if super::shown_section(section, self.groups_offered) == self.section {
            return;
        }
        self.leaving_import(window, cx, move |this, _, cx| {
            this.show_section(section, cx)
        });
    }

    /// The pane, in place of the section's content.
    pub(super) fn import_pane(&mut self, server: &str, cx: &mut Context<Self>) -> AnyElement {
        let l = cx.l10n().clone();
        let t = cx.conduit().clone();
        let r = t.roles;
        let m = t.metrics;
        let Some(import) = self.import.clone() else {
            return div().into_any_element();
        };
        let busy = self.import_window_busy();
        let view = cx.entity().downgrade();
        let (title, help) = match import.kind {
            AdminImportKind::Members => (
                l.desktop_admin_import_members_title(),
                l.desktop_admin_import_members_help(),
            ),
            _ => (
                l.desktop_admin_import_users_title(),
                l.desktop_admin_import_users_help(),
            ),
        };
        let preview = import.preview.clone();
        let failure = import
            .not_read
            .then(|| l.desktop_admin_import_no_preview())
            .or_else(|| {
                preview.as_ref().and_then(|p| p.failure).map(|f| match f {
                    AdminImportFailure::Unreadable | AdminImportFailure::Unknown => {
                        l.desktop_admin_import_unreadable()
                    }
                    AdminImportFailure::Empty => l.desktop_admin_import_empty(),
                    AdminImportFailure::TooLarge => l.desktop_admin_import_too_large(),
                    AdminImportFailure::TooManyRows => l.desktop_admin_import_too_many_rows(1000),
                    AdminImportFailure::NotAdmin => l.desktop_admin_not_admin(server),
                    // The column names are the file's own words, in every
                    // language.
                    AdminImportFailure::Header => {
                        l.desktop_admin_import_header(match import.kind {
                            AdminImportKind::Members => "Name, Email",
                            _ => "Name, Email, Password, Role",
                        })
                    }
                })
            });
        let rows = preview.as_ref().map(|p| p.rows.clone()).unwrap_or_default();
        let (added, not_added, not_known, _) = import.summary();
        let status = match import.progress() {
            Some((RunKind::Send, done, total)) => {
                Some(l.desktop_admin_import_progress(done as i64, total as i64))
            }
            Some((RunKind::Check, done, total)) => {
                Some(l.desktop_admin_import_checking(done as i64, total as i64))
            }
            None if !import.outcomes.is_empty() => Some(l.desktop_admin_import_summary(
                added as i64,
                not_added as i64,
                not_known as i64,
            )),
            None => import.ready_count().map(|(ready, total)| {
                l.desktop_admin_import_ready_count(ready as i64, total as i64)
            }),
        };
        let button =
            |id: &'static str, label: String, enabled: bool, primary: bool, act: PaneAction| {
                let view = view.clone();
                let b = Button::new(id, label).disabled(!enabled).on_click(Rc::new(
                    move |_, window, cx| {
                        let act = act.clone();
                        let _ = view.update(cx, |v, cx| act(v, window, cx));
                    },
                ));
                if primary { b.primary() } else { b }
            };
        let import_asked = import.import_of(busy);
        let retry_asked = import.retry_of(busy);
        let actions = div()
            .flex()
            .items_center()
            .justify_end()
            .gap(px(8.))
            .child(button(
                "admin-import-close",
                l.desktop_close(),
                true,
                false,
                Rc::new(|v, window, cx| v.leaving_import(window, cx, |_, _, _| {})),
            ))
            .when(import.check_of(busy), |d| {
                d.child(button(
                    "admin-import-check",
                    l.desktop_apple_check_again(),
                    true,
                    false,
                    Rc::new(|v, _, cx| v.check_import_again(cx)),
                ))
            })
            .when_some(retry_asked, |d, asked| {
                d.child(button(
                    "admin-import-retry",
                    l.retry(),
                    true,
                    false,
                    Rc::new(move |v, window, cx| v.ask_import(asked.clone(), window, cx)),
                ))
            })
            .when(import.stop_of(), |d| {
                d.child(button(
                    "admin-import-stop",
                    l.desktop_admin_import_stop(),
                    true,
                    false,
                    Rc::new(|v, _, cx| v.stop_import(cx)),
                ))
            })
            .child(button(
                "admin-import-run",
                l.desktop_workspace_import_run(),
                import_asked.is_some(),
                true,
                Rc::new(move |v, window, cx| {
                    let busy = v.import_window_busy();
                    if let Some(asked) = v.import.as_ref().and_then(|i| i.import_of(busy)) {
                        v.ask_import(asked, window, cx);
                    }
                }),
            ));
        let list = div()
            .id("admin-import-rows")
            .role(Role::List)
            .aria_label(SharedString::from(title.clone()))
            .flex_1()
            .min_h_0()
            .overflow_y_scroll()
            .flex()
            .flex_col()
            .children(rows.iter().map(|row| {
                let outcome = import.outcomes.get(&row.line).copied();
                let state = row_state(
                    row.problem,
                    outcome,
                    import.running().is_some(),
                    &import,
                    &l,
                );
                let password = (import.kind == AdminImportKind::Users).then(|| {
                    if row.has_password {
                        l.desktop_admin_import_password_set()
                    } else {
                        l.desktop_admin_import_password_none()
                    }
                });
                let role = row.role.map(|r| {
                    let name = match r {
                        conduit_protocol::AdminRole::Admin => "admin",
                        conduit_protocol::AdminRole::User => "user",
                        _ => "pending",
                    };
                    super::role_label(name, &l)
                });
                let spoken = [
                    Some(row.name.clone()),
                    Some(row.email.clone()),
                    role.clone(),
                    password.as_ref().map(|p| format!("{}: {p}", l.password())),
                    Some(state.clone()),
                ]
                .into_iter()
                .flatten()
                .filter(|s| !s.is_empty())
                .collect::<Vec<_>>()
                .join(", ");
                div()
                    .id(SharedString::from(format!("admin-import-row-{}", row.line)))
                    .role(Role::ListItem)
                    .aria_label(SharedString::from(spoken))
                    .px(px(6.))
                    .py(px(4.))
                    .flex()
                    .items_center()
                    .gap(px(10.))
                    .text_size(px(m.control))
                    .child(
                        div()
                            .w(px(30.))
                            .flex_none()
                            .text_color(r.text_subtle)
                            .child(row.line.to_string()),
                    )
                    .child(div().flex_1().min_w_0().truncate().child(row.name.clone()))
                    .child(div().flex_1().min_w_0().truncate().child(row.email.clone()))
                    // Every users row has the role column, read or not, so
                    // the columns line up.
                    .when(import.kind == AdminImportKind::Users, |d| {
                        d.child(div().w(px(110.)).flex_none().truncate().children(role))
                    })
                    .when_some(password, |d, p| {
                        d.child(div().w(px(80.)).flex_none().truncate().child(p))
                    })
                    .child(
                        div()
                            .w(px(220.))
                            .flex_none()
                            .text_color(r.text_subtle)
                            .child(state),
                    )
            }));
        div()
            .id("admin-import")
            .role(Role::Group)
            .aria_label(SharedString::from(title.clone()))
            .flex_1()
            .min_w_0()
            .min_h_0()
            .p(px(16.))
            .flex()
            .flex_col()
            .gap(px(10.))
            .child(conduit_components::views::kit::heading(
                "admin-import-title",
                title,
                2,
                m.control + 2.,
                FontWeight::SEMIBOLD,
                r.text,
            ))
            .child(
                div()
                    .text_size(px(m.small))
                    .text_color(r.text_subtle)
                    .child(help),
            )
            .child(div().flex().child({
                let enabled = import.running().is_none() && !import.reading() && !busy;
                button(
                    "admin-import-choose",
                    l.desktop_admin_import_choose_ellipsis(),
                    enabled,
                    false,
                    Rc::new(|v, window, cx| v.choose_import_file(window, cx)),
                )
            }))
            .when(import.reading(), |d| {
                d.child(super::note("admin-import-reading", l.desktop_loading(), &t))
            })
            .when_some(failure, |d, f| {
                d.child(super::note("admin-import-failure", f, &t))
            })
            .when_some(status, |d, s| {
                d.child(super::note("admin-import-status", s, &t))
            })
            .when(import.gone, |d| {
                let said = if import.group_gone {
                    l.desktop_admin_group_gone()
                } else {
                    l.desktop_admin_import_gone()
                };
                d.child(super::note("admin-import-gone", said, &t))
            })
            .child(list)
            .child(actions)
            .into_any_element()
    }
}

/// What a row says: its problem, or its outcome, or that it is ready (or
/// wasn't sent, once a run has ended without it).
pub(super) fn row_state(
    problem: Option<AdminImportProblem>,
    outcome: Option<RowOutcome>,
    running: bool,
    import: &ImportState,
    l: &L10n,
) -> String {
    if let Some(problem) = problem {
        return match problem {
            AdminImportProblem::Format | AdminImportProblem::Unknown => {
                l.desktop_admin_import_problem_format()
            }
            AdminImportProblem::Role => l.desktop_admin_import_problem_role(),
            AdminImportProblem::Email => l.desktop_admin_import_problem_email(),
            AdminImportProblem::NoPassword => l.desktop_admin_import_problem_no_password(),
            AdminImportProblem::NoName => l.desktop_admin_import_problem_no_name(),
            AdminImportProblem::DuplicateInFile => l.desktop_admin_import_problem_duplicate(),
        };
    }
    match outcome {
        Some(RowOutcome::Added) => l.desktop_admin_import_added(),
        Some(RowOutcome::NotKnown) => l.desktop_admin_import_not_known(),
        // Check Again found no one (or, for members, not in the group): no
        // refusal was given.
        Some(RowOutcome::Retry(None)) => l.desktop_admin_import_not_found_when_checked(),
        Some(RowOutcome::NotAdded(reason)) | Some(RowOutcome::Retry(reason)) => {
            l.desktop_admin_import_not_added(&refusal_text(reason, l))
        }
        None if !running && (import.gone || !import.outcomes.is_empty()) => {
            l.desktop_admin_import_not_sent()
        }
        None => l.desktop_admin_import_ready(),
    }
}

fn refusal_text(reason: Option<AdminRefusal>, l: &L10n) -> String {
    match reason {
        Some(AdminRefusal::EmailTaken) => l.desktop_admin_email_taken(),
        Some(AdminRefusal::InvalidEmail) => l.desktop_admin_invalid_email(),
        Some(AdminRefusal::Password) => l.desktop_admin_password_refused(),
        Some(AdminRefusal::NotFound) => l.desktop_admin_import_no_account(),
        Some(AdminRefusal::Archived) => l.desktop_admin_import_archived(),
        Some(AdminRefusal::NotSent) => l.desktop_admin_import_nothing_sent(),
        _ => l.desktop_admin_change_refused(),
    }
}

#[cfg(test)]
mod tests {
    use conduit_protocol::{AdminImportKind, AdminRefusal};

    use super::super::import::{ImportState, RowOutcome};
    use super::row_state;
    use crate::l10n::L10n;

    /// #1856: a members row refused because its person is archived says
    /// so, not the generic refusal (it has no Retry: it is not added).
    #[test]
    fn a_member_refused_as_archived_says_why() {
        let l = L10n::new("en");
        let import = ImportState::new("a".into(), AdminImportKind::Members, Some("g".into()));
        let archived = RowOutcome::NotAdded(Some(AdminRefusal::Archived));
        assert_eq!(
            row_state(None, Some(archived), false, &import, &l),
            "Not added: this person is archived."
        );
    }
}
