//! Checkpoints: a Hermes chat's working-directory checkpoints, as Hermes
//! Desktop's `/rollback` lists them (`hermes.rollback.list`), newest first.
//!
//! * **The list:** each checkpoint's time, its short hash and why Hermes
//!   took it. Choosing one shows what changed since (`hermes.rollback.diff`):
//!   the files, then the diff itself, as much as the gateway sends.
//! * **Restore…:** puts those files back on the gateway's machine
//!   (`hermes.rollback.restore`). It asks first, naming the files; files
//!   edited by hand since are kept, as Hermes keeps them. When the newest
//!   turn made the changes, Hermes takes it off the chat too.
//! * A gateway that takes no checkpoints, or none yet, says so.
//!
//! Opened from the open chat's More menu, the Chat menu and `/rollback`.

use std::rc::Rc;

use chrono::Local;
use conduit_components::ActiveConduitTheme as _;
use conduit_components::announce::Says as _;
use conduit_components::theme::{mono_font, with_alpha};
use conduit_components::views::kit::{Button, heading};
use conduit_protocol::{
    HermesCheckpointDiffDto, HermesCheckpointList, HermesCheckpointRef, HermesCheckpointRestored,
    HermesCheckpointsQuery, NoticeLevel, methods,
};
use gpui_kit::prelude::*;
use gpui_kit::{
    AnyElement, App, AsyncApp, Context, ElementId, FocusHandle, FontWeight, Role, ScrollHandle,
    SharedString, Subscription, Task, WeakEntity, Window, div, px,
};

use crate::l10n::{ActiveL10n as _, L10n};
use crate::shell::sheet::{SheetSpec, present_sheet};
use crate::stores::Stores;
use crate::stores::hermes_admin::{Opened, follow::tell};
use crate::stores::rpc::Rpc;
use crate::views::chat::error_words::{refusal_text, with_server_words};
use crate::views::dates;
use crate::views::forms;
use crate::views::sheet::{self, SheetBody};

const WIDTH: f32 = 560.;

/// The most of a diff shown: the gateway sends at most 4,000 characters.
const DIFF_LINES: usize = 120;

/// Opens Checkpoints for Hermes chat `chat_id`.
pub fn open(chat_id: String, window: &mut Window, cx: &mut App) {
    let Some(stores) = cx.try_global::<crate::AppState>().map(|s| s.stores.clone()) else {
        return;
    };
    let _ = sheet::open(window, WIDTH, cx, move |window, cx| {
        CheckpointsSheet::new(stores, chat_id, window, cx)
    });
}

pub struct CheckpointsSheet {
    stores: Stores,
    rpc: Rpc,
    chat_id: String,
    /// The Hermes connection the sheet was opened for: every request names
    /// it, and the daemon refuses them once another is in use, so a restore
    /// never reaches another connection's machine.
    opened: Opened,
    /// The list's, for the arrow keys.
    focus: FocusHandle,
    /// The list's: the chosen row is kept in view.
    pub scroll: ScrollHandle,
    pub list: Option<HermesCheckpointList>,
    pub failed: bool,
    /// The checkpoint chosen, by hash.
    pub chosen: Option<String>,
    /// What changed since the chosen checkpoint, once read.
    pub diff: Option<HermesCheckpointDiffDto>,
    pub diff_failed: bool,
    pub restoring: bool,
    /// Bumped by each choice: a diff answered for an earlier one is dropped.
    diff_round: u64,
    _load: Option<Task<()>>,
    _diff: Option<Task<()>>,
    /// Until the sheet has a connection: the connections list it waits for.
    _connection: Option<Subscription>,
}

/// A checkpoint's hash as Hermes shows it: its first eight characters.
pub fn short_hash(hash: &str) -> &str {
    hash.get(..8).unwrap_or(hash)
}

/// What a restore the daemon refused comes to, in words: that it may have
/// been made, when Hermes did not answer (`reason: outcomeUnknown`), and
/// whether the chat was read again since (`refreshed`); else that it could
/// not be made, with what Hermes said.
pub fn restore_failed_words(error: &conduit_protocol::RpcError, l: &L10n) -> String {
    if error.args.get("reason").map(String::as_str) == Some("outcomeUnknown") {
        return if error.args.get("refreshed").map(String::as_str) == Some("true") {
            l.desktop_hermes_checkpoint_restore_unknown()
        } else {
            l.desktop_hermes_checkpoint_restore_unknown_not_refreshed()
        };
    }
    refusal_text(l.desktop_hermes_checkpoint_restore_failed(), error, l)
}

/// The diff as the sheet shows it, its first [`DIFF_LINES`] lines, and how
/// many lines it leaves out.
pub fn shown_diff(diff: &str) -> (String, usize) {
    let lines: Vec<&str> = diff.lines().collect();
    let left_out = lines.len().saturating_sub(DIFF_LINES);
    (
        lines
            .into_iter()
            .take(DIFF_LINES)
            .collect::<Vec<_>>()
            .join("\n"),
        left_out,
    )
}

/// What a restore came to, in words: the notice it leaves, and whether it
/// failed.
pub fn restore_words(result: &HermesCheckpointRestored, hash: &str, l: &L10n) -> (String, bool) {
    if !result.success {
        let failed = l.desktop_hermes_checkpoint_restore_failed();
        let said = with_server_words(failed, Some("Hermes"), result.error.as_deref(), l);
        return (said, true);
    }
    // Restored on the gateway; the chat could not be read again.
    let mut lines = vec![if result.refreshed {
        l.desktop_hermes_checkpoint_restored(short_hash(hash))
    } else {
        l.desktop_hermes_checkpoint_restored_not_refreshed(short_hash(hash))
    }];
    if result.history_removed > 0 {
        lines.push(l.desktop_hermes_checkpoint_rewound(result.history_removed));
    }
    if !result.skipped_user_edits.is_empty() {
        lines.push(l.desktop_hermes_checkpoint_kept_edits(&result.skipped_user_edits.join(", ")));
    }

    (lines.join(" "), false)
}

impl CheckpointsSheet {
    fn new(stores: Stores, chat_id: String, window: &mut Window, cx: &mut Context<Self>) -> Self {
        let rpc = stores.connection.read(cx).rpc();
        let opened = stores.hermes_admin.read(cx).opened();
        // Opened before the connections list answered: bound to the
        // connection it names when it does, and never rebound after.
        let watch = opened.connection.is_none().then(|| {
            if stores.hermes_admin.read(cx).connections.is_none() {
                stores
                    .hermes_admin
                    .update(cx, |a, cx| a.refresh_connections(cx));
            }
            cx.observe(&stores.hermes_admin, |s: &mut Self, admin, cx| {
                if s.opened.connection.is_some() {
                    return;
                }
                let opened = admin.read(cx).opened();
                if opened.connection.is_some() {
                    s.opened = opened;
                    // What was read without one no longer counts: it is read
                    // again for the connection, and if that read fails the
                    // sheet says so.
                    s.list = None;
                    s.failed = false;
                    s.chosen = None;
                    s.diff = None;
                    s._diff = None;
                    s.load(cx);
                }
            })
        });
        let focus = cx.focus_handle();
        window.focus(&focus, cx);
        let mut sheet = Self {
            stores,
            rpc,
            chat_id,
            opened,
            focus,
            scroll: ScrollHandle::new(),
            list: None,
            failed: false,
            chosen: None,
            diff: None,
            diff_failed: false,
            restoring: false,
            diff_round: 0,
            _load: None,
            _diff: None,
            _connection: watch,
        };
        sheet.load(cx);
        sheet
    }

    fn load(&mut self, cx: &mut Context<Self>) {
        let call = self
            .rpc
            .call::<methods::HermesRollbackList>(&HermesCheckpointsQuery {
                chat_id: self.chat_id.clone(),
                connection: self.opened.connection.clone(),
            });
        self._load = Some(cx.spawn(async move |this, cx| {
            let result = call.await;
            let _ = this.update(cx, |s, cx| {
                match result {
                    Ok(list) => {
                        // The newest is chosen first, as Hermes numbers it 1.
                        let first = list.checkpoints.first().map(|c| c.hash.clone());
                        s.list = Some(list);
                        s.failed = false;
                        if let Some(hash) = first.filter(|_| s.chosen.is_none()) {
                            s.choose(hash, cx);
                        }
                    }
                    Err(e) => {
                        log::warn!("hermes.rollback.list: {e}");
                        s.failed = s.list.is_none();
                    }
                }
                cx.notify();
            });
        }));
    }

    /// Chooses checkpoint `hash` and reads what changed since.
    pub fn choose(&mut self, hash: String, cx: &mut Context<Self>) {
        if self.chosen.as_deref() == Some(hash.as_str()) && self.diff.is_some() {
            return;
        }
        self.diff_round += 1;
        let round = self.diff_round;
        self.chosen = Some(hash.clone());
        self.diff = None;
        self.diff_failed = false;
        let call = self
            .rpc
            .call::<methods::HermesRollbackDiff>(&HermesCheckpointRef {
                chat_id: self.chat_id.clone(),
                hash,
                connection: self.opened.connection.clone(),
            });
        self._diff = Some(cx.spawn(async move |this, cx| {
            let result = call.await;
            let _ = this.update(cx, |s, cx| {
                if s.diff_round != round {
                    return;
                }
                match result {
                    Ok(diff) => s.diff = Some(diff),
                    Err(e) => {
                        log::warn!("hermes.rollback.diff: {e}");
                        s.diff_failed = true;
                    }
                }
                cx.notify();
            });
        }));
        cx.notify();
    }

    /// What Restore… would put back: the chosen checkpoint and its files,
    /// once its changes are read and there are some.
    pub fn restorable(&self) -> Option<(String, Vec<String>)> {
        let hash = self.chosen.clone()?;
        let files = self.diff.as_ref()?.files.clone();
        (!files.is_empty() && !self.restoring && self.opened.connection.is_some())
            .then_some((hash, files))
    }

    /// The arrow keys: the checkpoint `delta` rows on, kept in the list.
    pub fn step(&mut self, delta: isize, cx: &mut Context<Self>) {
        let Some(list) = &self.list else {
            return;
        };
        let count = list.checkpoints.len();
        if count == 0 {
            return;
        }
        let at = self
            .chosen
            .as_ref()
            .and_then(|h| list.checkpoints.iter().position(|c| &c.hash == h))
            .unwrap_or(0) as isize;
        let next = at.saturating_add(delta).clamp(0, count as isize - 1) as usize;
        let hash = list.checkpoints[next].hash.clone();
        self.scroll.scroll_to_item(next);
        self.choose(hash, cx);
    }

    /// Restore…: asks first, naming the files that go back, then restores
    /// on the gateway's machine and says how it went.
    pub fn restore(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        let Some((hash, files)) = self.restorable() else {
            return;
        };
        let l = cx.l10n().clone();
        let spec = SheetSpec::new(
            l.desktop_hermes_checkpoint_restore_title(),
            l.desktop_hermes_checkpoint_restore_message(&files.join(", ")),
            l.desktop_hermes_checkpoint_restore_confirm(),
            l.cancel(),
        )
        .destructive();
        let ask = present_sheet(window, spec, cx);
        let call = HermesCheckpointRef {
            chat_id: self.chat_id.clone(),
            hash: hash.clone(),
            connection: self.opened.connection.clone(),
        };
        let rpc = self.rpc.clone();
        let (stores, opened) = (self.stores.clone(), self.opened.clone());
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            if !ask.await {
                return;
            }
            let restoring = this.update(cx, |s, cx| {
                // Another checkpoint chosen meanwhile: not the one asked
                // about.
                if s.restoring || s.chosen.as_deref() != Some(hash.as_str()) {
                    return false;
                }
                s.restoring = true;
                cx.notify();
                true
            });
            if !restoring.unwrap_or(false) {
                return;
            }
            let result = rpc.call::<methods::HermesRollbackRestore>(&call).await;
            cx.update(|cx| {
                let l = cx.l10n().clone();
                let (text, failed) = match &result {
                    Ok(done) => restore_words(done, &hash, &l),
                    Err(e) => {
                        log::warn!("hermes.rollback.restore: {e}");
                        (restore_failed_words(e, &l), true)
                    }
                };
                let level = if failed {
                    NoticeLevel::Warning
                } else {
                    NoticeLevel::Info
                };
                tell(&stores, &opened, level, text, cx);
                let _ = this.update(cx, |s, cx| {
                    s.restoring = false;
                    if failed {
                        cx.notify();
                    } else if sheet::current::<Self>(cx) == Some(cx.entity()) {
                        // Closed meanwhile, and another sheet down now:
                        // that one stays.
                        sheet::dismiss(cx);
                    }
                });
            });
        })
        .detach();
    }
}

/// One checkpoint's row: when, its short hash, and why it was taken.
fn checkpoint_row(
    hash: &str,
    taken: Option<String>,
    message: &str,
    chosen: bool,
    view: WeakEntity<CheckpointsSheet>,
    cx: &App,
) -> AnyElement {
    let t = cx.conduit();
    let (r, m) = (t.roles, t.metrics);
    let short = short_hash(hash).to_string();
    let label = [
        taken.clone().unwrap_or_default(),
        short.clone(),
        message.to_string(),
    ]
    .into_iter()
    .filter(|part| !part.is_empty())
    .collect::<Vec<_>>()
    .join(", ");
    let hash = hash.to_string();
    div()
        .id(ElementId::Name(format!("hermes-checkpoint-{short}").into()))
        .role(Role::ListItem)
        .aria_label(SharedString::from(label))
        .aria_selected(chosen)
        .when(chosen, |d| d.aria_active_descendant())
        .px(px(12.))
        .py(px(8.))
        .flex()
        .items_center()
        .gap(px(10.))
        .cursor_pointer()
        .when(chosen, |d| d.bg(r.selected))
        .when(!chosen, |d| d.hover(|s| s.bg(r.hover)))
        .on_click(move |_, _, cx| {
            let hash = hash.clone();
            let _ = view.update(cx, |v, cx| v.choose(hash, cx));
        })
        .child(
            div()
                .flex_none()
                .text_size(px(m.small))
                .font_family(mono_font())
                .text_color(r.text_subtle)
                .child(SharedString::from(short)),
        )
        .child(
            div()
                .flex_1()
                .min_w_0()
                .truncate()
                .text_size(px(m.control))
                .text_color(r.text)
                .child(SharedString::from(message.to_string())),
        )
        .when_some(taken, |d, taken| {
            d.child(
                div()
                    .flex_none()
                    .text_size(px(m.small))
                    .text_color(r.text_subtle)
                    .child(SharedString::from(taken)),
            )
        })
        .into_any_element()
}

/// A line of the sheet in the quiet tone: a state, not a list.
fn note(id: &'static str, text: String, cx: &App) -> AnyElement {
    let t = cx.conduit();
    div()
        .id(id)
        .role(Role::Status)
        .py(px(6.))
        .text_size(px(t.metrics.control))
        .text_color(t.roles.text_subtle)
        .says(SharedString::from(text))
        .into_any_element()
}

impl SheetBody for CheckpointsSheet {
    fn cancel(&mut self, _: &mut Window, cx: &mut Context<Self>) {
        sheet::dismiss(cx);
    }

    fn label(&self, cx: &App) -> SharedString {
        cx.l10n().desktop_hermes_checkpoints().into()
    }

    fn footer(&mut self, _: &mut Window, cx: &mut Context<Self>) -> Option<AnyElement> {
        let l10n = cx.l10n().clone();
        let view = cx.entity().downgrade();
        let restorable = self.restorable().is_some();
        Some(
            forms::form_buttons(vec![
                Button::new(
                    "hermes-checkpoint-restore",
                    l10n.desktop_hermes_checkpoint_restore(),
                )
                .disabled(!restorable)
                .on_click(Rc::new(move |_, window, cx| {
                    let _ = view.update(cx, |v, cx| v.restore(window, cx));
                }))
                .into_any_element(),
                Button::new("hermes-checkpoints-done", l10n.desktop_done())
                    .primary()
                    .on_click(Rc::new(|_, _, cx| sheet::dismiss(cx)))
                    .into_any_element(),
            ])
            .into_any_element(),
        )
    }
}

impl Render for CheckpointsSheet {
    fn render(&mut self, _: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        let t = cx.conduit().clone();
        let (r, m) = (t.roles, t.metrics);
        let l = cx.l10n().clone();
        let view = cx.entity().downgrade();
        let now = Local::now();
        let mut body: Vec<AnyElement> = vec![];
        match &self.list {
            None => body.push(note(
                "hermes-checkpoints-state",
                if self.failed {
                    l.desktop_hermes_checkpoints_failed()
                } else {
                    l.desktop_loading()
                },
                cx,
            )),
            Some(list) if !list.enabled => body.push(note(
                "hermes-checkpoints-state",
                l.desktop_hermes_checkpoints_off(),
                cx,
            )),
            Some(list) if list.checkpoints.is_empty() => body.push(note(
                "hermes-checkpoints-state",
                l.desktop_hermes_checkpoints_empty(),
                cx,
            )),
            Some(list) => {
                let rows: Vec<AnyElement> = list
                    .checkpoints
                    .iter()
                    .map(|c| {
                        checkpoint_row(
                            &c.hash,
                            c.taken_at_ms.map(|ms| dates::stamp(ms, &now, &l).0),
                            &c.message,
                            self.chosen.as_deref() == Some(c.hash.as_str()),
                            view.clone(),
                            cx,
                        )
                    })
                    .collect();
                let keys = view.clone();
                body.push(
                    div()
                        .id("hermes-checkpoints-list")
                        .role(Role::List)
                        .aria_label(SharedString::from(l.desktop_hermes_checkpoints()))
                        .track_focus(&self.focus)
                        .on_key_down(move |e: &gpui_kit::KeyDownEvent, _, cx| {
                            let delta = match e.keystroke.key.as_str() {
                                "up" => -1,
                                "down" => 1,
                                "home" => isize::MIN,
                                "end" => isize::MAX,
                                _ => return,
                            };
                            cx.stop_propagation();
                            let _ = keys.update(cx, |s, cx| s.step(delta, cx));
                        })
                        .max_h(px(220.))
                        .track_scroll(&self.scroll)
                        .overflow_y_scroll()
                        .rounded(t.card_radius())
                        .border_1()
                        .border_color(r.border)
                        .bg(r.content)
                        .py(px(4.))
                        // One child per checkpoint, for the scroll handle.
                        .children(rows)
                        .into_any_element(),
                );
                // What changed since the chosen one.
                let changes: AnyElement = match (&self.diff, self.diff_failed) {
                    (_, true) => note(
                        "hermes-checkpoint-diff",
                        l.desktop_hermes_checkpoint_diff_failed(),
                        cx,
                    ),
                    (None, false) => note("hermes-checkpoint-diff", l.desktop_loading(), cx),
                    (Some(diff), false) if diff.files.is_empty() && diff.diff.is_empty() => note(
                        "hermes-checkpoint-diff",
                        l.desktop_hermes_checkpoint_no_changes(),
                        cx,
                    ),
                    (Some(diff), false) => {
                        let (text, left_out) = shown_diff(&diff.diff);
                        div()
                            .id("hermes-checkpoint-diff")
                            .flex()
                            .flex_col()
                            .gap(px(8.))
                            .child(
                                div()
                                    .text_size(px(m.control))
                                    .text_color(r.text)
                                    .child(SharedString::from(diff.files.join(", "))),
                            )
                            .when(!text.is_empty(), |d| {
                                d.child(
                                    div()
                                        .id("hermes-checkpoint-diff-text")
                                        .max_h(px(220.))
                                        .overflow_y_scroll()
                                        .p(px(10.))
                                        .rounded(px(6.))
                                        .bg(with_alpha(r.text, if t.dark { 0.08 } else { 0.04 }))
                                        .font_family(mono_font())
                                        .text_size(px(m.small))
                                        .text_color(r.text)
                                        .child(SharedString::from(text)),
                                )
                            })
                            // After the diff, as a screen reader reads it.
                            .when(left_out > 0, |d| {
                                d.child(
                                    div()
                                        .id("hermes-checkpoint-diff-more")
                                        .text_size(px(m.small))
                                        .text_color(r.text_subtle)
                                        .child(SharedString::from(
                                            l.desktop_hermes_checkpoint_diff_more(left_out as i64),
                                        )),
                                )
                            })
                            .into_any_element()
                    }
                };
                body.push(
                    div()
                        .flex()
                        .flex_col()
                        .gap(px(6.))
                        .child(heading(
                            "hermes-checkpoint-changes-title",
                            l.desktop_hermes_checkpoint_changes(),
                            2,
                            m.small,
                            FontWeight::SEMIBOLD,
                            r.text_subtle,
                        ))
                        .child(changes)
                        .into_any_element(),
                );
            }
        }
        div()
            .id("hermes-checkpoints-sheet")
            .flex()
            .flex_col()
            .gap(px(16.))
            .child(heading(
                "hermes-checkpoints-title",
                l.desktop_hermes_checkpoints(),
                1,
                m.control + 2.,
                FontWeight::BOLD,
                r.text,
            ))
            .children(body)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_restore_says_what_it_did() {
        let l = L10n::new("en");
        let (text, failed) = restore_words(
            &HermesCheckpointRestored {
                success: true,
                error: None,
                restored_files: vec!["notes.md".into()],
                skipped_user_edits: vec!["draft.txt".into()],
                history_removed: 2,
                refreshed: true,
            },
            "b2c3d4e5f6a7",
            &l,
        );
        assert!(!failed);
        assert_eq!(
            text,
            "Restored checkpoint b2c3d4e5. Took 2 messages off this chat. \
             Kept your own edits to draft.txt."
        );
        let (text, failed) = restore_words(
            &HermesCheckpointRestored {
                success: false,
                error: Some("checkpoint not found".into()),
                restored_files: vec![],
                skipped_user_edits: vec![],
                history_removed: 0,
                refreshed: true,
            },
            "ffff",
            &l,
        );
        assert!(failed);
        assert_eq!(
            text,
            "Couldn't restore the checkpoint.\nHermes says: \"checkpoint not found\""
        );
        // Restored, but the chat was not read again: it says so, and is no
        // failure of the restore.
        let (text, failed) = restore_words(
            &HermesCheckpointRestored {
                success: true,
                error: None,
                restored_files: vec![],
                skipped_user_edits: vec![],
                history_removed: 2,
                refreshed: false,
            },
            "b2c3d4e5f6a7",
            &l,
        );
        assert!(!failed);
        assert_eq!(
            text,
            "Restored checkpoint b2c3d4e5, but this chat couldn't be refreshed. Open it \
             again to see the restored conversation. Took 2 messages off this chat."
        );
    }

    /// A restore Hermes did not answer may have been made: it says so, and
    /// whether the chat was read again since. One it refused says it could
    /// not, with what Hermes said and never a text for developers.
    #[test]
    fn a_failed_restore_says_whether_it_may_have_been_made() {
        let l = L10n::new("en");
        let unknown = |refreshed: &str| {
            let mut e =
                conduit_protocol::RpcError::new(conduit_protocol::ErrorCode::ConnectionFailed);
            e.args.insert("reason".into(), "outcomeUnknown".into());
            e.args.insert("refreshed".into(), refreshed.into());
            e.debug_message = Some("Hermes gateway disconnected.".into());
            e
        };
        assert_eq!(
            restore_failed_words(&unknown("true"), &l),
            l.desktop_hermes_checkpoint_restore_unknown()
        );
        assert_eq!(
            restore_failed_words(&unknown("false"), &l),
            l.desktop_hermes_checkpoint_restore_unknown_not_refreshed()
        );
        let mut refused = conduit_protocol::RpcError::new(conduit_protocol::ErrorCode::Internal);
        refused.debug_message = Some("that chat is answering or changing".into());
        assert_eq!(
            restore_failed_words(&refused, &l),
            l.desktop_hermes_checkpoint_restore_failed()
        );
        refused.args.insert("name".into(), "Hermes".into());
        refused
            .args
            .insert("detail".into(), "checkpoint not found".into());
        assert_eq!(
            restore_failed_words(&refused, &l),
            "Couldn't restore the checkpoint.\nHermes says: \"checkpoint not found\""
        );
    }

    /// A diff past what the sheet shows says how many lines it left out:
    /// one, several, or none for a short diff.
    #[test]
    fn a_long_diff_says_how_many_lines_are_not_shown() {
        let diff = |lines: usize| {
            (0..lines)
                .map(|i| format!("+ line {i}"))
                .collect::<Vec<_>>()
                .join("\n")
        };
        let (shown, left_out) = shown_diff(&diff(DIFF_LINES + 1));
        assert_eq!(shown.lines().count(), DIFF_LINES);
        assert_eq!(left_out, 1);
        let (_, left_out) = shown_diff(&diff(DIFF_LINES + 12));
        assert_eq!(left_out, 12);
        assert_eq!(shown_diff(&diff(DIFF_LINES)).1, 0);
        assert_eq!(shown_diff(&diff(3)).1, 0);
    }

    /// The arrow keys choose the checkpoint above or below and read what
    /// it would change; past the ends they stay put. Each request names the
    /// connection the sheet was opened for.
    #[gpui_kit::test]
    fn the_arrow_keys_choose_a_checkpoint(cx: &mut gpui_kit::TestAppContext) {
        use crate::stores::rpc::fake::FakeDaemon;
        let daemon = FakeDaemon::new();
        let temp = crate::temp_dir_for_test();
        let scratch = temp.path().to_path_buf();
        let stores = cx.update(|cx| {
            crate::views::test_globals(cx);
            Stores::for_test(daemon.rpc(), &scratch, cx)
        });
        daemon.on::<methods::HermesRollbackList>(|_| {
            Ok(serde_json::json!({
                "enabled": true,
                "checkpoints": [
                    {"hash": "c3c3c3c3c3", "message": "newest"},
                    {"hash": "b2b2b2b2b2", "message": "middle"},
                    {"hash": "a1a1a1a1a1", "message": "oldest"},
                ],
            }))
        });
        daemon
            .on::<methods::HermesRollbackDiff>(|_| Ok(serde_json::json!({"files": ["notes.md"]})));
        let vcx = cx.add_empty_window();
        let sheet = vcx.update(|window, cx| {
            cx.new(|cx| CheckpointsSheet::new(stores.clone(), "local:hermes_s1".into(), window, cx))
        });
        vcx.run_until_parked();
        let chosen = |vcx: &mut gpui_kit::VisualTestContext| {
            sheet.read_with(vcx, |s, _| s.chosen.clone().unwrap_or_default())
        };
        assert_eq!(chosen(vcx), "c3c3c3c3c3");
        sheet.update(vcx, |s, cx| s.step(1, cx));
        sheet.update(vcx, |s, cx| s.step(1, cx));
        vcx.run_until_parked();
        assert_eq!(chosen(vcx), "a1a1a1a1a1");
        sheet.update(vcx, |s, cx| s.step(1, cx));
        assert_eq!(chosen(vcx), "a1a1a1a1a1");
        sheet.update(vcx, |s, cx| s.step(isize::MIN, cx));
        vcx.run_until_parked();
        assert_eq!(chosen(vcx), "c3c3c3c3c3");
        let asked = daemon.calls::<methods::HermesRollbackDiff>();
        assert_eq!(asked.last().unwrap()["hash"], "c3c3c3c3c3");
        assert!(
            daemon
                .calls::<methods::HermesRollbackList>()
                .iter()
                .all(|c| c.get("chatId").is_some()),
        );
    }

    /// Ordering: forty checkpoints, more than the list shows; End chooses
    /// the oldest. The chosen row, the one a restore would put back, is
    /// scrolled into view.
    #[gpui_kit::test]
    fn the_chosen_checkpoint_is_kept_in_view(cx: &mut gpui_kit::TestAppContext) {
        use crate::stores::rpc::fake::FakeDaemon;
        let daemon = FakeDaemon::new();
        let temp = crate::temp_dir_for_test();
        let scratch = temp.path().to_path_buf();
        let stores = cx.update(|cx| {
            crate::views::test_globals(cx);
            Stores::for_test(daemon.rpc(), &scratch, cx)
        });
        daemon.on::<methods::HermesRollbackList>(|_| {
            let rows: Vec<_> = (0..40)
                .map(|i| serde_json::json!({"hash": format!("{i:08x}aa"), "message": format!("step {i}")}))
                .collect();
            Ok(serde_json::json!({"enabled": true, "checkpoints": rows}))
        });
        daemon.on::<methods::HermesRollbackDiff>(|_| Ok(serde_json::json!({"files": []})));
        let (sheet, vcx) = cx.add_window_view(|window, cx| {
            CheckpointsSheet::new(stores.clone(), "local:hermes_s1".into(), window, cx)
        });
        vcx.run_until_parked();
        // Drawn once, as the list is before any key reaches it.
        vcx.update(|window, cx| window.draw(cx).clear(cx));
        sheet.update(vcx, |s, cx| s.step(isize::MAX, cx));
        vcx.run_until_parked();
        vcx.update(|window, cx| window.draw(cx).clear(cx));
        vcx.update(|window, cx| window.draw(cx).clear(cx));
        sheet.read_with(vcx, |s, _| {
            let list = s.scroll.bounds();
            let row = s
                .scroll
                .bounds_for_item(39)
                .expect("the oldest row is drawn");
            // Child bounds are laid out unscrolled; the offset moves them.
            let shift = s.scroll.offset().y;
            assert!(
                row.top() + shift >= list.top() && row.bottom() + shift <= list.bottom(),
                "the chosen row {row:?} (scrolled {shift:?}) is outside the list {list:?}"
            );
        });
    }

    /// A restore that ends after its sheet was closed and another opened
    /// leaves the other sheet down; one that ends with its own sheet down
    /// closes it.
    #[gpui_kit::test]
    fn a_finished_restore_closes_only_its_own_sheet(cx: &mut gpui_kit::TestAppContext) {
        use crate::stores::rpc::fake::FakeDaemon;
        let daemon = FakeDaemon::new();
        let temp = crate::temp_dir_for_test();
        let scratch = temp.path().to_path_buf();
        let stores = cx.update(|cx| {
            crate::views::test_globals(cx);
            cx.set_global(crate::shell::sheet::AutoAnswer(Some(true)));
            Stores::for_test(daemon.rpc(), &scratch, cx)
        });
        daemon.on::<methods::HermesRollbackList>(|_| {
            Ok(serde_json::json!({
                "enabled": true,
                "checkpoints": [{"hash": "b2c3d4e5f6a7", "message": "edit"}],
            }))
        });
        daemon
            .on::<methods::HermesRollbackDiff>(|_| Ok(serde_json::json!({"files": ["notes.md"]})));
        daemon.on::<methods::HermesRollbackRestore>(|_| {
            Ok(serde_json::json!({"success": true, "restoredFiles": ["notes.md"]}))
        });
        cx.update(|cx| {
            stores.hermes_admin.update(cx, |a, _| {
                a.connections = Some(
                    serde_json::from_value(
                        serde_json::json!({"enabled": true, "connection": "conn-a"}),
                    )
                    .unwrap(),
                );
            })
        });
        let open = |cx: &mut gpui_kit::TestAppContext| {
            let stores = stores.clone();
            let (sheet, vcx) = cx.add_window_view(move |window, cx| {
                CheckpointsSheet::new(stores, "local:hermes_s1".into(), window, cx)
            });
            vcx.run_until_parked();
            let handle = vcx.window_handle();
            (sheet, handle)
        };
        let (first, first_window) = open(cx);
        let (second, second_window) = open(cx);
        let down = |cx: &mut gpui_kit::TestAppContext| {
            cx.update(|cx| sheet::current::<CheckpointsSheet>(cx))
        };

        cx.update(|cx| sheet::adopt(second_window, second.clone().into_any(), cx));
        first_window
            .update(cx, |_, window, cx| {
                first.update(cx, |s, cx| s.restore(window, cx))
            })
            .unwrap();
        cx.run_until_parked();
        assert_eq!(daemon.calls::<methods::HermesRollbackRestore>().len(), 1);
        assert_eq!(down(cx), Some(second.clone()));

        second_window
            .update(cx, |_, window, cx| {
                second.update(cx, |s, cx| s.restore(window, cx))
            })
            .unwrap();
        cx.run_until_parked();
        assert_eq!(daemon.calls::<methods::HermesRollbackRestore>().len(), 2);
        assert_eq!(down(cx), None);
    }

    /// Ordering: the sheet opens before the connections list has answered.
    /// It asks for the list, is bound to the connection the list names when
    /// it answers (so Restore works), and a later list naming another
    /// connection does not rebind it.
    #[gpui_kit::test]
    fn a_sheet_opened_before_the_connections_list_binds_when_it_answers(
        cx: &mut gpui_kit::TestAppContext,
    ) {
        use crate::stores::rpc::fake::FakeDaemon;
        let daemon = FakeDaemon::new();
        let temp = crate::temp_dir_for_test();
        let scratch = temp.path().to_path_buf();
        let stores = cx.update(|cx| {
            crate::views::test_globals(cx);
            cx.set_global(crate::shell::sheet::AutoAnswer(Some(true)));
            Stores::for_test(daemon.rpc(), &scratch, cx)
        });
        daemon.on::<methods::HermesConnectionsList>(|_| {
            Ok(serde_json::json!({"enabled": true, "connection": "conn-a"}))
        });
        daemon.on::<methods::HermesRollbackList>(|_| {
            Ok(serde_json::json!({
                "enabled": true,
                "checkpoints": [{"hash": "b2c3d4e5f6a7", "message": "edit"}],
            }))
        });
        daemon
            .on::<methods::HermesRollbackDiff>(|_| Ok(serde_json::json!({"files": ["notes.md"]})));
        daemon.on::<methods::HermesRollbackRestore>(|_| {
            Ok(serde_json::json!({"success": true, "restoredFiles": ["notes.md"]}))
        });
        let (sheet, vcx) = cx.add_window_view(|window, cx| {
            CheckpointsSheet::new(stores.clone(), "local:hermes_s1".into(), window, cx)
        });
        vcx.run_until_parked();
        assert!(sheet.read_with(vcx, |s, _| s.restorable().is_some()));

        // Another list since: the sheet stays with the one it was bound to.
        stores.hermes_admin.update(vcx, |a, cx| {
            a.adopt_connections(
                serde_json::from_value(
                    serde_json::json!({"enabled": true, "connection": "conn-b"}),
                )
                .unwrap(),
                cx,
            )
        });
        vcx.run_until_parked();
        sheet.update_in(vcx, |s, window, cx| s.restore(window, cx));
        vcx.run_until_parked();
        let restored = daemon.calls::<methods::HermesRollbackRestore>();
        assert_eq!(restored.len(), 1);
        assert_eq!(restored[0]["connection"], "conn-a");

        // Bound after the list read without a connection came back, and the
        // read for the connection fails: the sheet says it couldn't load,
        // rather than keeping the first list and an endless diff.
        stores.hermes_admin.update(vcx, |a, _| a.connections = None);
        daemon.on::<methods::HermesRollbackList>(|p| {
            if p.get("connection").is_some_and(|c| c.is_string()) {
                return Err(conduit_protocol::RpcError::internal("down"));
            }
            Ok(serde_json::json!({
                "enabled": true,
                "checkpoints": [{"hash": "b2c3d4e5f6a7", "message": "edit"}],
            }))
        });
        let listing = daemon.hold::<methods::HermesConnectionsList>();
        let (late, vcx) = cx.add_window_view(|window, cx| {
            CheckpointsSheet::new(stores.clone(), "local:hermes_s1".into(), window, cx)
        });
        vcx.run_until_parked();
        assert!(late.read_with(vcx, |s, _| s.list.is_some()));
        drop(listing);
        vcx.run_until_parked();
        late.read_with(vcx, |s, _| {
            assert!(s.failed, "the failed read is not shown");
            assert!(s.list.is_none());
            assert!(s.restorable().is_none());
        });
    }

    /// What a restore came to is told under the connection it was made on alone.
    #[gpui_kit::test]
    fn a_restore_is_told_under_its_own_connection(cx: &mut gpui_kit::TestAppContext) {
        use crate::views::sheet::bench::{LEAVING, bench, wrongly_told};
        let mut wrong = vec![];
        for leaving in LEAVING {
            let (daemon, stores, vcx) = bench(cx);
            vcx.update(|_, cx| cx.set_global(crate::shell::sheet::AutoAnswer(Some(true))));
            daemon.on::<methods::HermesRollbackList>(|_| {
                Ok(serde_json::json!({
                    "enabled": true,
                    "checkpoints": [{"hash": "b2c3d4e5f6a7", "message": "edit"}],
                }))
            });
            daemon.on::<methods::HermesRollbackDiff>(|_| {
                Ok(serde_json::json!({"files": ["notes.md"]}))
            });
            wrong.extend(wrongly_told(&daemon, &stores, leaving, vcx, |vcx| {
                let sheet = vcx.update(|window, cx| {
                    let chat = "local:hermes_s1".to_string();
                    cx.new(|cx| CheckpointsSheet::new(stores.clone(), chat, window, cx))
                });
                vcx.run_until_parked();
                let answer = daemon.hold::<methods::HermesRollbackRestore>();
                sheet.update_in(vcx, |s, window, cx| s.restore(window, cx));
                vcx.run_until_parked();
                assert_eq!(daemon.calls::<methods::HermesRollbackRestore>().len(), 1);
                answer
            }));
        }
        assert!(wrong.is_empty(), "{}", wrong.join("\n"));
    }
}
