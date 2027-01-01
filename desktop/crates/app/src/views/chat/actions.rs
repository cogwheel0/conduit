//! The actions under a message, as the phone offers them (mobile's
//! `message_action_settings.dart`, core's `messageActionIds`): Copy, Read
//! Aloud, Regenerate, Retry Without Reasoning Effort, Merge Responses,
//! Usage, Fork Chat, Share and Delete, in that order. A Hermes chat's
//! reply adds Branch from Here and Undo Last Turn after Fork Chat, always
//! in More (core's `messageActionIsOverflowOnly`), and Settings never
//! lists them. An Open WebUI answer adds Edit (Save, Save as Copy), Save
//! as Note and, on the chat's last answer, Continue Response in More the
//! same way.
//!
//! Which show as buttons under the answer and which go in its More menu is
//! Settings › Chat › Message Actions: Automatic (the first three that may
//! show inline; Share and Delete always in More) or the user's own set, in
//! their order ([`layout`], the core's `messageActionLayout`). Read Aloud
//! is the main window's (its playback bar sits above the message field).
//!
//! Every action runs through [`run`], from a button (with its window) or
//! from the More menu ([`RunRowCommand`], with the window in front).

use gpui_kit::{App, Pixels, Point, WeakEntity, Window};

use crate::l10n::ActiveL10n as _;
use crate::shell::sheet::{SheetSpec, present_sheet};
use crate::stores::chat::{ChatAction, ChatStore};
use crate::views::chat_pane::ChatPane;
use crate::views::quick_ask::QuickAskView;
use crate::views::sheet::ask_for_account;

/// One message action, by its stable id (core's `messageActionIds`).
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum MessageAction {
    Copy,
    /// Read Aloud, or Stop Speaking while the answer is read.
    ReadAloud,
    Regenerate,
    RetryWithoutEffort,
    /// Merge Responses, or Stop Merging while a merge runs.
    Merge,
    Usage,
    Fork,
    /// A Hermes chat's: a new session with the chat up to this reply.
    BranchFromHere,
    /// A Hermes chat's last reply, on a Desktop Gateway.
    UndoLastTurn,
    /// Edit the answer in place (Open WebUI's): Save, or Save as Copy.
    EditAnswer,
    /// The answer as a new note.
    SaveAsNote,
    /// Continue Response (Open WebUI's): the model keeps writing the last
    /// answer in the same message.
    ContinueResponse,
    Share,
    Delete,
}

impl MessageAction {
    /// Every action Settings lists, in its order (not Hermes's history
    /// actions, which are always in More).
    pub const ALL: [Self; 9] = [
        Self::Copy,
        Self::ReadAloud,
        Self::Regenerate,
        Self::RetryWithoutEffort,
        Self::Merge,
        Self::Usage,
        Self::Fork,
        Self::Share,
        Self::Delete,
    ];

    /// The id the setting stores.
    pub fn id(self) -> &'static str {
        match self {
            Self::Copy => "copy",
            Self::ReadAloud => "tts",
            Self::Regenerate => "regenerate",
            Self::RetryWithoutEffort => "retry-without-effort",
            Self::Merge => "merge",
            Self::Usage => "usage",
            Self::Fork => "fork",
            Self::BranchFromHere => "hermes-branch",
            Self::UndoLastTurn => "hermes-undo",
            Self::EditAnswer => "edit-answer",
            Self::SaveAsNote => "save-as-note",
            Self::ContinueResponse => "continue-response",
            Self::Share => "share",
            Self::Delete => "delete",
        }
    }

    /// Share and Delete stay in More unless the user put them inline;
    /// Hermes's history actions, Edit and Save as Note, always (Settings
    /// never lists them).
    fn more_only(self) -> bool {
        matches!(
            self,
            Self::Share
                | Self::Delete
                | Self::BranchFromHere
                | Self::UndoLastTurn
                | Self::EditAnswer
                | Self::SaveAsNote
                | Self::ContinueResponse
        )
    }
}

/// How many actions Automatic shows inline.
pub const AUTOMATIC_INLINE: usize = 3;

/// Splits the actions a message offers (`available`, in [`MessageAction::ALL`]
/// order) into those shown inline and those in More, as the core's
/// `messageActionLayout` does: with no choice saved (`None`), the first
/// three that may show inline, Share and Delete after the rest in More;
/// otherwise the chosen ones in the chosen order, the others in More.
pub fn layout(
    available: &[MessageAction],
    preferred: Option<&[String]>,
) -> (Vec<MessageAction>, Vec<MessageAction>) {
    match preferred {
        None => {
            let (inline_ok, more_only): (Vec<_>, Vec<_>) =
                available.iter().copied().partition(|a| !a.more_only());
            let inline: Vec<_> = inline_ok.iter().copied().take(AUTOMATIC_INLINE).collect();
            let more = inline_ok
                .into_iter()
                .skip(AUTOMATIC_INLINE)
                .chain(more_only)
                .collect();
            (inline, more)
        }
        Some(ids) => {
            let mut seen = std::collections::HashSet::new();
            let inline: Vec<_> = ids
                .iter()
                .filter(|id| seen.insert(id.as_str()))
                .filter_map(|id| available.iter().copied().find(|a| a.id() == id))
                .collect();
            let more = available
                .iter()
                .copied()
                .filter(|a| !inline.contains(a))
                .collect();
            (inline, more)
        }
    }
}

/// What a message action does, with what it needs.
#[derive(Clone, Debug, PartialEq)]
pub enum RowCommand {
    /// Copies the answer as the core gives it, or this, what is drawn, where
    /// it can't say.
    Copy(String),
    /// Runs the answer again, with this model (Regenerate With) or the
    /// one it was written with.
    Regenerate(Option<String>),
    RetryWithoutEffort,
    Merge,
    StopMerge,
    Usage,
    Fork,
    /// Branch from Here (a Hermes chat).
    BranchFromHere,
    /// Undo Last Turn (a Hermes chat on a Desktop Gateway).
    UndoLastTurn,
    /// Edit: the answer opens for editing in place.
    EditAnswer,
    /// Save as Note: the answer's text as a new note.
    SaveAsNote(String),
    /// Continue Response: the model keeps writing the answer.
    ContinueResponse,
    Share(String),
    Delete,
    /// Read Aloud, or Stop Speaking (resume, when paused) for this answer.
    ReadAloud,
    /// Continue from This Response: another answer becomes the chat's.
    ContinueFrom(String),
    /// The version list (a popover at the `n / N` label).
    Versions,
}

/// The message an action is for, and where it was asked.
#[derive(Clone, Debug, PartialEq)]
pub struct RowContext {
    pub store: WeakEntity<ChatStore>,
    /// The chat pane, for what opens a chat or a sheet (none in Quick Ask).
    pub pane: Option<WeakEntity<ChatPane>>,
    /// Quick Ask, where the message is in its panel.
    pub quick_ask: Option<WeakEntity<QuickAskView>>,
    /// The message (its row's message id).
    pub key: String,
    /// The answer shown in it (a version's id while another is shown).
    pub target: String,
    /// The parts of the answer of several messages its row acts on, in
    /// drawn order; none for an answer alone.
    pub parts: Vec<String>,
    /// Merge Responses' answers.
    pub mergeable: Vec<String>,
    /// Where the click was (a popover or the Share menu hangs there).
    pub position: Point<Pixels>,
}

impl RowContext {
    /// What Delete takes: every part of the answer, or the one message.
    pub fn deleted(&self) -> Vec<String> {
        if self.parts.is_empty() {
            vec![self.key.clone()]
        } else {
            self.parts.clone()
        }
    }

    /// The stores of the window it stands in.
    fn stores(&self, cx: &App) -> Option<crate::stores::Stores> {
        if let Some(pane) = self.pane.as_ref().and_then(|p| p.upgrade()) {
            return Some(pane.read(cx).stores().clone());
        }
        let quick_ask = self.quick_ask.as_ref()?.upgrade()?;
        Some(quick_ask.read(cx).stores().clone())
    }
}

/// A message action chosen from a native menu.
#[derive(Clone, Debug, PartialEq, gpui_kit::Action)]
#[action(namespace = conduit_chat, no_json)]
pub struct RunRowCommand {
    pub ctx: RowContext,
    pub command: RowCommand,
}

/// Registers the menu action: it runs in the window in front.
///
/// A menu's action is dispatched while its window is being updated, and a
/// window can't be updated again from inside its own update, so the command
/// waits until that one has ended.
pub fn register(cx: &mut App) {
    cx.on_action(|a: &RunRowCommand, cx: &mut App| {
        let (ctx, command) = (a.ctx.clone(), a.command.clone());
        cx.defer(move |cx| {
            // A command may carry an answer's words: the log names none.
            let Some(window) = cx.active_window() else {
                log::warn!("message action: no window in front");
                return;
            };
            if let Err(e) = window.update(cx, move |_, window, cx| run(ctx, command, window, cx)) {
                log::warn!("message action: {e}");
            }
        });
    });
}

/// Whether the account may still do `command`, which a menu offered as it was
/// opened; `reading`: the answer is being read aloud, which can be stopped.
pub(super) fn allowed(
    abilities: &conduit_protocol::ChatAbilities,
    command: &RowCommand,
    reading: bool,
) -> bool {
    match command {
        RowCommand::Regenerate(_) | RowCommand::RetryWithoutEffort => abilities.regenerate,
        RowCommand::EditAnswer => abilities.edit_messages,
        RowCommand::Delete => abilities.delete_messages,
        RowCommand::ReadAloud => abilities.read_aloud || reading,
        _ => true,
    }
}

/// Carries out `command` on `ctx`'s message.
pub fn run(ctx: RowContext, command: RowCommand, window: &mut Window, cx: &mut App) {
    let store = ctx.store.clone();
    if let Some(store) = store.upgrade() {
        let reading = cx.try_global::<crate::AppState>().is_some_and(|s| {
            let speech = s.stores.speech.read(cx);
            speech.is_active() && speech.progress().message_id.as_ref() == Some(&ctx.target)
        });
        if !allowed(&store.read(cx).abilities(), &command, reading) {
            return;
        }
    }
    match command {
        RowCommand::Copy(shown) => {
            let sink = super::rows::RowSink::of(&ctx.pane, &ctx.quick_ask);
            super::rows::copy_answer(&store, &ctx.key, &ctx.parts, shown, sink, cx);
        }
        RowCommand::Regenerate(model) => {
            let _ = store.update(cx, |s, cx| s.regenerate_whole(&ctx.key, model, cx));
        }
        RowCommand::RetryWithoutEffort => {
            let _ = store.update(cx, |s, cx| s.regenerate_whole_without_effort(&ctx.key, cx));
        }
        RowCommand::Merge => {
            let sources = ctx.mergeable.clone();
            let _ = store.update(cx, |s, cx| s.merge(&ctx.key, &ctx.target, sources, cx));
        }
        RowCommand::StopMerge => {
            let _ = store.update(cx, |s, cx| s.stop_merge(cx));
        }
        RowCommand::Usage => {
            crate::views::chat::transcript::show_row_popover(
                crate::views::chat::transcript::RowPopoverKind::Usage,
                ctx.key.clone(),
                ctx.position,
                cx,
            );
        }
        RowCommand::Versions => {
            crate::views::chat::transcript::show_row_popover(
                crate::views::chat::transcript::RowPopoverKind::Versions,
                ctx.key.clone(),
                ctx.position,
                cx,
            );
        }
        RowCommand::Fork => {
            let Some(pane) = ctx.pane.clone() else {
                return;
            };
            let Ok(source) = store.read_with(cx, |s, _| s.chat_id().to_string()) else {
                return;
            };
            let Ok((toasts, asked)) = pane.read_with(cx, |p, cx| (p.toasts(), p.asked_under(cx)))
            else {
                return;
            };
            let Some(copying) = toasts.update(cx, |t, cx| t.start_copy(&source, cx)) else {
                return;
            };
            let task = store.update(cx, |s, cx| s.fork(&ctx.target, cx));
            cx.spawn(async move |cx| {
                let forked = match task {
                    Ok(task) => task.await,
                    Err(_) => None,
                };
                toasts.update(cx, |t, cx| t.done(copying, cx));
                if let Some(forked) = forked {
                    let _ = pane.update(cx, |p, cx| p.open_forked(&asked, forked.chat_id, cx));
                }
            })
            .detach();
        }
        RowCommand::Share(shown) => {
            let (handle, position) = (window.window_handle(), ctx.position);
            with_stored_text(
                &ctx.store,
                &ctx.target,
                &ctx.parts,
                shown,
                cx,
                move |text, cx| {
                    let _ = handle.update(cx, |_, window, cx| {
                        crate::shell::share::share(
                            crate::shell::share::Shared::Text(text),
                            position,
                            window,
                            cx,
                        )
                    });
                },
            );
        }
        RowCommand::Delete => confirm_delete(ctx, window, cx),
        RowCommand::EditAnswer => {
            let _ = store.update(cx, |s, cx| s.open_answer_edit(&ctx.key, &ctx.target, cx));
        }
        RowCommand::ContinueResponse => {
            let _ = store.update(cx, |s, cx| s.continue_response(&ctx.target, cx));
        }
        RowCommand::SaveAsNote(shown) => {
            // The answer's words as stored, not as drawn (escaped, its
            // citations linked); an answer with none here keeps what it shows.
            let Some(pane) = ctx.pane.clone() else {
                return;
            };
            let Some(read) = read_stored_text(&store, &ctx.target, &ctx.parts, cx) else {
                return;
            };
            let _ = pane.update(cx, |p, cx| p.save_stored_answer_as_note(read, shown, cx));
        }
        history @ (RowCommand::BranchFromHere | RowCommand::UndoLastTurn) => {
            let Some(chat_id) = store.upgrade().map(|s| s.read(cx).chat_id().to_string()) else {
                return;
            };
            let Some(stores) = cx.try_global::<crate::AppState>().map(|s| s.stores.clone()) else {
                return;
            };
            if history == RowCommand::UndoLastTurn {
                crate::views::hermes_sessions::undo(&stores, &chat_id, cx);
            } else {
                crate::views::hermes_sessions::branch(&stores, &chat_id, &ctx.key, cx);
            }
        }
        RowCommand::ReadAloud => {
            let Some(chat_id) = store.upgrade().map(|s| s.read(cx).chat_id().to_string()) else {
                return;
            };
            if let Some(speech) = cx
                .try_global::<crate::AppState>()
                .map(|s| s.stores.speech.clone())
            {
                speech.update(cx, |s, cx| s.toggle(chat_id, ctx.target.clone(), cx));
            }
        }
        RowCommand::ContinueFrom(answer) => {
            let _ = store.update(cx, |s, cx| {
                s.set_current(&answer, Some(&ctx.key), cx).detach();
            });
        }
    }
}

/// Answer `target`'s words as stored; of an answer of several messages, every
/// part's, joined.
fn read_stored_text(
    store: &WeakEntity<ChatStore>,
    target: &str,
    parts: &[String],
    cx: &mut App,
) -> Option<gpui_kit::Task<Option<String>>> {
    let read = store.update(cx, |s, cx| {
        if parts.is_empty() {
            s.stored_answer_text(target, cx)
        } else {
            s.whole_answer_markdown(parts, cx)
        }
    });
    read.ok()
}

/// Hands answer `target`'s words as stored (`messages.answerText`: its
/// Markdown, not the drawn form, which escapes it and links its citations)
/// to `then`; `shown` where none is stored ([`stored_or_shown`]).
pub fn with_stored_text(
    store: &WeakEntity<ChatStore>,
    target: &str,
    parts: &[String],
    shown: String,
    cx: &mut App,
    then: impl FnOnce(String, &mut gpui_kit::AsyncApp) + 'static,
) {
    let read = read_stored_text(store, target, parts, cx);
    cx.spawn(async move |cx| {
        let stored = match read {
            Some(read) => read.await,
            None => None,
        };
        then(stored_or_shown(stored, shown), cx);
    })
    .detach();
}

/// An answer's `stored` words, or `shown` where it has none: another
/// backend's answer, words split around tool calls, or a stored form with
/// no text in it.
pub fn stored_or_shown(stored: Option<String>, shown: String) -> String {
    stored.filter(|s| !s.trim().is_empty()).unwrap_or(shown)
}

/// Delete…: says how many messages go (a question takes its answers with
/// it), then deletes them.
fn confirm_delete(ctx: RowContext, window: &mut Window, cx: &mut App) {
    let ids = ctx.deleted();
    let Ok(count) = ctx
        .store
        .update(cx, |s, cx| s.delete_count(ids.clone(), cx))
    else {
        return;
    };
    let handle = window.window_handle();
    let store = ctx.store.clone();
    cx.spawn(async move |cx| {
        let count = match count.await {
            Ok(n) if n > 0 => n,
            Ok(_) => return,
            // Not counted (an answer running, the server away): nothing is
            // asked or deleted on a guess of how much goes.
            Err(e) => {
                log::warn!("messages.delete (count): {e}");
                let _ = store.update(cx, |s, cx| s.failed(ChatAction::Delete, &e, cx));
                return;
            }
        };
        let asked = handle.update(cx, |_, window, cx| {
            let l10n = cx.l10n().clone();
            let spec = SheetSpec::new(
                l10n.delete_messages_title(),
                l10n.delete_messages_message(count),
                l10n.delete(),
                l10n.cancel(),
            )
            .destructive();
            match ctx.stores(cx) {
                Some(stores) => ask_for_account(&stores, window, spec, cx),
                None => present_sheet(window, spec, cx),
            }
        });
        let Ok(asked) = asked else {
            return;
        };
        if asked.await {
            let _ = ctx
                .store
                .update(cx, |s, cx| s.delete_messages(ids.clone(), cx));
        }
    })
    .detach();
}

/// Whether `item`'s answer may be run again now: Regenerate, Regenerate With,
/// Retry, with or without the reasoning effort.
pub fn runs_again(flags: &super::rows::RowFlags, item: &crate::stores::chat::RowItem) -> bool {
    flags.can_regenerate() && item.runs_again
}

#[cfg(test)]
mod copy_tests;
#[cfg(test)]
mod tests {
    use super::MessageAction::*;
    use super::*;

    /// A More menu item does what it says: the menu dispatches its action
    /// to the window that showed it, and the command runs in that window.
    #[gpui_kit::test]
    fn a_more_menu_item_runs_in_the_window_that_showed_it(cx: &mut gpui_kit::TestAppContext) {
        cx.update(register);
        let vcx = cx.add_empty_window();
        vcx.update(|window, _| window.activate_window());
        let ctx = RowContext {
            store: WeakEntity::new_invalid(),
            pane: None,
            quick_ask: None,
            key: "a1".into(),
            target: "a1".into(),
            parts: Vec::new(),
            mergeable: Vec::new(),
            position: Point::default(),
        };
        vcx.update(|window, cx| {
            window.dispatch_action(
                Box::new(RunRowCommand {
                    ctx,
                    command: RowCommand::Copy("Speckled glaze".into()),
                }),
                cx,
            );
        });
        vcx.run_until_parked();
        let copied = vcx.update(|_, cx| cx.read_from_clipboard().and_then(|c| c.text()));
        assert_eq!(copied.as_deref(), Some("Speckled glaze"));
    }

    fn ids(v: &[&str]) -> Vec<String> {
        v.iter().map(|s| s.to_string()).collect()
    }

    /// The same cases as the core's `messageActionLayout` test.
    #[test]
    fn automatic_shows_the_first_three_and_keeps_share_and_delete_in_more() {
        let all = [Copy, Regenerate, Usage, Fork, Share, Delete];
        let (inline, more) = layout(&all, None);
        assert_eq!(inline, vec![Copy, Regenerate, Usage]);
        assert_eq!(more, vec![Fork, Share, Delete]);
        // Fewer than three that may show inline: Share and Delete still wait.
        let (inline, more) = layout(&[Copy, Share, Delete], None);
        assert_eq!(inline, vec![Copy]);
        assert_eq!(more, vec![Share, Delete]);
    }

    #[test]
    fn a_saved_choice_shows_those_in_its_order_and_the_rest_in_more() {
        let all = [Copy, Regenerate, Usage, Fork, Share, Delete];
        let (inline, more) = layout(&all, Some(&ids(&["delete", "copy", "tts", "copy"])));
        // An action not offered is not shown; a repeat counts once.
        assert_eq!(inline, vec![Delete, Copy]);
        assert_eq!(more, vec![Regenerate, Usage, Fork, Share]);
        // An empty choice puts every action in More.
        let (inline, more) = layout(&all, Some(&[]));
        assert!(inline.is_empty());
        assert_eq!(more, all.to_vec());
    }

    #[test]
    fn hermes_history_actions_are_always_in_more() {
        let all = [Copy, Regenerate, Usage, BranchFromHere, UndoLastTurn, Share];
        let (inline, more) = layout(&all, None);
        assert_eq!(inline, vec![Copy, Regenerate, Usage]);
        assert_eq!(more, vec![BranchFromHere, UndoLastTurn, Share]);
        // Settings never lists them, so a saved choice leaves them in More.
        let (inline, more) = layout(&all, Some(&ids(&["copy", "usage"])));
        assert_eq!(inline, vec![Copy, Usage]);
        assert_eq!(more, vec![Regenerate, BranchFromHere, UndoLastTurn, Share]);
    }

    #[test]
    fn edit_and_save_as_note_are_always_in_more() {
        let all = [Copy, Regenerate, Usage, EditAnswer, SaveAsNote, Share];
        let (inline, more) = layout(&all, None);
        assert_eq!(inline, vec![Copy, Regenerate, Usage]);
        assert_eq!(more, vec![EditAnswer, SaveAsNote, Share]);
        // Settings never lists them, so a saved choice leaves them in More.
        let (_, more) = layout(&all, Some(&ids(&["copy"])));
        assert!(more.contains(&EditAnswer) && more.contains(&SaveAsNote));
    }

    #[test]
    fn the_ids_are_cores() {
        let got: Vec<_> = MessageAction::ALL.iter().map(|a| a.id()).collect();
        assert_eq!(
            got,
            [
                "copy",
                "tts",
                "regenerate",
                "retry-without-effort",
                "merge",
                "usage",
                "fork",
                "share",
                "delete"
            ]
        );
    }

    /// The core's shared cases (`transcript/message_action_layout.json`, the
    /// core's `messageActionLayout`), read from the file.
    #[test]
    fn the_core_shared_layout_cases() {
        use crate::shared_cases::{cases, same, strings_at, verdict};

        // The desktop's action for each id of the file. The phone's Retry
        // (a failed answer's) stands where Regenerate does, and Stop
        // Merging is Merge while a merge runs, as the core's layout places
        // them.
        let action = |id: &str| -> MessageAction {
            let id = match id {
                "retry" => "regenerate",
                "stop-merge" => "merge",
                id => id,
            };
            [
                BranchFromHere,
                UndoLastTurn,
                EditAnswer,
                SaveAsNote,
                ContinueResponse,
            ]
            .into_iter()
            .chain(MessageAction::ALL)
            .find(|a| a.id() == id)
            .unwrap_or_else(|| panic!("the desktop has no message action {id:?}"))
        };
        let results = cases("transcript/message_action_layout.json")
            .iter()
            .map(|case| {
                let f = case.take(&["available", "preferred", "inline", "more"]);
                let available: Vec<_> = strings_at(f, "available")
                    .iter()
                    .map(|id| action(id))
                    .collect();
                let preferred = (!f["preferred"].is_null()).then(|| strings_at(f, "preferred"));
                let (inline, more) = layout(&available, preferred.as_deref());
                let want = |field: &str| -> Vec<MessageAction> {
                    strings_at(f, field).iter().map(|id| action(id)).collect()
                };
                (
                    case.name.clone(),
                    same((inline, more), (want("inline"), want("more"))),
                )
            })
            .collect();
        verdict("transcript/message_action_layout.json", results, &[]);
    }

    /// An answer of several messages: its row deletes every part, and copies
    /// and shares them all; Save as Note keeps to the part the row sits under.
    #[test]
    fn a_whole_answers_row_acts_on_every_part() {
        use crate::stores::chat::{AnswerGroup, RowItem};
        use crate::views::chat::rows::action_command;

        let parts: Vec<String> = ["a1", "a2"].map(String::from).to_vec();
        let ctx = |parts: Vec<String>| RowContext {
            store: WeakEntity::new_invalid(),
            pane: None,
            quick_ask: None,
            key: "a2".into(),
            target: "a2".into(),
            parts,
            mergeable: Vec::new(),
            position: Point::default(),
        };
        let whole = ctx(parts.clone());
        assert_eq!(whole.deleted(), parts);
        let alone = ctx(Vec::new());
        assert_eq!(alone.deleted(), ["a2"]);

        let item = RowItem {
            key: "a2".into(),
            text: "Low water at six.".into(),
            group: AnswerGroup::Owner {
                ids: parts,
                markdown: "**High** water.\n\nLow water at six.".into(),
            },
            ..Default::default()
        };
        assert_eq!(
            action_command(Copy, &item),
            RowCommand::Copy("**High** water.\n\nLow water at six.".into())
        );
        assert_eq!(
            action_command(Share, &item),
            RowCommand::Share("**High** water.\n\nLow water at six.".into())
        );
        assert_eq!(
            action_command(SaveAsNote, &item),
            RowCommand::SaveAsNote("**High** water.\n\nLow water at six.".into())
        );
    }

    /// An answer whose last part, which owns its row, holds only tool work
    /// still offers Read Aloud and Share: they act on the whole answer,
    /// whose earlier parts have words.
    #[test]
    fn a_whole_answer_with_words_only_before_its_last_part_is_read_and_shared() {
        use crate::stores::chat::{AnswerGroup, Role, RowItem};
        use crate::views::chat::rows::{AnswerActions, RowFlags};

        let item = RowItem {
            key: "a2".into(),
            role: Role::Assistant,
            stored: true,
            group: AnswerGroup::Owner {
                ids: ["a1", "a2"].map(String::from).to_vec(),
                markdown: "High water at noon.".into(),
            },
            ..Default::default()
        };
        let l10n = crate::l10n::L10n::new("en");
        let offer = AnswerActions::of(&item, &RowFlags::default(), true, &l10n);
        assert!(offer.available.contains(&ReadAloud));
        assert_eq!(
            offer.available.contains(&Share),
            crate::shell::share::OFFERED
        );
    }
}
