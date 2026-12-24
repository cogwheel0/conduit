//! One action row per answer: where each answer row sits in its answer of
//! several messages (a Hermes turn, an Open WebUI reply split by a row its
//! server wrote), as the daemon places it (`ChatMessageDto.answerParts`,
//! the core's grouping), and what the chat's commands act on.

use conduit_protocol::{ChatMessageDto, MessageBlockDto, MessageBlockKind};
use gpui_kit::{AppContext as _, Context, Task};

use super::{ChatStore, LiveTurn, Row, RowItem};

/// Where an answer row sits in its answer.
#[derive(Clone, Debug, Default, PartialEq)]
pub enum AnswerGroup {
    /// One message, one row: an ordinary answer, one with versions, and a
    /// row the daemon placed in none (a live or pending one).
    #[default]
    Alone,
    /// The last part of an answer of several messages. Its row acts on all
    /// of them, `ids` in drawn order; `text` and `markdown` are their words
    /// joined, as Copy and Copy as Markdown give them.
    Owner {
        ids: Vec<String>,
        text: String,
        markdown: String,
    },
    /// An earlier part: no row of its own, `owner`'s acts on it.
    Part { owner: String },
}

/// Whether an answer of `blocks` failed in a way that leaves open if its turn
/// did the work all the same (the core's `turnMayHaveRun`): nothing offers to
/// run it again.
fn may_have_run(blocks: &[MessageBlockDto]) -> bool {
    blocks.iter().any(|b| {
        b.kind == MessageBlockKind::Error && b.r#type.as_deref() == Some("failure.hermesUnsure")
    })
}

impl RowItem {
    /// [`may_have_run`], of the answer shown.
    pub fn may_have_run(&self) -> bool {
        may_have_run(&self.blocks)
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

/// `m` as one part of a joined answer: its words, and its text blocks'
/// Markdown (its words where it has none).
fn words(m: &ChatMessageDto) -> (String, String) {
    words_of(&m.content, &m.blocks)
}

fn words_of(content: &str, blocks: &[MessageBlockDto]) -> (String, String) {
    let markdown: Vec<&str> = blocks
        .iter()
        .filter(|b| b.kind == MessageBlockKind::Text)
        .filter_map(|b| b.markdown.as_deref())
        .map(trim_edges)
        .filter(|t| !t.is_empty())
        .collect();
    let text = trim_edges(content).to_string();
    let markdown = if markdown.is_empty() {
        text.clone()
    } else {
        markdown.join("\n\n")
    };
    (text, markdown)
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
                let parts: Vec<(String, String)> = ids
                    .iter()
                    .filter_map(|id| match live {
                        Some(l) if &l.message_id == id => Some(words_of(&l.text, &l.blocks)),
                        _ => messages.iter().find(|p| &p.id == id).map(words),
                    })
                    .collect();
                AnswerGroup::Owner {
                    ids: ids.clone(),
                    text: joined(parts.iter().map(|p| p.0.as_str())),
                    markdown: joined(parts.iter().map(|p| p.1.as_str())),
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

    /// The message Chat › Regenerate names: the newest answer's first part,
    /// so an answer of several messages is answered again whole. None for one
    /// that may have done its work.
    pub fn last_answer_to_regenerate(&self) -> Option<String> {
        let (id, group) = self.newest_answer()?;
        let newest = self.messages().iter().find(|m| m.id == id)?;
        if may_have_run(&newest.blocks) {
            return None;
        }
        Some(group.parts().first().cloned().unwrap_or(id))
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
                Some(l) if &l.message_id == id => words_of(&l.text, &l.blocks).1,
                _ => self
                    .messages()
                    .iter()
                    .find(|m| &m.id == id)
                    .map(|m| words(m).1)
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
