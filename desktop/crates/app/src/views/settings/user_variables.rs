//! Settings › Profile's user variables, for an Open WebUI account, as Open
//! WebUI's Settings › Account lists them (`profile.variables`,
//! `profile.variables.update`): rows of a name and a value that the server
//! puts in a model's system prompt for `{{user.variables.<name>}}`.
//!
//! They are saved by Save Profile, as on the web: the rows go first (the
//! daemon checks them as the web does, and a row at fault stops the save
//! with nothing sent), then the details. After a save, or one whose outcome
//! is not known, the rows are read back from the server, locked until that
//! read lands. Rows typed and not saved stay while the pane does (leaving
//! the tab), as the details do, and go with it (another account, Settings
//! closed), but for those of a save that was refused. Values are never logged.

use std::rc::Rc;

use conduit_components::ActiveConduitTheme as _;
use conduit_components::assets::IconName;
use conduit_components::views::kit::{Button, IconButton, bare_input, field_frame, setting_row};
use conduit_daemon::RpcError;
use conduit_protocol::{
    ErrorCode, NoParams, ProfileEdit, UserVariableDto, UserVariablesEdit, methods,
};
use gpui_kit::component::input::{InputState, Textarea, TextareaState};
use gpui_kit::prelude::*;
use gpui_kit::{
    AnyElement, App, AsyncWindowContext, ClickEvent, Context, ElementId, Entity, SharedString,
    WeakEntity, Window, div, px,
};

use crate::l10n::{ActiveL10n as _, L10n};
use crate::stores::profile::Details;
use crate::views::forms;

use super::profile::{ProfileNote, ProfilePane};

/// One row: the variable's name and its value (several lines allowed).
pub struct VariableRow {
    pub name: Entity<InputState>,
    pub value: Entity<TextareaState>,
}

/// Why the rows were not saved: the first row at fault (from the daemon's
/// check, the web's), with the name typed there.
#[derive(Clone, Debug, PartialEq)]
pub enum VariableProblem {
    NameRequired(usize),
    NameInvalid(usize, String),
    Duplicate(usize, String),
    TooLong(usize, String),
    TooLarge,
}

impl VariableProblem {
    fn row(&self) -> Option<usize> {
        match self {
            Self::NameRequired(i)
            | Self::NameInvalid(i, _)
            | Self::Duplicate(i, _)
            | Self::TooLong(i, _) => Some(*i),
            Self::TooLarge => None,
        }
    }

    fn text(&self, l10n: &L10n) -> String {
        match self {
            Self::NameRequired(_) => l10n.desktop_user_variable_name_required(),
            Self::NameInvalid(_, name) => l10n.desktop_user_variable_name_invalid(name),
            Self::Duplicate(_, name) => l10n.desktop_user_variable_name_duplicate(name),
            Self::TooLong(_, name) => l10n.desktop_user_variable_value_too_long(name),
            Self::TooLarge => l10n.desktop_user_variables_too_large(),
        }
    }

    /// The daemon's refusal of `rows`, if it was the check's.
    fn from_refusal(e: &RpcError, rows: &[(String, String)]) -> Option<Self> {
        if e.code != ErrorCode::InvalidParams {
            return None;
        }
        let reason = e.args.get("reason")?;
        if reason == "tooLarge" {
            return Some(Self::TooLarge);
        }
        let row: usize = e.args.get("row")?.parse().ok()?;
        let name = rows.get(row)?.0.trim().to_string();
        Some(match reason.as_str() {
            "name" if name.is_empty() => Self::NameRequired(row),
            "name" => Self::NameInvalid(row, name),
            "duplicate" => Self::Duplicate(row, name),
            "tooLong" => Self::TooLong(row, name),
            _ => return None,
        })
    }
}

#[derive(Default)]
pub struct UserVariables {
    pub rows: Vec<VariableRow>,
    /// What the server held when last read; None until a read lands, and
    /// after one failed.
    pub kept: Option<Vec<(String, String)>>,
    pub load_failed: bool,
    /// A save or a read is out: the rows are locked.
    pub busy: bool,
    /// The last save's outcome is not known; the rows were read again.
    pub unknown: bool,
    pub problem: Option<VariableProblem>,
    /// The server refused the last save: the rows stay as typed.
    pub save_failed: bool,
    /// Moves on with each read: an older answer is dropped.
    round: u64,
}

impl ProfilePane {
    fn variable_row(
        name: &str,
        value: &str,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> VariableRow {
        // No visible labels: each field's name is its placeholder while it
        // is empty.
        let l10n = cx.l10n().clone();
        let name_input = forms::input(l10n.desktop_user_variable_name(), false, window, cx);
        name_input.update(cx, |s, cx| s.set_value(name.to_string(), window, cx));
        let value_input = cx.new(|cx| {
            TextareaState::new(window, cx)
                .auto_grow(1, 6)
                .placeholder(l10n.desktop_user_variable_value())
        });
        value_input.update(cx, |s, cx| s.set_value(value.to_string(), window, cx));
        VariableRow {
            name: name_input,
            value: value_input,
        }
    }

    /// The rows as typed (names and values untrimmed: the daemon checks
    /// them as the web does).
    pub fn typed_variables(&self, cx: &App) -> Vec<(String, String)> {
        self.variables
            .rows
            .iter()
            .map(|r| {
                (
                    forms::raw(&r.name, cx),
                    r.value.read(cx).value().to_string(),
                )
            })
            .collect()
    }

    /// Add Variable: an empty row, its name focused.
    pub fn add_variable(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        if self.variables.busy || self.variables.kept.is_none() {
            return;
        }
        let row = Self::variable_row("", "", window, cx);
        row.name.update(cx, |s, cx| s.focus(window, cx));
        self.variables.rows.push(row);
        self.variables.problem = None;
        cx.notify();
    }

    pub fn remove_variable(&mut self, index: usize, cx: &mut Context<Self>) {
        if self.variables.busy || index >= self.variables.rows.len() {
            return;
        }
        self.variables.rows.remove(index);
        self.variables.problem = None;
        cx.notify();
    }

    /// Reads the variables the server holds (`profile.variables`), and shows
    /// them in place of the rows. The rows stay locked until it lands.
    pub fn refresh_variables(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        let v = &mut self.variables;
        v.round += 1;
        v.busy = true;
        let round = v.round;
        let call = self.rpc(cx).call::<methods::ProfileVariables>(&NoParams);
        cx.notify();
        cx.spawn_in(
            window,
            async move |this: WeakEntity<Self>, cx: &mut AsyncWindowContext| {
                let result = call.await;
                let _ = this.update_in(cx, |s, window, cx| {
                    if s.variables.round != round {
                        return;
                    }
                    s.variables.busy = false;
                    match result {
                        Ok(read) => {
                            let kept: Vec<(String, String)> = read
                                .variables
                                .into_iter()
                                .map(|v| (v.name, v.value))
                                .collect();
                            s.variables.rows = (kept.iter())
                                .map(|(name, value)| Self::variable_row(name, value, window, cx))
                                .collect();
                            s.variables.kept = Some(kept);
                            s.variables.load_failed = false;
                            s.show_asked_variables(window, cx);
                        }
                        Err(e) => {
                            log::warn!("profile.variables: {}", e.code.as_str());
                            s.variables.kept = None;
                            s.variables.load_failed = true;
                        }
                    }
                    cx.notify();
                });
            },
        )
        .detach();
    }

    /// Those of a save pressed on a page that is gone since, or before it was known that
    /// the same person is back, in place of what the server has. Nothing typed goes.
    pub(super) fn show_asked_variables(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        let typed = self.typed_variables(cx);
        if self.variables.busy || self.variables.kept.as_ref() != Some(&typed) {
            return;
        }
        let store = self.stores.profile.read(cx);
        let Some(asked) = store.rows(cx).cloned() else {
            return;
        };
        self.variables.save_failed = store.rows_refused(cx);
        self.variables.rows = (asked.iter())
            .map(|(name, value)| Self::variable_row(name, value, window, cx))
            .collect();
        cx.notify();
    }

    /// Try Again after a failed read: the failure stays shown until it
    /// lands.
    pub fn retry_variables(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        if !self.variables.busy {
            self.refresh_variables(window, cx);
        }
    }

    /// Save Profile with the rows: when they differ from what the server
    /// holds, they are saved first, for the account in charge; a row at
    /// fault stops the save, nothing sent. Then the details, as the web
    /// saves both (unless the account changed meanwhile); without `details` none
    /// of them were changed, and the rows are all there is to save.
    pub(super) fn save_with_variables(
        &mut self,
        details: Option<(ProfileEdit, Details)>,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        let typed = self.typed_variables(cx);
        let changed = !self.variables.busy
            && self
                .variables
                .kept
                .as_ref()
                .is_some_and(|kept| *kept != typed);
        let account_id = self.stores.accounts.read(cx).in_charge_id();
        let (true, Some(account_id)) = (changed, account_id) else {
            self.details_note = None;
            if !self.variables.busy && self.variables.kept.as_ref() == Some(&typed) {
                self.stores.profile.update(cx, |p, _| p.let_go_rows());
                self.variables.save_failed = false;
            }
            if let Some(details) = details {
                self.send_details(details, None, cx);
            }
            cx.notify();
            return;
        };
        let call = self
            .rpc(cx)
            .call::<methods::ProfileVariablesUpdate>(&UserVariablesEdit {
                account_id,
                variables: typed
                    .iter()
                    .map(|(name, value)| UserVariableDto {
                        name: name.clone(),
                        value: value.clone(),
                    })
                    .collect(),
                // The daemon sends nothing when the rows save this same set.
                saved: self.variables.kept.as_ref().map(|kept| {
                    kept.iter()
                        .map(|(name, value)| UserVariableDto {
                            name: name.clone(),
                            value: value.clone(),
                        })
                        .collect()
                }),
            });
        let alone = details.is_none();
        let (go, after) = futures::channel::oneshot::channel();
        self.details_note = None;
        if let Some(details) = details {
            self.send_details(details, Some(after), cx);
        }
        let store = self.stores.profile.clone();
        let asked = store.update(cx, |s, cx| s.ask_rows(typed.clone(), cx));
        let v = &mut self.variables;
        v.busy = true;
        v.problem = None;
        v.save_failed = false;
        v.unknown = false;
        cx.notify();
        // The sequence (rows, then the details, each for this account) runs
        // whether or not the pane is still there when an answer comes: a
        // Save pressed is finished, as the details alone always were. The
        // pane, while it exists, only shows what came of it.
        cx.spawn_in(
            window,
            async move |this: WeakEntity<Self>, cx: &mut AsyncWindowContext| {
                let result = call.await;
                let problem = result
                    .as_ref()
                    .err()
                    .and_then(|e| VariableProblem::from_refusal(e, &typed));
                let unknown = result
                    .as_ref()
                    .err()
                    .is_some_and(super::account_security::AccountSecurityPane::outcome_unknown);
                // A row at fault, or another account in charge (or the
                // session ended): the details are not saved.
                let stop = problem.is_some()
                    || result
                        .as_ref()
                        .err()
                        .is_some_and(|e| e.code == ErrorCode::SessionExpired);
                let shown = this.update_in(cx, |s, window, cx| {
                    let refused = result.is_err() && !unknown;
                    let away = s.stores.profile.update(cx, |p, cx| {
                        match result.as_ref().err() {
                            Some(e) if refused && p.away => p.rows_answered(asked, Some(e), cx),
                            _ => p.rows_shown(asked, refused),
                        }
                        p.away
                    });
                    if let Some(problem) = problem {
                        s.variables.busy = false;
                        s.show_variable_problem(problem, !away, window, cx);
                        return;
                    }
                    match &result {
                        Ok(_) => s.refresh_variables(window, cx),
                        Err(_) if unknown => {
                            s.variables.unknown = true;
                            s.refresh_variables(window, cx);
                        }
                        Err(e) => {
                            log::warn!("profile.variables.update: {}", e.code.as_str());
                            s.variables.busy = false;
                            s.variables.save_failed = true;
                        }
                    }
                    if alone && result.is_ok() {
                        s.details_note = Some(ProfileNote::Saved);
                    }
                    cx.notify();
                });
                if shown.is_err() {
                    let error = result.as_ref().err();
                    store.update(cx, |p, cx| p.rows_answered(asked, error, cx));
                }
                let _ = go.send(!stop);
            },
        )
        .detach();
    }

    /// Whether the not-known notice shows: only while the rows are what was
    /// read back after that save ("This shows what the server has now.").
    pub fn shows_outcome_unknown(&self, cx: &App) -> bool {
        let v = &self.variables;
        v.unknown && !v.busy && v.kept.as_ref() == Some(&self.typed_variables(cx))
    }

    /// The first edit after a not-known save's read-back ends its notice.
    pub(super) fn settle_outcome_notice(&mut self, cx: &App) {
        let v = &self.variables;
        if v.unknown && !v.busy && !v.load_failed && !self.shows_outcome_unknown(cx) {
            self.variables.unknown = false;
        }
    }

    fn show_variable_problem(
        &mut self,
        problem: VariableProblem,
        focuses: bool,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        let row = problem.row().filter(|_| focuses);
        if let Some(row) = row.and_then(|i| self.variables.rows.get(i)) {
            match problem {
                VariableProblem::TooLong(..) => {
                    let value = row.value.clone();
                    value.update(cx, |s, cx| s.focus(window, cx));
                }
                _ => forms::focus_invalid(&row.name.clone(), window, cx),
            }
        }
        self.variables.problem = Some(problem);
        cx.notify();
    }

    /// The variables under the details, above Save Profile.
    pub(super) fn variables_block(
        &self,
        l10n: &L10n,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> AnyElement {
        let v = &self.variables;
        let view = cx.entity().downgrade();
        let t = cx.conduit().clone();
        let block = div()
            .id("profile-variables")
            .px(px(12.))
            .py(px(8.))
            .flex()
            .flex_col()
            .gap(px(8.));
        // A read that failed shows nothing as current, with Try Again.
        if v.load_failed {
            let text = if v.unknown {
                l10n.desktop_account_change_unverified()
            } else {
                l10n.desktop_action_failed()
            };
            return block
                .child(setting_row(l10n.desktop_user_variables(), None, div(), cx).px_0())
                .child(
                    div()
                        .flex()
                        .items_center()
                        .gap(px(12.))
                        .child(div().flex_1().child(forms::form_note(text, false, cx)))
                        .child(
                            Button::new("profile-variables-retry", l10n.desktop_try_again())
                                .disabled(v.busy)
                                .on_click(Rc::new(
                                    move |_: &ClickEvent, window: &mut Window, cx: &mut App| {
                                        let _ =
                                            view.update(cx, |p, cx| p.retry_variables(window, cx));
                                    },
                                )),
                        ),
                )
                .into_any_element();
        }
        let locked = v.busy || v.kept.is_none();
        let add = Button::new("profile-variables-add", l10n.desktop_add_user_variable())
            .icon(IconName::Plus)
            .disabled(locked)
            .on_click(Rc::new({
                let view = view.clone();
                move |_: &ClickEvent, window: &mut Window, cx: &mut App| {
                    let _ = view.update(cx, |p, cx| p.add_variable(window, cx));
                }
            }));
        let help = l10n.desktop_user_variables_help("{{user.variables.key_name}}");
        let mut block = block
            .child(setting_row(l10n.desktop_user_variables(), Some(help.into()), add, cx).px_0());
        // A save whose outcome is not known: nothing is shown as current
        // until the read after it lands.
        if v.unknown && v.busy {
            return block.into_any_element();
        }
        if self.shows_outcome_unknown(cx) {
            block = block.child(forms::form_note(
                l10n.desktop_account_change_outcome_unknown(),
                false,
                cx,
            ));
        }
        if v.kept.is_some() && v.rows.is_empty() {
            block = block.child(
                div()
                    .text_size(px(t.metrics.small))
                    .text_color(t.roles.text_subtle)
                    .child(SharedString::from(l10n.desktop_user_variables_empty())),
            );
        }
        let h = t.metrics.control_height + 2.;
        let name_label = SharedString::from(l10n.desktop_user_variable_name());
        let value_label = SharedString::from(l10n.desktop_user_variable_value());
        let remove_label = SharedString::from(l10n.desktop_remove_user_variable());
        block = block.children(v.rows.iter().enumerate().map(|(i, row)| {
            let view = view.clone();
            div()
                .flex()
                .items_start()
                .gap(px(6.))
                .child(
                    field_frame(false, h, cx)
                        .relative()
                        .flex_none()
                        .w(px(forms::LABEL_COLUMN + 24.))
                        .when(row.name.read(cx).value().is_empty(), |d| {
                            d.child(
                                div()
                                    .absolute()
                                    .top_0()
                                    .bottom_0()
                                    .left(px(10.))
                                    .right(px(10.))
                                    .flex()
                                    .items_center()
                                    .overflow_hidden()
                                    .text_size(px(t.metrics.control))
                                    .text_color(t.roles.text_faint)
                                    .child(div().truncate().child(name_label.clone())),
                            )
                        })
                        .child(
                            div().flex_1().min_w_0().child(
                                bare_input(&row.name, name_label.clone(), t.metrics.control)
                                    .disabled(locked),
                            ),
                        ),
                )
                .child(
                    div().flex_1().min_w_0().child(
                        Textarea::new(&row.value)
                            .aria_label(value_label.clone())
                            .disabled(locked),
                    ),
                )
                .child(
                    div().h(px(h)).flex().items_center().child(
                        IconButton::new(
                            ElementId::NamedInteger("remove-user-variable".into(), i as u64),
                            IconName::X,
                            remove_label.clone(),
                        )
                        .size(24., 14.)
                        .disabled(locked)
                        .on_click(Rc::new(
                            move |_: &ClickEvent, _: &mut Window, cx: &mut App| {
                                let _ = view.update(cx, |p, cx| p.remove_variable(i, cx));
                            },
                        )),
                    ),
                )
                .into_any_element()
        }));
        if let Some(problem) = &v.problem {
            block = block.child(forms::form_error(
                "profile-variables-problem",
                problem.text(l10n),
                cx,
            ));
        }
        if v.save_failed {
            block = block.child(forms::form_note(l10n.desktop_action_failed(), false, cx));
        }
        let _ = window;
        block.into_any_element()
    }
}

#[cfg(test)]
mod tests {
    use std::sync::{Arc, Mutex};

    use gpui_kit::{TestAppContext, VisualTestContext};
    use serde_json::{Value, json};

    use super::*;
    use crate::stores::Stores;
    use crate::stores::accounts::tests::{account, list};
    use crate::stores::rpc::fake::FakeDaemon;

    type Kept = Arc<Mutex<Vec<(String, String)>>>;

    fn rows(rows: &[(&str, &str)]) -> Vec<(String, String)> {
        rows.iter()
            .map(|(n, v)| (n.to_string(), v.to_string()))
            .collect()
    }

    /// A daemon whose server keeps the variables it was last sent, as the
    /// web's server does: rows with neither a name nor a value left out,
    /// names trimmed.
    fn daemon(kept: &[(&str, &str)]) -> (FakeDaemon, Kept) {
        let daemon = FakeDaemon::new();
        let server: Kept = Arc::new(Mutex::new(rows(kept)));
        let profile = json!({"id": "u1", "name": "Avery", "email": "avery@example.com"});
        daemon.on::<methods::ProfileGet>({
            let profile = profile.clone();
            move |_| Ok(profile.clone())
        });
        daemon.on::<methods::ProfileUpdate>(move |_| Ok(profile.clone()));
        daemon.on::<methods::ProfileVariables>({
            let server = server.clone();
            move |_| {
                let variables: Vec<Value> = server
                    .lock()
                    .unwrap()
                    .iter()
                    .map(|(name, value)| json!({"name": name, "value": value}))
                    .collect();
                Ok(json!({ "variables": variables }))
            }
        });
        daemon.on::<methods::ProfileVariablesUpdate>({
            let server = server.clone();
            move |params| {
                let sent: UserVariablesEdit = serde_json::from_value(params.clone()).unwrap();
                *server.lock().unwrap() = sent
                    .variables
                    .into_iter()
                    .filter(|v| !(v.name.trim().is_empty() && v.value.is_empty()))
                    .map(|v| (v.name.trim().to_string(), v.value))
                    .collect();
                Ok(json!({"ok": true}))
            }
        });
        (daemon, server)
    }

    fn pane<'a>(
        daemon: &FakeDaemon,
        cx: &'a mut TestAppContext,
    ) -> (Entity<ProfilePane>, &'a mut VisualTestContext) {
        let scratch = crate::temp_dir_kept_for_test();
        let stores = cx.update(|cx| {
            crate::views::test_globals(cx);
            Stores::for_test(daemon.rpc(), &scratch, cx)
        });
        stores.accounts.update(cx, |a, cx| {
            a.adopt(list(vec![account("a", "Avery", true, true)]), cx)
        });
        let (view, vcx) =
            cx.add_window_view(move |window, cx| ProfilePane::new(stores, window, cx));
        vcx.run_until_parked();
        (view, vcx)
    }

    fn set_row(
        view: &Entity<ProfilePane>,
        i: usize,
        name: &str,
        value: &str,
        vcx: &mut VisualTestContext,
    ) {
        view.update_in(vcx, |p, window, cx| {
            let row = &p.variables.rows[i];
            row.name
                .update(cx, |s, cx| s.set_value(name.to_string(), window, cx));
            row.value
                .update(cx, |s, cx| s.set_value(value.to_string(), window, cx));
        });
    }

    fn set_name(view: &Entity<ProfilePane>, name: &str, vcx: &mut VisualTestContext) {
        view.update_in(vcx, |p, window, cx| {
            p.name
                .update(cx, |i, cx| i.set_value(name.to_string(), window, cx))
        });
    }

    fn sent_rows(daemon: &FakeDaemon) -> Vec<Vec<(String, String)>> {
        daemon
            .calls::<methods::ProfileVariablesUpdate>()
            .into_iter()
            .map(|p| {
                let edit: UserVariablesEdit = serde_json::from_value(p).unwrap();
                assert_eq!(edit.account_id, "a", "saved for another account");
                edit.variables
                    .into_iter()
                    .map(|v| (v.name, v.value))
                    .collect()
            })
            .collect()
    }

    /// Save Profile sends the rows (several lines kept) for the account in
    /// charge, before the details, and only when they changed; the rows are
    /// locked until they are read back from the server.
    #[gpui_kit::test]
    fn rows_are_saved_with_the_details_and_read_back(cx: &mut TestAppContext) {
        let (daemon, _server) =
            daemon(&[("team_name", "Lighthouse"), ("tone", "Brief.\nNo emoji.")]);
        let (view, vcx) = pane(&daemon, cx);
        view.read_with(vcx, |p, cx| {
            assert_eq!(
                p.typed_variables(cx),
                rows(&[("team_name", "Lighthouse"), ("tone", "Brief.\nNo emoji.")]),
            );
        });

        // Unchanged rows are not sent: the details alone.
        set_name(&view, "Avery Q", vcx);
        view.update_in(vcx, |p, window, cx| p.save(window, cx));
        vcx.run_until_parked();
        assert!(sent_rows(&daemon).is_empty());
        assert_eq!(daemon.calls::<methods::ProfileUpdate>().len(), 1);

        set_name(&view, "Avery Q", vcx);
        set_row(&view, 0, "team_name", "Harbour", vcx);
        view.update_in(vcx, |p, window, cx| p.add_variable(window, cx));
        set_row(&view, 2, " city ", "Oslo", vcx);
        view.update_in(vcx, |p, window, cx| p.add_variable(window, cx));
        let read_back = daemon.hold::<methods::ProfileVariables>();
        view.update_in(vcx, |p, window, cx| p.save(window, cx));
        vcx.run_until_parked();
        assert_eq!(
            sent_rows(&daemon),
            vec![rows(&[
                ("team_name", "Harbour"),
                ("tone", "Brief.\nNo emoji."),
                (" city ", "Oslo"),
                ("", ""),
            ])]
        );
        let edit: UserVariablesEdit =
            serde_json::from_value(daemon.calls::<methods::ProfileVariablesUpdate>()[0].clone())
                .unwrap();
        let saved: Vec<(String, String)> = edit
            .saved
            .expect("the rows last read went with the save")
            .into_iter()
            .map(|v| (v.name, v.value))
            .collect();
        assert_eq!(
            saved,
            rows(&[("team_name", "Lighthouse"), ("tone", "Brief.\nNo emoji.")])
        );
        for details in daemon.calls::<methods::ProfileUpdate>() {
            assert_eq!(details["accountId"], "a", "the details named no account");
        }
        let log = daemon.log();
        let update = log.iter().rposition(|m| *m == "profile.variables.update");
        let details = log.iter().rposition(|m| *m == "profile.update");
        assert!(update < details, "the details went first: {log:?}");
        view.update_in(vcx, |p, window, cx| {
            assert!(p.variables.busy, "the rows were free before the read-back");
            p.add_variable(window, cx);
            assert_eq!(p.variables.rows.len(), 4, "a row was added while locked");
        });

        read_back.release();
        vcx.run_until_parked();
        // Rows alone: no details go with them, and it is said to be saved.
        let details = daemon.calls::<methods::ProfileUpdate>().len();
        set_row(&view, 0, "team_name", "Harbour", vcx);
        set_row(&view, 1, "tone", "Brief.", vcx);
        view.update_in(vcx, |p, window, cx| p.save(window, cx));
        vcx.run_until_parked();
        assert_eq!(sent_rows(&daemon).len(), 2);
        assert_eq!(daemon.calls::<methods::ProfileUpdate>().len(), details);
        view.read_with(vcx, |p, cx| {
            assert!(!p.busy);
            assert_eq!(p.details_note, Some(ProfileNote::Saved));
            assert!(!p.variables.busy);
            assert_eq!(
                p.typed_variables(cx),
                rows(&[
                    ("team_name", "Harbour"),
                    ("tone", "Brief."),
                    ("city", "Oslo"),
                ]),
                "the rows are not what the server holds"
            );
        });
    }

    /// Save sends the details on screen when it was pressed; words typed
    /// while the rows and then the details are out stay, in the details and
    /// in the rows.
    #[gpui_kit::test]
    fn typing_while_a_save_is_out_is_kept(cx: &mut TestAppContext) {
        let (daemon, _server) = daemon(&[("team_name", "Lighthouse")]);
        let (view, vcx) = pane(&daemon, cx);
        set_name(&view, "Avery Q", vcx);
        set_row(&view, 0, "team_name", "Harbour", vcx);
        let rows_out = daemon.hold::<methods::ProfileVariablesUpdate>();
        let details_out = daemon.hold::<methods::ProfileUpdate>();
        view.update_in(vcx, |p, window, cx| p.save(window, cx));
        vcx.run_until_parked();
        set_name(&view, "Avery R", vcx);
        rows_out.release();
        vcx.run_until_parked();
        let sent = daemon.calls::<methods::ProfileUpdate>();
        assert_eq!(sent.len(), 1);
        assert_eq!(sent[0]["name"], "Avery Q", "Save sent later typing");
        // The rows were read back; typed into while the details are out.
        set_row(&view, 0, "team_name", "Harbour later", vcx);
        details_out.release();
        vcx.run_until_parked();
        view.read_with(vcx, |p, cx| {
            assert_eq!(
                p.name.read(cx).value(),
                "Avery R",
                "the details' answer replaced the typing"
            );
            assert_eq!(
                p.typed_variables(cx),
                rows(&[("team_name", "Harbour later")]),
                "the details' answer replaced the rows"
            );
            assert!(!p.busy && !p.variables.busy);
        });
    }

    /// Settings closed while the rows were out: the details are still sent,
    /// for the same account; refused by then (another account in charge), they
    /// are not.
    #[gpui_kit::test]
    fn a_save_finishes_after_settings_closes(cx: &mut TestAppContext) {
        for refused in [false, true] {
            let (daemon, _server) = daemon(&[("team_name", "Lighthouse")]);
            if refused {
                daemon.once::<methods::ProfileVariablesUpdate>(Err(RpcError::new(
                    ErrorCode::SessionExpired,
                )));
            }
            let (view, vcx) = pane(&daemon, cx);
            set_name(&view, "Avery Q", vcx);
            set_row(&view, 0, "team_name", "Harbour", vcx);
            let rows_out = daemon.hold::<methods::ProfileVariablesUpdate>();
            view.update_in(vcx, |p, window, cx| p.save(window, cx));
            vcx.run_until_parked();
            drop(view);
            vcx.update(|window, _| window.remove_window());
            vcx.run_until_parked();
            rows_out.release();
            vcx.run_until_parked();
            let details = daemon.calls::<methods::ProfileUpdate>();
            if refused {
                assert!(details.is_empty(), "details saved for another account");
            } else {
                assert_eq!(details.len(), 1, "a Save pressed was never finished");
                assert_eq!(details[0]["accountId"], "a");
            }
        }
    }

    /// The daemon's check refuses a row: it is named, and nothing else is
    /// sent (the details neither, as on the web).
    #[gpui_kit::test]
    fn a_row_at_fault_stops_the_save(cx: &mut TestAppContext) {
        let (daemon, _server) = daemon(&[]);
        let mut refused = RpcError::new(ErrorCode::InvalidParams);
        refused.args.insert("reason".into(), "duplicate".into());
        refused.args.insert("row".into(), "1".into());
        daemon.once::<methods::ProfileVariablesUpdate>(Err(refused));
        let (view, vcx) = pane(&daemon, cx);
        for _ in 0..2 {
            view.update_in(vcx, |p, window, cx| p.add_variable(window, cx));
        }
        set_row(&view, 0, "team", "one", vcx);
        set_row(&view, 1, "team", "two", vcx);
        set_name(&view, "Avery Q", vcx);
        view.update_in(vcx, |p, window, cx| p.save(window, cx));
        vcx.run_until_parked();
        view.read_with(vcx, |p, _| {
            assert_eq!(
                p.variables.problem,
                Some(VariableProblem::Duplicate(1, "team".into()))
            );
            assert!(!p.busy && !p.variables.busy);
        });
        assert!(daemon.calls::<methods::ProfileUpdate>().is_empty());
    }

    /// A save whose outcome is not known is said so, the rows read back; a
    /// read that fails then shows nothing as current, with Try Again. The
    /// details are still saved, as the web saves both.
    #[gpui_kit::test]
    fn a_save_not_known_is_read_back(cx: &mut TestAppContext) {
        let (daemon, _server) = daemon(&[("team", "one")]);
        let mut lost = RpcError::new(ErrorCode::ConnectionFailed);
        lost.args.insert("reason".into(), "outcomeUnknown".into());
        daemon.once::<methods::ProfileVariablesUpdate>(Err(lost));
        let (view, vcx) = pane(&daemon, cx);
        daemon.once::<methods::ProfileVariables>(Err(RpcError::new(ErrorCode::ServerError)));
        set_row(&view, 0, "team", "two", vcx);
        set_name(&view, "Avery Q", vcx);
        view.update_in(vcx, |p, window, cx| p.save(window, cx));
        vcx.run_until_parked();
        view.read_with(vcx, |p, _| {
            assert!(p.variables.unknown && p.variables.load_failed);
            assert!(p.variables.kept.is_none(), "a row is shown as current");
        });
        assert_eq!(daemon.calls::<methods::ProfileUpdate>().len(), 1);

        view.update_in(vcx, |p, window, cx| p.retry_variables(window, cx));
        vcx.run_until_parked();
        view.read_with(vcx, |p, cx| {
            assert!(!p.variables.load_failed);
            assert!(
                p.shows_outcome_unknown(cx),
                "the not-known note went with the read"
            );
            assert_eq!(p.typed_variables(cx), rows(&[("team", "one")]));
        });
        // Edited, the rows are no longer what the server has: the note goes.
        set_row(&view, 0, "team", "three", vcx);
        view.read_with(vcx, |p, cx| {
            assert!(
                !p.shows_outcome_unknown(cx),
                "the note says edited rows are what the server has"
            );
        });
        assert_eq!(sent_rows(&daemon).len(), 1, "the save was sent again");
    }

    /// Another account took charge while the rows were out: the details are
    /// not saved for it.
    #[gpui_kit::test]
    fn the_details_wait_for_the_rows_account(cx: &mut TestAppContext) {
        let (daemon, _server) = daemon(&[]);
        daemon
            .once::<methods::ProfileVariablesUpdate>(Err(RpcError::new(ErrorCode::SessionExpired)));
        let (view, vcx) = pane(&daemon, cx);
        view.update_in(vcx, |p, window, cx| p.add_variable(window, cx));
        set_row(&view, 0, "team", "one", vcx);
        set_name(&view, "Avery Q", vcx);
        view.update_in(vcx, |p, window, cx| p.save(window, cx));
        vcx.run_until_parked();
        assert!(daemon.calls::<methods::ProfileUpdate>().is_empty());
        view.read_with(vcx, |p, _| assert!(!p.busy && p.variables.save_failed));
    }

    /// Rows that could not be read are never saved over what the server
    /// holds; Try Again reads them.
    #[gpui_kit::test]
    fn a_failed_read_offers_try_again_and_saves_no_rows(cx: &mut TestAppContext) {
        let (daemon, _server) = daemon(&[("team", "one")]);
        daemon.once::<methods::ProfileVariables>(Err(RpcError::new(ErrorCode::ServerError)));
        let (view, vcx) = pane(&daemon, cx);
        set_name(&view, "Avery Q", vcx);
        view.update_in(vcx, |p, window, cx| {
            assert!(p.variables.load_failed && !p.variables.unknown);
            p.add_variable(window, cx);
            assert!(p.variables.rows.is_empty());
            p.save(window, cx);
        });
        vcx.run_until_parked();
        assert!(sent_rows(&daemon).is_empty());
        assert_eq!(daemon.calls::<methods::ProfileUpdate>().len(), 1);
        view.update_in(vcx, |p, window, cx| p.retry_variables(window, cx));
        vcx.run_until_parked();
        view.read_with(vcx, |p, cx| {
            assert_eq!(p.typed_variables(cx), rows(&[("team", "one")]));
        });
    }
}
