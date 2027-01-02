//! The messages queued behind the running answer, docked above the
//! composer as the phone's queue sheet lists them (`queue.*`).
//!
//! Each row shows a message's text and its files, with Edit, Remove and
//! Stop & Send (send it now, stopping the answer); the rest go out together
//! as one message when the answer ends. A row being sent cannot be changed.
//! Each file says whether it is still uploading or failed, and can be taken
//! out by itself. A message just removed leaves Undo in its place.
//! The card says when the queue waits for a file, or why a batch was not
//! sent, with Try Again.
//!
//! A Hermes chat's queue is the gateway's ([`hermes_queue_panel`]): the
//! same card lists the turns it runs next, each edited or removed there.

use std::rc::Rc;

use conduit_components::assets::{IconName, icon};
use conduit_components::theme::{ConduitTheme, with_alpha};
use conduit_components::views::kit::{Button, IconButton};
use conduit_components::views::primitives::spinner;
use conduit_protocol::{
    HermesQueuedTurnDto, QueueDraftReadiness, QueuePhase, QueueState, QueuedAttachmentStatus,
    QueuedDraftDto,
};
use gpui_kit::Focusable as _;
use gpui_kit::component::input::{Input, InputState};
use gpui_kit::prelude::*;
use gpui_kit::{
    AnyElement, App, ElementId, Entity, FontWeight, Role, SharedString, Window, div, px,
};

use crate::l10n::{ActiveL10n as _, L10n};
use crate::stores::chat::ChatStore;
use crate::stores::chat::queue_calls::{QueueRow, RemovedDraft, queue_rows};
use crate::stores::hermes_admin::Opened;
use crate::views::chat_pane::ChatPane;
use crate::views::chat_pane::send_refusal::queue_refusal_text;

/// A queued message being edited in place: its id and the field.
pub struct QueueEditing {
    pub draft_id: String,
    pub input: Entity<InputState>,
}

/// A queued message as it is drawn, and as it is edited: the core puts the names
/// picked in it back.
fn shown(draft: &QueuedDraftDto) -> &str {
    draft.shown_text.as_deref().unwrap_or(&draft.text)
}

/// What the card shows of a chat's queue.
pub struct QueueShown {
    pub queue: QueueState,
    /// Messages just removed that Undo can put back.
    pub removed: Vec<RemovedDraft>,
    /// Messages with a change on its way, which take no other meanwhile.
    pub busy: std::collections::HashSet<String>,
}

impl QueueShown {
    pub fn of(chat: &ChatStore) -> Self {
        Self {
            queue: chat.queue.clone(),
            removed: chat.queue_card.undo_offered(&chat.queue).cloned().collect(),
            busy: chat.queue_card.busy.clone(),
        }
    }

    /// The card's rows: the messages, each removed one where it stood.
    fn rows(&self) -> Vec<QueueRow<'_>> {
        queue_rows(&self.queue, &self.removed)
    }
}

/// What a row says, and its actions beside it; in a card too narrow for both,
/// under it.
fn words_and_actions(
    words: AnyElement,
    actions: Vec<AnyElement>,
    t: &ConduitTheme,
) -> [AnyElement; 2] {
    let words = div()
        .flex_1()
        .flex_basis(px(200.))
        .min_w_0()
        .flex()
        .items_center()
        .gap(px(8.))
        .child(icon(IconName::Clock, 13., t.roles.text_subtle))
        .child(words);
    let actions = div()
        .max_w_full()
        .ml_auto()
        .flex()
        .flex_wrap()
        .items_center()
        .justify_end()
        .gap(px(8.))
        .children(actions);
    [words.into_any_element(), actions.into_any_element()]
}

/// "Removed from queue", with Undo.
fn removed_row(
    draft: &QueuedDraftDto,
    (i, rows): (usize, usize),
    busy: bool,
    pane: gpui_kit::WeakEntity<ChatPane>,
    l10n: &L10n,
    t: &ConduitTheme,
) -> AnyElement {
    let id = draft.id.clone();
    let text = l10n.queued_draft_removed();
    div()
        .id(ElementId::NamedInteger("queue-removed".into(), i as u64))
        .role(Role::ListItem)
        .aria_label(SharedString::from(text.clone()))
        .aria_position_in_set(i + 1)
        .aria_size_of_set(rows)
        .min_h(px(t.metrics.row_height + 10.))
        .py(px(4.))
        .flex()
        .items_center()
        .gap(px(8.))
        .child(
            div()
                .flex_1()
                .min_w_0()
                .text_size(px(t.metrics.control))
                .text_color(t.roles.text_subtle)
                .child(SharedString::from(text)),
        )
        .child(
            Button::new(
                ElementId::NamedInteger("queue-undo".into(), i as u64),
                l10n.queued_draft_undo(),
            )
            .disabled(busy)
            .on_click(Rc::new(move |_, _, cx| {
                let _ = pane.update(cx, |p, cx| p.restore_queued(&id, cx));
            })),
        )
        .into_any_element()
}

/// What of a queued message is named without Remove File: its context, and the
/// files of one that waits for its chat to be made, which holds them as sent.
fn named_alone(draft: &QueuedDraftDto) -> impl Iterator<Item = &String> {
    let sent = draft.files.iter().filter(|_| draft.attachments.is_empty());
    let context = draft.context.iter().map(|c| &c.name);
    sent.map(|f| &f.name).chain(context)
}

/// A queued message's files, each with where its upload is and Remove File,
/// then its context, and what of them holds the message.
fn draft_files(
    draft: &QueuedDraftDto,
    row: usize,
    frozen: bool,
    pane: &gpui_kit::WeakEntity<ChatPane>,
    l10n: &L10n,
    t: &ConduitTheme,
    cx: &App,
) -> Option<AnyElement> {
    if draft.attachments.is_empty() && named_alone(draft).next().is_none() {
        return None;
    }
    let r = t.roles;
    let item = |mark: AnyElement, words: String, color| {
        div()
            .max_w_full()
            .flex()
            .items_center()
            .gap(px(4.))
            .text_color(color)
            .child(mark)
            .child(div().min_w_0().truncate().child(SharedString::from(words)))
    };
    let files = draft.attachments.iter().enumerate().map(|(n, file)| {
        let name = file.name.clone().unwrap_or_else(|| l10n.file_removed());
        let (mark, words, color) = match file.status {
            QueuedAttachmentStatus::Uploading => (
                spinner(
                    SharedString::from(format!("queue-file-uploading-{row}-{n}")),
                    11.,
                    r.text_subtle,
                    cx,
                ),
                format!("{name} · {}", l10n.native_chat_page_attachment_uploading()),
                r.text_subtle,
            ),
            QueuedAttachmentStatus::Failed => (
                icon(IconName::CircleAlert, 11., r.danger).into_any_element(),
                name.clone(),
                r.danger,
            ),
            _ => (
                icon(IconName::Paperclip, 11., r.text_subtle).into_any_element(),
                name.clone(),
                r.text_subtle,
            ),
        };
        let (pane, id, key) = (pane.clone(), draft.id.clone(), file.key.clone());
        item(mark, words, color).child(
            IconButton::new(
                SharedString::from(format!("queue-remove-file-{row}-{n}")),
                IconName::X,
                format!("{}: {name}", l10n.remove_file()),
            )
            .size(20., 11.)
            .tooltip(l10n.remove_file())
            .disabled(frozen)
            .on_click(Rc::new(move |_, _, cx| {
                let _ = pane.update(cx, |p, cx| p.remove_queued_file(&id, &key, cx));
            })),
        )
    });
    let named = named_alone(draft).map(|name| {
        let mark = icon(IconName::Paperclip, 11., r.text_subtle).into_any_element();
        item(mark, name.clone(), r.text_subtle)
    });
    let holds = match draft.readiness {
        QueueDraftReadiness::Uploading => Some((l10n.queued_draft_uploading(), r.text_subtle)),
        QueueDraftReadiness::Failed => Some((l10n.desktop_queued_file_failed(), r.danger)),
        _ => None,
    };
    Some(
        div()
            .flex()
            .flex_col()
            .gap(px(2.))
            .text_size(px(t.metrics.caption))
            .child(
                div()
                    .flex()
                    .flex_wrap()
                    .items_center()
                    .gap_x(px(10.))
                    .children(files)
                    .children(named),
            )
            .children(holds.map(|(text, color)| {
                div()
                    .id(ElementId::NamedInteger(
                        "queue-file-holds".into(),
                        row as u64,
                    ))
                    .role(Role::Status)
                    .aria_label(SharedString::from(text.clone()))
                    .text_color(color)
                    .child(SharedString::from(text))
            }))
            .into_any_element(),
    )
}

/// The queue card, or nothing while nothing is queued or can be put back.
pub fn queue_panel(
    card: &QueueShown,
    editing: Option<&QueueEditing>,
    pane: gpui_kit::WeakEntity<ChatPane>,
    t: &ConduitTheme,
    window: &mut Window,
    cx: &mut App,
) -> Option<AnyElement> {
    let queue = &card.queue;
    let shown_rows = card.rows();
    if shown_rows.is_empty() {
        return None;
    }
    let l10n = cx.l10n().clone();
    let r = t.roles;
    let m = t.metrics;
    let total = queue.drafts.len();
    let status = if total == 0 {
        None
    } else if queue.admission_failed {
        Some((queue_refusal_text(queue, &l10n), true))
    } else if queue.held {
        // The answer they waited for failed: they wait for Send. The error
        // is on the answer; this is only why they wait.
        Some((l10n.queued_drafts_held_after_failure(), false))
    } else if queue.phase == QueuePhase::Admitting {
        Some((l10n.queued_drafts_sending(), false))
    } else {
        None
    };
    let row_count = shown_rows.len();
    let rows: Vec<AnyElement> = shown_rows
        .into_iter()
        .enumerate()
        .map(|(i, row)| {
            let draft = match row {
                QueueRow::Queued(draft) => draft,
                QueueRow::Removed(draft) => {
                    let busy = card.busy.contains(&draft.id);
                    return removed_row(draft, (i, row_count), busy, pane.clone(), &l10n, t);
                }
            };
            let id = draft.id.clone();
            let frozen =
                draft.frozen || queue.phase != QueuePhase::Idle || card.busy.contains(&draft.id);
            // A message of files alone is named by them.
            let label = if draft.text.trim().is_empty() {
                let names: Vec<&str> = draft.files.iter().map(|f| f.name.as_str()).collect();
                names.join(", ")
            } else {
                shown(draft).to_string()
            };
            let edit_here = editing.filter(|e| e.draft_id == draft.id);
            let body: AnyElement = match edit_here {
                Some(e) => div()
                    .flex_1()
                    .min_w_0()
                    .child(
                        conduit_components::views::kit::field_frame(
                            e.input.read(cx).focus_handle(cx).is_focused(window),
                            m.control_height + 4.,
                            cx,
                        )
                        .child(
                            Input::new(&e.input)
                                .appearance(false)
                                .bordered(false)
                                .px_0()
                                .text_size(px(m.control))
                                .aria_label(SharedString::from(
                                    l10n.desktop_queued_message_field(),
                                )),
                        ),
                    )
                    .into_any_element(),
                None => div()
                    .flex_1()
                    .min_w_0()
                    .flex()
                    .flex_col()
                    .gap(px(2.))
                    .when(!draft.text.trim().is_empty(), |d| {
                        d.child(
                            div()
                                .line_clamp(2)
                                .text_ellipsis()
                                .text_size(px(m.control))
                                .text_color(r.text)
                                .child(SharedString::from(shown(draft).to_string())),
                        )
                    })
                    .children(draft_files(draft, i, frozen, &pane, &l10n, t, cx))
                    .into_any_element(),
            };
            let actions: Vec<AnyElement> = if edit_here.is_some() {
                let (save, cancel) = (pane.clone(), pane.clone());
                vec![
                    Button::new(
                        ElementId::NamedInteger("queue-cancel".into(), i as u64),
                        l10n.cancel(),
                    )
                    .on_click(Rc::new(move |_, window, cx| {
                        let _ = cancel.update(cx, |p, cx| p.cancel_queue_edit(window, cx));
                    }))
                    .into_any_element(),
                    Button::new(
                        ElementId::NamedInteger("queue-save".into(), i as u64),
                        l10n.save(),
                    )
                    .primary()
                    .on_click(Rc::new(move |_, window, cx| {
                        let _ = save.update(cx, |p, cx| p.save_queue_edit(window, cx));
                    }))
                    .into_any_element(),
                ]
            } else {
                let (edit, remove, now) = (pane.clone(), pane.clone(), pane.clone());
                let (edit_id, remove_id, now_id) = (id.clone(), id.clone(), id.clone());
                let text = shown(draft).to_string();
                vec![
                    // Named for its message: with several queued, each
                    // row's Edit says which it edits.
                    IconButton::new(
                        ElementId::NamedInteger("queue-edit".into(), i as u64),
                        IconName::Pencil,
                        l10n.desktop_edit_queued_message(&label),
                    )
                    .size(26., 13.)
                    .tooltip(l10n.edit())
                    .disabled(frozen)
                    .on_click(Rc::new(move |_, window, cx| {
                        let _ = edit.update(cx, |p, cx| p.edit_queued(&edit_id, &text, window, cx));
                    }))
                    .into_any_element(),
                    IconButton::new(
                        ElementId::NamedInteger("queue-remove".into(), i as u64),
                        IconName::Trash,
                        l10n.desktop_remove_from_queue(),
                    )
                    .size(26., 13.)
                    .tooltip(l10n.desktop_remove_from_queue())
                    .disabled(frozen)
                    .on_click(Rc::new(move |_, _, cx| {
                        let _ = remove.update(cx, |p, cx| p.remove_queued(&remove_id, cx));
                    }))
                    .into_any_element(),
                ]
                .into_iter()
                // Stop & Send only while there is an answer to stop (or a
                // refused Stop to ask again): held or refused, the card's own
                // Send or Try Again is the way.
                .chain(queue.send_now_offered.then(|| {
                    Button::new(
                        ElementId::NamedInteger("queue-send-now".into(), i as u64),
                        l10n.queued_draft_send_now(),
                    )
                    .disabled(frozen || draft.readiness != QueueDraftReadiness::Ready)
                    .on_click(Rc::new(move |_, window, cx| {
                        let _ = now.update(cx, |p, cx| p.send_queued_now(&now_id, window, cx));
                    }))
                    .into_any_element()
                }))
                .collect()
            };
            div()
                .id(ElementId::NamedInteger("queued-draft".into(), i as u64))
                .role(Role::ListItem)
                .aria_label(SharedString::from(label))
                .aria_position_in_set(i + 1)
                .aria_size_of_set(row_count)
                .min_h(px(m.row_height + 10.))
                .py(px(4.))
                .flex()
                .items_center()
                .flex_wrap()
                .gap(px(8.))
                .when(frozen, |d| d.opacity(0.6))
                .children(words_and_actions(body, actions, t))
                .into_any_element()
        })
        .collect();
    let retry = (total > 0 && (queue.admission_failed || queue.held)).then(|| {
        let pane = pane.clone();
        let label = if queue.admission_failed {
            l10n.desktop_try_again()
        } else {
            l10n.send()
        };
        Button::new("queue-retry", label)
            .on_click(Rc::new(move |_, window, cx| {
                let _ = pane.update(cx, |p, cx| p.retry_queue(window, cx));
            }))
            .into_any_element()
    });
    Some(
        div()
            .id("queued-drafts")
            .role(Role::List)
            .aria_label(SharedString::from(l10n.queued_drafts_count(total as i64)))
            // Why it waits, or what went wrong, heard with the count.
            .when_some(status.as_ref(), |d, (text, _)| {
                d.aria_description(SharedString::from(text.clone()))
            })
            .w_full()
            .mb(px(8.))
            .px(px(12.))
            .py(px(8.))
            .flex()
            .flex_col()
            .rounded(t.card_radius())
            .border_1()
            .border_color(r.border)
            .bg(conduit_components::views::kit::on_raised_fill(t))
            .when(total > 0, |d| {
                d.child(
                    div()
                        .flex()
                        .flex_col()
                        .gap(px(2.))
                        .pb(px(2.))
                        // The count and Send share the first line, so Send
                        // stays in view however narrow the card.
                        .child(
                            div()
                                .flex()
                                .items_center()
                                .gap(px(6.))
                                .child(
                                    div()
                                        .flex_1()
                                        .min_w_0()
                                        .truncate()
                                        .text_size(px(m.caption))
                                        .font_weight(FontWeight::SEMIBOLD)
                                        .text_color(r.text_subtle)
                                        .child(SharedString::from(
                                            l10n.queued_drafts_count(total as i64),
                                        )),
                                )
                                .children(retry.map(|b| div().flex_none().child(b))),
                        )
                        // The notice under it, wrapping to the card's width.
                        .when_some(status, |d, (text, danger)| {
                            d.child(
                                div()
                                    .id("queued-drafts-status")
                                    .role(Role::Status)
                                    .aria_label(SharedString::from(text.clone()))
                                    .w_full()
                                    .text_size(px(m.caption))
                                    .text_color(if danger { r.danger } else { r.text_subtle })
                                    .child(SharedString::from(text)),
                            )
                        }),
                )
                .child(div().h(px(1.)).bg(with_alpha(r.text, 0.06)))
            })
            .children(rows)
            .into_any_element(),
    )
}

/// An edit of a turn in a Hermes chat's queue: kept per chat while the pane
/// shows another, so what is typed is not lost.
pub struct HermesQueueEditing {
    pub turn_id: String,
    pub input: Entity<InputState>,
    /// The Hermes connection the queue was read on when the edit began.
    pub connection: Option<String>,
    /// The one in use then: what comes of a save is told under it alone.
    pub opened: Opened,
    /// The id the last save whose outcome was not known answered with: the
    /// next save goes under it, so the gateway makes the edit once.
    pub edit_id: Option<String>,
    /// The words sent under [`Self::edit_id`]: a later save of other words
    /// goes under a new id.
    pub edit_text: Option<String>,
    /// The words of a save that is with the gateway.
    pub saving: Option<String>,
}

/// A Hermes chat's queue card: the turns the gateway lists behind the
/// running one, in its order, each with Edit (when the gateway takes new
/// words for it) and Remove. A turn being edited that is no longer queued
/// (it started, or another client changed it) keeps its editor, saying so.
/// Nothing while nothing is queued or edited.
pub fn hermes_queue_panel(
    queue: &[HermesQueuedTurnDto],
    editing: Option<&HermesQueueEditing>,
    pane: gpui_kit::WeakEntity<ChatPane>,
    t: &ConduitTheme,
    window: &mut Window,
    cx: &mut App,
) -> Option<AnyElement> {
    let one_open = editing.is_some();
    let listed = |e: &&HermesQueueEditing| queue.iter().any(|q| q.id == e.turn_id);
    // Saved, it can stand in the list with its new words already: its editor is back
    // only if that fails. With the gateway out of reach the list doesn't have them.
    let stands_in = |e: &&HermesQueueEditing| {
        !listed(e)
            && (e.saving.as_ref()).is_some_and(|words| queue.iter().any(|q| q.text.trim() == words))
    };
    let editing = editing.filter(|e| !stands_in(e));
    let detached = editing.filter(|e| !listed(e));
    if queue.is_empty() && detached.is_none() {
        return None;
    }
    let l10n = cx.l10n().clone();
    let r = t.roles;
    let m = t.metrics;
    let total = queue.len() + usize::from(detached.is_some());
    let editor = |e: &HermesQueueEditing, window: &mut Window, cx: &mut App| -> AnyElement {
        div()
            .flex_1()
            .min_w_0()
            .child(
                conduit_components::views::kit::field_frame(
                    e.input.read(cx).focus_handle(cx).is_focused(window),
                    m.control_height + 4.,
                    cx,
                )
                .child(
                    Input::new(&e.input)
                        .appearance(false)
                        .bordered(false)
                        .px_0()
                        .text_size(px(m.control))
                        .aria_label(SharedString::from(l10n.desktop_queued_message_field())),
                ),
            )
            .into_any_element()
    };
    let edit_actions = |i: usize, saving: bool| -> Vec<AnyElement> {
        let (save, cancel) = (pane.clone(), pane.clone());
        vec![
            Button::new(
                ElementId::NamedInteger("hermes-queue-cancel".into(), i as u64),
                l10n.cancel(),
            )
            .disabled(saving)
            .on_click(Rc::new(move |_, window, cx| {
                let _ = cancel.update(cx, |p, cx| p.cancel_hermes_queue_edit(window, cx));
            }))
            .into_any_element(),
            Button::new(
                ElementId::NamedInteger("hermes-queue-save".into(), i as u64),
                l10n.save(),
            )
            .primary()
            .disabled(saving)
            .on_click(Rc::new(move |_, window, cx| {
                let _ = save.update(cx, |p, cx| p.save_hermes_queue_edit(window, cx));
            }))
            .into_any_element(),
        ]
    };
    let row = |i: usize, label: String, body: AnyElement, actions: Vec<AnyElement>| {
        div()
            .id(ElementId::NamedInteger(
                "hermes-queued-turn".into(),
                i as u64,
            ))
            .role(Role::ListItem)
            .aria_label(SharedString::from(label))
            .aria_position_in_set(i + 1)
            .aria_size_of_set(total)
            .min_h(px(m.row_height + 10.))
            .py(px(4.))
            .flex()
            .items_center()
            .flex_wrap()
            .gap(px(8.))
            .children(words_and_actions(body, actions, t))
            .into_any_element()
    };
    let mut rows: Vec<AnyElement> = queue
        .iter()
        .enumerate()
        .map(|(i, turn)| {
            let edit_here = editing.filter(|e| e.turn_id == turn.id);
            if let Some(e) = edit_here {
                return row(
                    i,
                    turn.text.clone(),
                    editor(e, window, cx),
                    edit_actions(i, e.saving.is_some()),
                );
            }
            let body = div()
                .flex_1()
                .min_w_0()
                .line_clamp(2)
                .text_ellipsis()
                .text_size(px(m.control))
                .text_color(r.text)
                .child(SharedString::from(turn.text.clone()))
                .into_any_element();
            let mut actions = vec![];
            if turn.editable {
                let edit = pane.clone();
                let (id, text) = (turn.id.clone(), turn.text.clone());
                actions.push(
                    IconButton::new(
                        ElementId::NamedInteger("hermes-queue-edit".into(), i as u64),
                        IconName::Pencil,
                        l10n.edit(),
                    )
                    .size(26., 13.)
                    .tooltip(l10n.edit())
                    // One edit at a time: another row's would set it aside.
                    .disabled(one_open)
                    .on_click(Rc::new(move |_, window, cx| {
                        let _ =
                            edit.update(cx, |p, cx| p.edit_hermes_queued(&id, &text, window, cx));
                    }))
                    .into_any_element(),
                );
            }
            let remove = pane.clone();
            let id = turn.id.clone();
            actions.push(
                IconButton::new(
                    ElementId::NamedInteger("hermes-queue-remove".into(), i as u64),
                    IconName::Trash,
                    l10n.desktop_remove_from_queue(),
                )
                .size(26., 13.)
                .tooltip(l10n.desktop_remove_from_queue())
                .on_click(Rc::new(move |_, _, cx| {
                    let _ = remove.update(cx, |p, cx| p.remove_hermes_queued(&id, cx));
                }))
                .into_any_element(),
            );
            row(i, turn.text.clone(), body, actions)
        })
        .collect();
    if let Some(e) = detached {
        let i = queue.len();
        let note = l10n.desktop_hermes_queue_no_longer_queued();
        let body = div()
            .flex_1()
            .min_w_0()
            .flex()
            .flex_col()
            .gap(px(2.))
            .child(editor(e, window, cx))
            .child(
                div()
                    .text_size(px(m.caption))
                    .text_color(r.text_subtle)
                    .child(SharedString::from(note.clone())),
            )
            .into_any_element();
        rows.push(row(i, note, body, edit_actions(i, e.saving.is_some())));
    }
    Some(
        div()
            .id("hermes-queued-turns")
            .debug_selector(|| "hermes-queued-turns".into())
            .role(Role::List)
            .aria_label(SharedString::from(
                l10n.queued_drafts_count(queue.len() as i64),
            ))
            .w_full()
            .mb(px(8.))
            .px(px(12.))
            .py(px(8.))
            .flex()
            .flex_col()
            .rounded(t.card_radius())
            .border_1()
            .border_color(r.border)
            .bg(conduit_components::views::kit::on_raised_fill(t))
            .child(
                div()
                    .pb(px(2.))
                    .text_size(px(m.caption))
                    .font_weight(FontWeight::SEMIBOLD)
                    .text_color(r.text_subtle)
                    .child(SharedString::from(
                        l10n.queued_drafts_count(queue.len() as i64),
                    )),
            )
            .child(div().h(px(1.)).bg(with_alpha(r.text, 0.06)))
            // However many are queued, the chat keeps its room: the rows
            // scroll within a few rows' height.
            .child(
                div()
                    .id("hermes-queued-rows")
                    .flex()
                    .flex_col()
                    .max_h(px((m.row_height + 18.) * 4.5))
                    .overflow_y_scroll()
                    .children(rows),
            )
            .into_any_element(),
    )
}

#[cfg(test)]
mod tests {
    use conduit_components::ActiveConduitTheme as _;
    use gpui_kit::{Context, TestAppContext, VisualTestContext, WeakEntity, size};

    use super::*;

    /// A node of the window's AccessKit tree: role, label and its bounds
    /// (left, right) in logical pixels.
    #[derive(Debug)]
    struct Node {
        role: String,
        label: String,
        /// It takes a click: a disabled button takes none.
        clicks: bool,
        x: Option<(f32, f32)>,
    }

    /// The nodes of GPUI's debug dump of the tree.
    fn parse(json: &str) -> Vec<Node> {
        let tree: serde_json::Value = serde_json::from_str(json).unwrap_or_default();
        let scale = tree
            .pointer("/frame/scale_factor")
            .and_then(serde_json::Value::as_f64)
            .unwrap_or(1.)
            .max(1.);
        let Some(nodes) = tree.get("nodes").and_then(|n| n.as_object()) else {
            return vec![];
        };
        nodes
            .values()
            .map(|node| {
                let text = |k: &str| {
                    node.pointer(&format!("/aria/{k}"))
                        .and_then(serde_json::Value::as_str)
                        .unwrap_or_default()
                        .trim()
                        .to_string()
                };
                let x = node.get("bounds").and_then(|b| b.as_array()).and_then(|b| {
                    let v: Vec<f64> = b.iter().filter_map(serde_json::Value::as_f64).collect();
                    (v.len() == 4).then(|| ((v[0] / scale) as f32, (v[2] / scale) as f32))
                });
                Node {
                    role: text("role"),
                    label: text("label"),
                    clicks: (node.pointer("/aria/on_action"))
                        .and_then(serde_json::Value::as_array)
                        .is_some_and(|actions| actions.iter().any(|a| a == "Click")),
                    x,
                }
            })
            .collect()
    }

    struct Card(QueueShown);

    impl Render for Card {
        fn render(&mut self, window: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
            let t = cx.conduit().clone();
            div()
                .size_full()
                .flex()
                .flex_col()
                .justify_end()
                .children(queue_panel(
                    &self.0,
                    None,
                    WeakEntity::new_invalid(),
                    &t,
                    window,
                    cx,
                ))
        }
    }

    /// A queue held after a failed answer, with `texts` queued.
    fn held(texts: &[&str]) -> QueueState {
        let drafts: Vec<serde_json::Value> = texts
            .iter()
            .enumerate()
            .map(|(i, t)| {
                serde_json::json!({
                    "id": format!("d{i}"), "text": t, "files": [], "context": [],
                    "frozen": false, "attachments": [], "readiness": "ready"
                })
            })
            .collect();
        serde_json::from_value(serde_json::json!({
            "chatId": "c1", "drafts": drafts, "phase": "idle", "admissionFailed": false,
            "held": true, "sendNowOffered": false, "offer": false, "answering": false,
            "stop": false, "firstInSession": false
        }))
        .expect("a held queue")
    }

    /// [`held`], each message with its words as its id.
    fn named(ids: &[&str]) -> QueueState {
        let mut queue = held(ids);
        for draft in &mut queue.drafts {
            draft.id = draft.text.clone();
        }
        queue
    }

    /// The card drawn alone in a window `width` wide, and its accessible nodes.
    fn nodes(cx: &mut TestAppContext, queue: QueueState, width: f32) -> Vec<Node> {
        let shown = QueueShown {
            queue,
            removed: vec![],
            busy: Default::default(),
        };
        nodes_of(cx, shown, width)
    }

    fn nodes_of(cx: &mut TestAppContext, shown: QueueShown, width: f32) -> Vec<Node> {
        cx.update(crate::views::test_globals);
        let (_, vcx) = cx.add_window_view(|_, _| Card(shown));
        accessible(vcx, width)
    }

    fn accessible(vcx: &mut VisualTestContext, width: f32) -> Vec<Node> {
        vcx.simulate_resize(size(px(width), px(480.)));
        vcx.update(|window, _| window.simulate_a11y_activation());
        let read = |vcx: &mut VisualTestContext| {
            vcx.update(|window, _| {
                window.refresh();
            });
            vcx.run_until_parked();
            vcx.update(|window, _| window.debug_a11y_tree_json())
        };
        read(vcx);
        read(vcx).map(|t| parse(&t)).unwrap_or_default()
    }

    struct HermesCard(Vec<HermesQueuedTurnDto>, HermesQueueEditing);

    impl Render for HermesCard {
        fn render(&mut self, window: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
            let (t, pane) = (cx.conduit().clone(), WeakEntity::new_invalid());
            div().size_full().children(hermes_queue_panel(
                &self.0,
                Some(&self.1),
                pane,
                &t,
                window,
                cx,
            ))
        }
    }

    /// A saved edit of a Hermes chat's queue stands in the list with its new words, not in
    /// its editor as well. That is there while the list has it as it was, or no longer and
    /// not with its new words either, and again once the save failed.
    #[gpui_kit::test]
    fn a_saved_hermes_edit_shows_once(cx: &mut TestAppContext) {
        cx.update(crate::views::test_globals);
        for (saving, listed, shows) in [
            (true, Some(("edit-1", "Evening ferry times")), false),
            (true, Some(("adm-2", "Ferry times")), true),
            (true, None, true),
            (false, Some(("edit-1", "Evening ferry times")), true),
        ] {
            let mut turns: Vec<HermesQueuedTurnDto> = serde_json::from_value(serde_json::json!([
                {"id": "adm-3", "text": "And the parking", "editable": true},
            ]))
            .unwrap();
            if let Some((id, text)) = listed {
                let turn = serde_json::json!({"id": id, "text": text});
                turns.insert(0, serde_json::from_value(turn).unwrap());
            }
            let (_, vcx) = cx.add_window_view(|window, cx| {
                HermesCard(
                    turns,
                    HermesQueueEditing {
                        turn_id: "adm-2".into(),
                        input: cx.new(|cx| InputState::new(window, cx)),
                        connection: None,
                        opened: Opened::default(),
                        edit_id: None,
                        edit_text: None,
                        saving: saving.then(|| "Evening ferry times".into()),
                    },
                )
            });
            let nodes = accessible(vcx, 720.);
            let l10n = vcx.update(|_, cx| cx.l10n().clone());
            let button =
                |label: &str| (nodes.iter()).find(|n| n.role == "Button" && n.label == label);
            let what = format!("saving: {saving}, listed: {listed:?}");
            assert_eq!(button(&l10n.save()).is_some(), shows, "{what}");
            let edit = button(&l10n.edit()).expect("Edit on the other message");
            assert!(!edit.clicks, "two edits at a time, {what}");
        }
    }

    /// VoiceOver hears why a held queue waits, not only how many wait.
    #[gpui_kit::test]
    fn a_held_queue_says_why_it_waits(cx: &mut TestAppContext) {
        let nodes = nodes(cx, held(&["And the glaze firing?"]), 720.);
        let why = cx.update(|cx| cx.l10n().queued_drafts_held_after_failure());
        assert!(
            nodes.iter().any(|n| n.label == why),
            "no node says {why:?}: {nodes:?}"
        );
    }

    /// Each queued message's Edit says which message it edits.
    #[gpui_kit::test]
    fn each_edit_names_its_message(cx: &mut TestAppContext) {
        let mut queue = held(&["And <@M:g|the glaze> firing?", "Which cone?"]);
        queue.drafts[0].shown_text = Some("And @the glaze firing?".into());
        let nodes = nodes(cx, queue, 720.);
        for text in ["And @the glaze firing?", "Which cone?"] {
            let name = cx.update(|cx| cx.l10n().desktop_edit_queued_message(text));
            assert!(
                nodes.iter().any(|n| n.role == "Button" && n.label == name),
                "no button named {name:?}: {nodes:?}"
            );
        }
    }

    /// In a narrow window the card's Send stays inside it, to be seen and
    /// clicked.
    #[gpui_kit::test]
    fn send_stays_in_a_narrow_window(cx: &mut TestAppContext) {
        let width = 380.;
        let nodes = nodes(cx, held(&["And the glaze firing?"]), width);
        let send = cx.update(|cx| cx.l10n().send());
        let (left, right) = nodes
            .iter()
            .find(|n| n.role == "Button" && n.label == send)
            .and_then(|n| n.x)
            .expect("Send has a node with bounds");
        assert!(
            left >= 0. && right <= width,
            "Send runs past the window: {left}..{right} in {width}"
        );
    }

    /// Each file says where its upload is and has its own Remove File, and the
    /// message says what holds it: until then it is not sent now.
    #[gpui_kit::test]
    fn files_say_their_state_and_hold_stop_and_send(cx: &mut TestAppContext) {
        let l10n = cx.update(|cx| {
            crate::views::test_globals(cx);
            cx.l10n().clone()
        });
        for (status, readiness, holds) in [
            ("ready", "ready", None),
            (
                "uploading",
                "uploading",
                Some(l10n.queued_draft_uploading()),
            ),
            ("failed", "failed", Some(l10n.desktop_queued_file_failed())),
        ] {
            let mut queue = held(&["Read these"]);
            queue.held = false;
            queue.send_now_offered = true;
            queue.drafts[0].attachments = serde_json::from_value(serde_json::json!([
                {"key": "k1", "name": "kiln-log.txt"},
                {"key": "k2", "name": "tides.pdf", "status": status},
            ]))
            .unwrap();
            queue.drafts[0].readiness =
                serde_json::from_value(serde_json::json!(readiness)).unwrap();
            let nodes = nodes(cx, queue, 720.);
            for name in ["kiln-log.txt", "tides.pdf"] {
                let remove = format!("{}: {name}", l10n.remove_file());
                assert!(
                    nodes
                        .iter()
                        .any(|n| n.role == "Button" && n.label == remove),
                    "no {remove:?}: {nodes:?}"
                );
            }
            for text in [
                l10n.queued_draft_uploading(),
                l10n.desktop_queued_file_failed(),
            ] {
                assert_eq!(
                    nodes.iter().any(|n| n.label == text),
                    holds.as_ref() == Some(&text),
                    "{status}: {text:?}"
                );
            }
            let now = nodes
                .iter()
                .find(|n| n.label == l10n.queued_draft_send_now())
                .expect("Stop & Send");
            assert_eq!(now.clicks, holds.is_none(), "{status}");
        }
    }

    /// The files of a message that waits for its chat to be made are named, with
    /// nothing to take them out by; once queued there, each has its own.
    #[gpui_kit::test]
    fn files_waiting_for_their_chat_are_named_without_a_cross(cx: &mut TestAppContext) {
        let l10n = cx.update(|cx| {
            crate::views::test_globals(cx);
            cx.l10n().clone()
        });
        for in_its_chat in [false, true] {
            let mut queue = held(&["Read these"]);
            let draft = &mut queue.drafts[0];
            draft.files =
                serde_json::from_value(serde_json::json!([{"id": "f1", "name": "tides.pdf"}]))
                    .unwrap();
            if in_its_chat {
                draft.attachments =
                    serde_json::from_value(serde_json::json!([{"key": "k1", "name": "tides.pdf"}]))
                        .unwrap();
            }
            let alone: Vec<_> = named_alone(draft).cloned().collect();
            let want: &[&str] = if in_its_chat { &[] } else { &["tides.pdf"] };
            assert_eq!(alone, want);
            let remove = format!("{}: tides.pdf", l10n.remove_file());
            let nodes = nodes(cx, queue, 720.);
            assert_eq!(nodes.iter().any(|n| n.label == remove), in_its_chat);
        }
    }

    /// Whichever were removed, sent or put back since, a removed message stands
    /// beside the neighbours it had.
    #[test]
    fn messages_removed_one_after_another_stand_where_they_stood() {
        for (removed, left, rows) in [
            (&["A", "B"][..], &["C"][..], &["A", "B", "C"][..]),
            (&["B", "A"], &["C"], &["A", "B", "C"]),
            (&["B", "C", "A"], &[], &["A", "B", "C"]),
            // The first was sent, or is back.
            (&["B"], &["C"], &["B", "C"]),
            (&["C"], &["B", "D"], &["B", "C", "D"]),
            (&["B"], &["A", "C"], &["A", "B", "C"]),
        ] {
            let card = QueueShown {
                queue: named(left),
                removed: (removed.iter())
                    .map(|name| {
                        RemovedDraft::for_test(
                            named(&[*name]).drafts.remove(0),
                            &["A", "B", "C", "D"],
                        )
                    })
                    .collect(),
                busy: Default::default(),
            };
            let shown: Vec<&str> = (card.rows().iter())
                .map(|row| row.draft().id.as_str())
                .collect();
            assert_eq!(shown, rows, "removed: {removed:?}, left: {left:?}");
        }
    }

    /// A removed message leaves Undo where it stood, also the last one: the
    /// card stays for it, and says no count of messages.
    #[gpui_kit::test]
    fn a_removed_message_leaves_undo_in_its_place(cx: &mut TestAppContext) {
        let l10n = cx.update(|cx| {
            crate::views::test_globals(cx);
            cx.l10n().clone()
        });
        for others in [&["And the glaze firing?", "Which cone?"][..], &[]] {
            let shown = QueueShown {
                queue: held(others),
                removed: vec![RemovedDraft::for_test(
                    named(&["hot"]).drafts.remove(0),
                    &["d0", "hot", "d1"],
                )],
                busy: Default::default(),
            };
            let rows: Vec<String> = shown
                .rows()
                .iter()
                .map(|row| match row {
                    QueueRow::Queued(draft) => draft.text.clone(),
                    QueueRow::Removed(_) => "undo".into(),
                })
                .collect();
            let nodes = nodes_of(cx, shown, 720.);
            let undo = l10n.queued_draft_undo();
            assert!(
                nodes.iter().any(|n| n.role == "Button" && n.label == undo),
                "no Undo: {nodes:?}"
            );
            let sends = nodes.iter().any(|n| n.label == l10n.send());
            match others {
                [first, second] => {
                    assert_eq!(rows, [*first, "undo", *second]);
                    assert!(sends);
                }
                _ => {
                    assert_eq!(rows, ["undo"]);
                    assert!(!sends, "Send with nothing to send");
                }
            }
        }
    }
}
