//! One action row per answer: where each answer row sits in its answer of
//! several messages (a Hermes turn, an Open WebUI reply split by a row its
//! server wrote), as the daemon places it (`ChatMessageDto.answerParts`,
//! the core's grouping), and what the chat's commands act on.

use conduit_daemon::protocol::codes;
use conduit_protocol::{
    AnswerPresentationDto, AnswerRef, ChatMessageDto, MessageBlockDto, MessageBlockKind,
    MessageCopyRef, RpcError, methods,
};
use gpui_kit::{AppContext as _, Context, Task};

use super::{ChatStore, CompareColumn, LiveTurn, Row, RowItem, shows_anything};

/// Where an answer row sits in its answer.
#[derive(Clone, Debug, Default, PartialEq)]
pub enum AnswerGroup {
    /// One message, one row: an ordinary answer, one with versions, and a
    /// row the daemon placed in none (a live or pending one).
    #[default]
    Alone,
    /// The last part of an answer of several messages. Its row acts on all
    /// of them, `ids` in drawn order; `markdown` is their words as drawn,
    /// joined.
    Owner { ids: Vec<String>, markdown: String },
    /// An earlier part: no row of its own, `owner`'s acts on it.
    Part { owner: String },
}

/// Whether an answer may be run again: the core lists Regenerate or Retry
/// among its actions, disabled where the chat can't just now, which the
/// window knows sooner. A copy without actions, as the live one is, goes by
/// its error: not one that leaves open whether its turn did the work (the
/// core's `turnMayHaveRun`).
fn may_run_again(answer: Option<&AnswerPresentationDto>, blocks: &[MessageBlockDto]) -> bool {
    match answer {
        Some(answer) => answer
            .footer_actions
            .iter()
            .any(|a| matches!(a.id.as_str(), "regenerate" | "retry")),
        None => !blocks.iter().any(|b| {
            b.kind == MessageBlockKind::Error && b.r#type.as_deref() == Some("failure.hermesUnsure")
        }),
    }
}

impl CompareColumn {
    /// Whether this column's answer may be run again: the current one is the
    /// message of `row`; another has no actions of its own ([`may_run_again`]).
    pub fn runs_again(&self, row: &RowItem) -> bool {
        if self.current {
            row.runs_again
        } else {
            may_run_again(None, &self.blocks)
        }
    }
}

impl AnswerGroup {
    /// The parts its row acts on; none for an answer alone.
    pub fn parts(&self) -> &[String] {
        match self {
            Self::Owner { ids, .. } => ids,
            _ => &[],
        }
    }
}

/// `m`'s words as one part of a joined answer.
fn words(m: &ChatMessageDto) -> String {
    words_of(&m.content, &m.blocks)
}

/// An answer's words as drawn, as Markdown: its text, notes and sections to
/// open, which the core's copy keeps too. Not its thinking and tool work,
/// blocks of their own and markup in the `content`, which is taken only while
/// there are no blocks at all, and it has none of that.
pub fn words_of(content: &str, blocks: &[MessageBlockDto]) -> String {
    if blocks.is_empty() && !content.contains("<details") {
        return trim_edges(content).to_string();
    }
    let words: Vec<String> = blocks.iter().filter_map(block_words).collect();
    joined(words.iter().map(|w| trim_edges(w)))
}

/// What the answer wrote as block `b`, in the form it is written in.
fn block_words(b: &MessageBlockDto) -> Option<String> {
    let kind = b.r#type.as_deref().unwrap_or_default();
    match b.kind {
        MessageBlockKind::Text => b.markdown.clone(),
        MessageBlockKind::Alert => {
            let body = b.markdown.as_deref().unwrap_or_default();
            let lines = body.lines().map(|line| format!("\n> {line}"));
            let quoted: String = lines.map(|l| l.trim_end().to_string()).collect();
            Some(format!("> [!{}]{quoted}", kind.to_uppercase()))
        }
        MessageBlockKind::Details => {
            let summary = b.summary.as_deref().unwrap_or_default();
            let body = b.body.as_deref().unwrap_or_default().trim();
            Some(format!(
                "<details>\n<summary>{summary}</summary>\n\n{body}\n</details>"
            ))
        }
        _ => None,
    }
}

/// `s` without its blank first and last lines and its trailing spaces: its
/// first line keeps its indentation, which can make it a code block.
fn trim_edges(s: &str) -> &str {
    let s = s.trim_end();
    let first = s.find(|c: char| !c.is_whitespace()).unwrap_or(s.len());
    let start = s[..first].rfind('\n').map_or(0, |n| n + 1);
    &s[start..]
}

fn joined<'a>(parts: impl Iterator<Item = &'a str>) -> String {
    parts
        .filter(|t| !t.is_empty())
        .collect::<Vec<_>>()
        .join("\n\n")
}

impl ChatStore {
    /// The stored comparison `l` writes one answer of anew, and the answer
    /// whose column shows its words: the one it replaces, or itself once the
    /// stored copy has it, with the old one among its versions.
    pub(super) fn column_written<'a>(
        &'a self,
        l: &'a LiveTurn,
    ) -> Option<(&'a ChatMessageDto, &'a str)> {
        if !self.companions.is_empty() {
            return None;
        }
        [Some(l.message_id.as_str()), l.replaces.as_deref()]
            .into_iter()
            .flatten()
            .find_map(|id| Some((self.messages().iter().find(|m| m.id == id)?, id)))
            .filter(|(m, _)| m.comparison.len() > 1)
    }

    /// Where row `row` sits in its answer: a stored row as the daemon
    /// placed it, the live row as [`Self::live_goes_on_in`] says.
    pub(super) fn answer_group(&self, row: Row) -> AnswerGroup {
        let (i, live) = match row {
            Row::Stored(i) => (i, None),
            Row::Live => match self.live_goes_on_in() {
                Some((i, live)) => (i, Some(live)),
                None => return AnswerGroup::Alone,
            },
            _ => return AnswerGroup::Alone,
        };
        let messages = self.messages();
        let Some(m) = messages.get(i).filter(|m| m.role == "assistant") else {
            return AnswerGroup::Alone;
        };
        match &m.answer_parts {
            Some(ids) if ids.len() > 1 => {
                let parts: Vec<String> = ids
                    .iter()
                    .filter_map(|id| match live {
                        Some(l) if &l.message_id == id => Some(words_of(&l.text, &l.blocks)),
                        _ => messages.iter().find(|p| &p.id == id).map(words),
                    })
                    .collect();
                AnswerGroup::Owner {
                    ids: ids.clone(),
                    markdown: joined(parts.iter().map(String::as_str)),
                }
            }
            Some(_) => AnswerGroup::Alone,
            None => messages[i + 1..]
                .iter()
                .find(|o| {
                    o.answer_parts
                        .as_ref()
                        .is_some_and(|ids| ids.contains(&m.id))
                })
                .map_or(AnswerGroup::Alone, |o| AnswerGroup::Part {
                    owner: o.id.clone(),
                }),
        }
    }

    /// What the answer of `row` draws right above it, where that is a part of an
    /// answer with others before it.
    pub fn blocks_above(&self, row: Row) -> Option<&[MessageBlockDto]> {
        let i = match row {
            Row::Stored(i) => i,
            Row::Live => self.live_goes_on_in()?.0,
            _ => return None,
        };
        let (before, from) = self.messages().split_at_checked(i)?;
        if !before.last().is_some_and(|m| m.role == "assistant") {
            return None;
        }
        let id = &from.first()?.id;
        let ids = from
            .iter()
            .filter_map(|m| m.answer_parts.as_ref())
            .find(|ids| ids.contains(id))?;
        let at = ids.iter().position(|part| part == id)?;
        before
            .iter()
            .rev()
            .take_while(|m| ids[..at].contains(&m.id))
            .map(|m| m.blocks.as_slice())
            .find(|blocks| shows_anything(blocks))
    }

    /// The stored answer of several messages the live turn writes on in, by
    /// its owning part's place, if it does.
    ///
    /// While a turn is live, the newest answer is one of two things. Only
    /// Continue Response writes on in a stored answer, and only in its last
    /// part, the one that owns its row: the answer is then that stored one,
    /// the live words in that part's place and its other parts as stored.
    /// Every other turn is an answer of its own, the live words alone: a
    /// send, and a regenerate even where it writes under a stored id (Hermes
    /// writes the new answer into the first part, which Regenerate names).
    /// So a continuation is a turn going on (`continued`, which a window
    /// that only hears a turn sets for any turn under a stored id) in an
    /// owning part.
    pub(super) fn live_goes_on_in(&self) -> Option<(usize, &LiveTurn)> {
        let live = self.live.as_ref().filter(|l| l.continued.is_some())?;
        let i = self
            .messages()
            .iter()
            .position(|m| m.id == live.message_id && m.role == "assistant")?;
        self.messages()[i]
            .answer_parts
            .as_ref()
            .is_some_and(|ids| ids.len() > 1)
            .then_some((i, live))
    }

    /// Whether stored row `row` is an answer of the turn the chat is still
    /// answering: its row waits for the turn's end, under its last part,
    /// rather than moving from part to part as they come.
    pub(super) fn in_running_turn(&self, row: Row) -> bool {
        let Row::Stored(i) = row else {
            return false;
        };
        self.is_streaming()
            // A question just sent, stored or not, begins the next.
            && !self.rows.contains(&Row::Pending)
            && !self.messages()[i + 1..]
                .iter()
                // The person's: not one the server wrote, rows or none.
                .any(|m| m.role == "user" && m.server_written.is_none() && m.server_rows.is_empty())
    }

    /// The newest answer's place: the group of the chat's last answer.
    pub(super) fn newest_answer(&self) -> Option<(String, AnswerGroup)> {
        let i = self
            .messages()
            .iter()
            .rposition(|m| m.role == "assistant")?;
        let id = self.messages()[i].id.clone();
        Some((id, self.answer_group(Row::Stored(i))))
    }

    /// Whether the answer of `row` may be run again ([`may_run_again`]): the
    /// message's newest, whichever version is drawn, as running it again asks
    /// its question again. Not a live one whose own end was not heard: its
    /// stored copy says how it ended.
    pub(super) fn runs_again(&self, row: Row) -> bool {
        match row {
            Row::Stored(i) => self
                .messages()
                .get(i)
                .is_some_and(|m| may_run_again(m.answer.as_ref(), &m.blocks)),
            Row::Live => self
                .live
                .as_ref()
                .is_some_and(|l| !l.missed && may_run_again(None, &l.display_blocks())),
            Row::Pending | Row::Waiting => false,
        }
    }

    /// Whether the answer of stored `row`, which draws `blocks`, holds
    /// thinking to copy: the core lists Copy with Thinking among its actions.
    /// An earlier version shown has none, and goes by its blocks.
    pub(super) fn holds_thinking(&self, row: Row, blocks: &[MessageBlockDto]) -> bool {
        let Row::Stored(i) = row else {
            return false;
        };
        let Some(m) = self.messages().get(i) else {
            return false;
        };
        // By its place: one of a Direct answer keeps the answer's own id.
        let shown = self.versions.get(&m.id);
        if shown.is_some_and(|ix| *ix < m.versions.len()) {
            return blocks.iter().any(|b| {
                b.kind == MessageBlockKind::Reasoning
                    && (b.body.as_deref()).is_some_and(|body| !body.trim().is_empty())
            });
        }
        (m.answer.iter())
            .flat_map(|a| &a.footer_actions)
            .any(|a| a.id == "copy-with-thinking")
    }

    /// The message Chat › Regenerate names for the newest answer
    /// ([`Self::written_again_from`]). That is the live one until its stored copy is fetched, not the one before it. None
    /// while the chat can't, or for one that is not run again.
    pub fn last_answer_to_regenerate(&self) -> Option<String> {
        if !self.can_run_again() {
            return None;
        }
        let (row, id) = match &self.live {
            Some(live) => (Row::Live, live.message_id.clone()),
            None => {
                let messages = self.messages();
                let i = messages.iter().rposition(|m| m.role == "assistant")?;
                (Row::Stored(i), messages[i].id.clone())
            }
        };
        if !self.runs_again(row) {
            return None;
        }
        Some(self.written_again_from(&id))
    }

    /// The stored messages after the one a regenerate replaces, to the end of
    /// their answer: the new one takes the place of them all.
    pub(super) fn superseded(&self) -> std::ops::Range<usize> {
        let messages = self.messages();
        let at = |id: &str| messages.iter().position(|m| m.id == id);
        self.live
            .as_ref()
            .and_then(|live| live.replaces.as_deref())
            .and_then(|old| {
                let parts = self.parts_with(old)?;
                Some(at(old)? + 1..at(parts.last()?)? + 1)
            })
            .unwrap_or_default()
    }

    /// The parts of the answer of several messages `part` belongs to.
    fn parts_with(&self, part: &str) -> Option<&[String]> {
        self.messages()
            .iter()
            .filter_map(|m| m.answer_parts.as_deref())
            .find(|parts| parts.iter().any(|p| p == part))
    }

    /// The message a Regenerate or Retry of answer `id` names, as the daemon
    /// says: the first of its answer after the last one the server wrote.
    fn written_again_from(&self, id: &str) -> String {
        self.messages()
            .iter()
            .find(|m| m.id == id)
            .and_then(|m| m.regenerate_from.clone())
            .unwrap_or_else(|| id.to_string())
    }

    /// Runs the answer `part` belongs to again whole, from where the daemon
    /// says ([`Self::written_again_from`]), so that none of the earlier ones
    /// is left above the new one.
    pub fn regenerate_whole(&mut self, part: &str, model: Option<String>, cx: &mut Context<Self>) {
        let from = self.written_again_from(part);
        self.regenerate(&from, model, cx);
    }

    /// Whether the answer of `part` still says that the sign-in at Hermes has
    /// ended, and may be run again.
    pub fn waits_for_hermes_sign_in(&self, part: &str) -> bool {
        let signs_in = |block: &MessageBlockDto| {
            (block.hermes_error.as_ref())
                .is_some_and(|e| e.actions.iter().any(|a| a == "signInToGateway"))
        };
        self.can_branch()
            && (self.rows().iter())
                .filter_map(|row| self.item(*row))
                .any(|item| {
                    item.key == part
                        && !item.streaming
                        && item.runs_again
                        && item.blocks.iter().any(signs_in)
                })
    }

    /// [`Self::regenerate_whole`], with the reasoning effort back to automatic.
    pub fn regenerate_whole_without_effort(&mut self, part: &str, cx: &mut Context<Self>) {
        let from = self.written_again_from(part);
        self.regenerate_with(&from, None, true, cx);
    }

    /// Answer `target`'s words as stored (`messages.answerText`); where there
    /// are none as one text (split around tool calls, or another backend's), or
    /// the source of a plugin's drawing is in it, which only Edit takes, as the
    /// core copies them (`messages.copyText`). None where the daemon has
    /// neither, and for the part Continue Response writes: the core's copy may
    /// be of the words before.
    pub fn stored_answer_text(&self, target: &str, cx: &mut Context<Self>) -> Task<Option<String>> {
        let continued = self
            .live_goes_on_in()
            .is_some_and(|(_, live)| live.message_id == target);
        let rpc = self.rpc.clone();
        let answer = AnswerRef {
            chat_id: self.chat_id.clone(),
            message_id: target.to_string(),
        };
        let copy = self.copy_ref(target, &[], false);
        let drawing = copy.as_ref().is_some_and(|copy| self.has_drawing(copy));
        cx.background_spawn(async move {
            let stored = if drawing {
                None
            } else {
                let stored = rpc.call::<methods::MessagesAnswerText>(&answer).await;
                stored.ok().and_then(|answer| answer.text)
            };
            if stored.is_some() || continued {
                return stored;
            }
            let copy = rpc.call::<methods::MessagesCopyText>(&copy?).await.ok()?;
            Some(copy.text).filter(|text| !text.is_empty())
        })
    }

    /// What `messages.copyText` is asked for answer `id`: every one of `parts`
    /// of an answer of several messages, else the version shown of message
    /// `id`, or the version whose own id it is (a comparison's column).
    fn copy_ref(&self, id: &str, parts: &[String], with_thinking: bool) -> Option<MessageCopyRef> {
        let (message_ids, version) = if !parts.is_empty() {
            (parts.to_vec(), None)
        } else if let Some(m) = self.messages().iter().find(|m| m.id == id) {
            let shown = self.versions.get(id).copied();
            let shown = shown.filter(|ix| *ix < m.versions.len());
            (vec![id.to_string()], shown)
        } else {
            self.messages().iter().find_map(|m| {
                let at = m.versions.iter().position(|v| v.id == id)?;
                Some((vec![m.id.clone()], Some(at)))
            })?
        };
        Some(MessageCopyRef {
            chat_id: self.chat_id.clone(),
            message_ids,
            version: version.map(|ix| ix as i64),
            with_thinking,
        })
    }

    /// Whether the one answer `copy` names has a plugin's drawing.
    fn has_drawing(&self, copy: &MessageCopyRef) -> bool {
        let of = copy.message_ids.first();
        let Some(m) = self.messages().iter().find(|m| Some(&m.id) == of) else {
            return false;
        };
        let version = copy.version.and_then(|ix| usize::try_from(ix).ok());
        let blocks = match version.and_then(|ix| m.versions.get(ix)) {
            Some(version) => &version.blocks,
            None => &m.blocks,
        };
        let drawing = MessageBlockKind::PluginDrawing;
        blocks.iter().any(|b| b.kind == drawing)
    }

    /// Answer `id`'s words as the core copies them, as [`Self::copy_ref`]
    /// names it: no tool work, and the model's thinking only `with_thinking`.
    /// An error where the core can't say, for an answer being written or just
    /// ended, whose stored copy may still be the one before, and for one that
    /// another took the place of meanwhile: the core's words may be that one's.
    pub fn answer_copy(
        &self,
        id: &str,
        parts: &[String],
        with_thinking: bool,
        cx: &mut Context<Self>,
    ) -> Task<Result<String, RpcError>> {
        let gone = || conduit_daemon::protocol::error(codes::INTERNAL, "no settled answer");
        let Some(copy) = self.copy_ref(id, parts, with_thinking) else {
            return Task::ready(Err(gone()));
        };
        let Some(pressed) = self.settled_words(&copy) else {
            return Task::ready(Err(gone()));
        };
        let read = self.rpc.call::<methods::MessagesCopyText>(&copy);
        cx.spawn(async move |this, cx| {
            let copied = read.await?.text;
            let now = this.read_with(cx, |s, _| s.settled_words(&copy));
            match now {
                Ok(Some(now)) if now == pressed => Ok(copied),
                _ => Err(gone()),
            }
        })
    }

    /// What the answers `copy` names hold as stored, in the version it names;
    /// None while one of them is written, or its stored copy may be the one
    /// before.
    fn settled_words(&self, copy: &MessageCopyRef) -> Option<Vec<String>> {
        let behind = |id: &str| {
            let overlays = self.live.iter().chain(&self.companions);
            self.ended_at.contains_key(id) || overlays.into_iter().any(|l| l.message_id == id)
        };
        let words = |id: &String| {
            let m = self.messages().iter().find(|m| &m.id == id)?;
            let Some(ix) = copy.version else {
                return (!behind(id)).then(|| m.content.clone());
            };
            let v = m.versions.get(usize::try_from(ix).ok()?)?;
            // A version under the answer's own id is an earlier one, and stays.
            let settled = v.id == m.id || !behind(&v.id);
            settled.then(|| v.content.clone())
        };
        copy.message_ids.iter().map(words).collect()
    }

    /// What Auto-Copy takes of answer `id`, which just ended with `text`:
    /// `text` as written, or what is drawn where it holds thinking, tool work
    /// or the source of a plugin's drawing. One whose end was missed has only its stored copy left.
    pub fn finished_words(&self, id: &str, text: &str) -> String {
        let mut overlays = self.live.iter().chain(&self.companions);
        let messages = self.messages();
        let stored = || {
            let versions = messages.iter().flat_map(|m| &m.versions);
            let message = messages.iter().find(|m| m.id == id).map(|m| &m.blocks);
            message.or_else(|| versions.into_iter().find(|v| v.id == id).map(|v| &v.blocks))
        };
        let live = overlays.find(|l| l.message_id == id).map(|l| &l.blocks);
        let blocks = live.or_else(stored).map_or(&[][..], Vec::as_slice);
        let sections = blocks.iter().any(|b| {
            use MessageBlockKind::*;
            matches!(
                b.kind,
                Reasoning | ToolCalls | CodeInterpreter | PluginDrawing
            )
        });
        if sections || blocks.is_empty() {
            words_of(text, blocks)
        } else {
            text.to_string()
        }
    }

    /// Answer `parts`' words as stored, part by part (`messages.answerText`,
    /// never the drawn form, which escapes them and links their citations),
    /// joined in drawn order; a part with none stored gives its text blocks'
    /// Markdown as drawn (the live words', for the part Continue Response
    /// writes).
    pub fn whole_answer_markdown(
        &mut self,
        parts: &[String],
        cx: &mut Context<Self>,
    ) -> Task<Option<String>> {
        let live = self.live_goes_on_in().map(|(_, live)| live);
        let drawn: Vec<String> = parts
            .iter()
            .map(|id| match live {
                Some(l) if &l.message_id == id => words_of(&l.text, &l.blocks),
                _ => self
                    .messages()
                    .iter()
                    .find(|m| &m.id == id)
                    .map(words)
                    .unwrap_or_default(),
            })
            .collect();
        let reads: Vec<(Task<Option<String>>, String)> = parts
            .iter()
            .zip(drawn)
            .map(|(id, drawn)| (self.stored_answer_text(id, cx), drawn))
            .collect();
        cx.background_spawn(async move {
            let mut out = Vec::with_capacity(reads.len());
            for (read, drawn) in reads {
                let stored = read.await.map(|s| trim_edges(&s).to_string());
                out.push(stored.filter(|s| !s.is_empty()).unwrap_or(drawn));
            }
            Some(joined(out.iter().map(String::as_str)))
        })
    }

    /// The pointer went over (`on`) or off `part` of the answer whose row
    /// `owner` owns: that row shows while the pointer is over any of its
    /// parts, whichever order their enter and leave come in.
    pub fn hover_answer(&mut self, part: &str, owner: &str, on: bool, cx: &mut Context<Self>) {
        let changed = if on {
            self.hovered_parts
                .insert(part.to_string(), owner.to_string())
                .is_none()
        } else {
            self.hovered_parts.remove(part).is_some()
        };
        if changed {
            cx.notify();
        }
    }

    /// Whether the pointer is over a part of the answer whose row `owner`
    /// owns.
    pub(super) fn answer_hovered(&self, owner: &str) -> bool {
        self.hovered_parts.values().any(|o| o == owner)
    }
}

/// How a hovered row's hover moves when it is to show `now` after `was`
/// (its key, its place in its answer): `(part, owner, on)`, off the answer
/// it was a part of, then on to the one it is a part of now.
pub fn hover_moves(
    was: (&str, &AnswerGroup),
    now: (&str, &AnswerGroup),
) -> Vec<(String, String, bool)> {
    if was.0 == now.0 && was.1 == now.1 {
        return Vec::new();
    }
    let part_of = |(key, group): (&str, &AnswerGroup)| match group {
        AnswerGroup::Part { owner } => Some((key.to_string(), owner.clone())),
        _ => None,
    };
    let mut moves = Vec::new();
    if let Some((part, owner)) = part_of(was) {
        moves.push((part, owner, false));
    }
    if let Some((part, owner)) = part_of(now) {
        moves.push((part, owner, true));
    }
    moves
}
