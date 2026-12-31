//! Find in Chat (⌘F): the find bar's text in the open chat's transcript.
//!
//! * **What is searched:** every loaded row (older pages that have not
//!   loaded are not), the questions' text and the answers' text blocks as
//!   they are drawn: the rendered text, so `**bold**` is found as "bold".
//!   Rows off screen get their views made for it. Collapsed thoughts, tool
//!   output and previews are not searched, as Safari skips hidden text.
//! * **Matching** ignores case; matches do not overlap and come in reading
//!   order.
//! * **Highlights:** every match gets a soft fill and the current one a
//!   strong fill, in the text colour (the palette is monochrome). They paint
//!   behind the glyphs, so nothing moves. What stands in the text as an element
//!   (a citation, a formula) is marked whole ([`found`]).
//! * **Stepping:** Find Next and Find Previous (⌘G, ⇧⌘G, and ↩ / ⇧↩ in the
//!   field) wrap around. The current match is scrolled into view: its row
//!   first when it is off screen, then the line it is on.
//! * **Changing text:** an answer's text is parsed off the main thread, and
//!   a streaming one grows. While find is open each text state is observed
//!   and searched again when its rendered text changes; the current match
//!   stays current.

use std::collections::{HashMap, HashSet};
use std::ops::Range;
use std::rc::Rc;

use conduit_components::ActiveConduitTheme as _;
use conduit_components::theme::{ConduitTheme, with_alpha};
use gpui_kit::base::text::{RangeHighlight, RenderedText};
use gpui_kit::component::text::TextViewState;
use gpui_kit::{App, Context, Entity, EntityId, Hsla, ListOffset, Pixels, Subscription, px};

use super::Transcript;
use crate::views::chat::found::{self, Found};
use crate::views::chat::rows::RowView;

/// Where in a row a match is.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub enum FindPart {
    /// The question's text.
    Question,
    /// One of an answer's text states, by its key in the row.
    Answer(String),
}

/// One occurrence of the find text.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct FindMatch {
    /// The row's key.
    pub row: String,
    pub part: FindPart,
    /// Bytes of the question's text, or of the state's rendered text.
    pub range: Range<usize>,
}

/// The find bar's search, while it is open.
#[derive(Default)]
pub(super) struct Finder {
    query: String,
    matches: Vec<FindMatch>,
    current: Option<usize>,
    /// The answer text states searched, by row and key.
    states: HashMap<(String, String), Entity<TextViewState>>,
    /// The text each state had when it was last searched.
    searched: HashMap<EntityId, RenderedText>,
    observed: HashSet<EntityId>,
    /// What paints highlights now, to clear what no longer matches.
    painted: HashMap<EntityId, (Entity<TextViewState>, Rc<Found>)>,
    painted_rows: HashSet<String>,
    painted_dark: Option<bool>,
    /// Some text changed since the last search.
    dirty: bool,
    _subscriptions: Vec<Subscription>,
}

impl Finder {
    /// The record of the text that the current match is in, and where in it.
    fn current_found(&self) -> Option<(Rc<Found>, Range<usize>)> {
        let current = self.matches.get(self.current?)?;
        let FindPart::Answer(part) = &current.part else {
            return None;
        };
        let state = self.states.get(&(current.row.clone(), part.clone()))?;
        let (_, found) = self.painted.get(&state.entity_id())?;
        Some((found.clone(), current.range.clone()))
    }

    /// The rows whose text states Find holds.
    pub(super) fn searched_rows(&self) -> impl Iterator<Item = &String> {
        self.states.keys().map(|(row, _)| row)
    }
}

/// Where `needle` occurs in `haystack`, ignoring case, and the end of a line
/// being a space in either: byte ranges of `haystack` on character boundaries,
/// left to right, never overlapping.
pub fn find_ranges(haystack: &str, needle: &str) -> Vec<Range<usize>> {
    let spaced = |c: char| if c == '\n' { ' ' } else { c };
    let needle: Vec<char> = needle
        .chars()
        .map(spaced)
        .flat_map(char::to_lowercase)
        .collect();
    if needle.is_empty() {
        return vec![];
    }
    // Each folded character with the bytes of the character it came from
    // (one may fold to several, as "İ" does).
    let folded: Vec<(char, usize, usize)> = haystack
        .char_indices()
        .flat_map(|(i, c)| {
            let end = i + c.len_utf8();
            spaced(c).to_lowercase().map(move |l| (l, i, end))
        })
        .collect();
    let mut out: Vec<Range<usize>> = vec![];
    let mut i = 0;
    while i + needle.len() <= folded.len() {
        let hit = folded[i..i + needle.len()]
            .iter()
            .map(|f| f.0)
            .eq(needle.iter().copied());
        if hit {
            let range = folded[i].1..folded[i + needle.len() - 1].2;
            if out.last().is_none_or(|last| last.end <= range.start) {
                out.push(range);
            }
            i += needle.len();
        } else {
            i += 1;
        }
    }
    out
}

/// The fills behind the matches and behind the current one.
pub fn find_fills(t: &ConduitTheme) -> (Hsla, Hsla) {
    let text = t.roles.text;
    if t.dark {
        (with_alpha(text, 0.2), with_alpha(text, 0.46))
    } else {
        (with_alpha(text, 0.1), with_alpha(text, 0.3))
    }
}

impl Transcript {
    /// Row `key` is measured again at the next layout.
    fn remeasure_row(&mut self, key: &str) {
        if let Some(ix) = self.keys.iter().position(|k| k == key) {
            self.list.remeasure_items(ix..ix + 1);
        }
    }

    /// Opens find with `query`, searching at once, or closes it (`None`),
    /// clearing every highlight.
    pub fn set_find(&mut self, query: Option<String>, cx: &mut Context<Self>) {
        match query {
            None => {
                if let Some(finder) = self.find.take() {
                    for (state, _) in finder.painted.values() {
                        state.update(cx, |s, cx| s.clear_range_highlights(cx));
                    }
                    for row in &finder.painted_rows {
                        if let Some(RowView::User(view)) = self.rows.get(row)
                            && view.update(cx, |r, cx| r.set_find_highlights(vec![], cx))
                        {
                            self.remeasure_row(row);
                        }
                    }
                }
                found::tidy(cx);
                cx.notify();
            }
            Some(query) => {
                let finder = self.find.get_or_insert_with(Finder::default);
                if finder.query == query && !finder.dirty && finder.current.is_some() {
                    // The same text again (the bar reopened): show where it was.
                    self.reveal_match(cx);
                    return;
                }
                finder.query = query;
                finder.current = None;
                self.research(true, cx);
            }
        }
    }

    /// Find Next (`forward`) or Find Previous, wrapping around.
    pub fn find_step(&mut self, forward: bool, cx: &mut Context<Self>) {
        let Some(finder) = &mut self.find else {
            return;
        };
        let n = finder.matches.len();
        if n == 0 {
            return;
        }
        finder.current = Some(match finder.current {
            None if forward => 0,
            None => n - 1,
            Some(i) if forward => (i + 1) % n,
            Some(i) => (i + n - 1) % n,
        });
        self.paint_find(cx);
        self.reveal_match(cx);
        cx.notify();
    }

    /// `(current, count)` while there is text to find: the current match,
    /// counted from 1, and how many there are.
    pub fn find_status(&self) -> Option<(Option<usize>, usize)> {
        let finder = self.find.as_ref()?;
        if finder.query.is_empty() {
            return None;
        }
        Some((finder.current.map(|i| i + 1), finder.matches.len()))
    }

    /// The matches, in reading order (for tests and the capture).
    pub fn find_matches(&self) -> &[FindMatch] {
        self.find.as_ref().map_or(&[], |f| &f.matches)
    }

    /// The transcript's rows changed: search again on the next frame.
    pub(super) fn find_rows_changed(&mut self) {
        if let Some(finder) = &mut self.find {
            finder.dirty = true;
        }
    }

    /// Before a frame: search again if some text changed, or repaint in the
    /// appearance's colours.
    pub(super) fn refresh_find(&mut self, cx: &mut Context<Self>) {
        let Some(finder) = &self.find else {
            return;
        };
        let dark = cx.conduit().dark;
        if finder.dirty {
            self.research(false, cx);
        } else if finder.painted_dark != Some(dark) && !finder.matches.is_empty() {
            self.paint_find(cx);
        }
    }

    /// The view of row `ix`, made (not drawn) when it has none yet.
    pub(super) fn find_row_view(&mut self, ix: usize, cx: &mut App) -> Option<(String, RowView)> {
        let store = self.store.read(cx);
        let row = store.rows().get(ix).copied()?;
        let item = store.item(row)?;
        let key = store.row_key(row);
        let flags = self.flags(cx);
        let view = match self.rows.get(&key) {
            Some(view) if view.set(item.clone(), flags.clone(), cx) => view.clone(),
            _ => {
                let view = RowView::new(self.host.clone(), item, flags, cx);
                self.rows.insert(key.clone(), view.clone());
                view
            }
        };
        Some((key, view))
    }

    /// Searches every loaded row again. `reveal`: scroll to the current
    /// match (also done when the first match appears).
    fn research(&mut self, reveal: bool, cx: &mut Context<Self>) {
        let Some(mut finder) = self.find.take() else {
            return;
        };
        finder.dirty = false;
        let previous = finder.current.and_then(|i| finder.matches.get(i).cloned());
        finder.matches.clear();
        finder.states.clear();
        if !finder.query.is_empty() {
            for ix in 0..self.keys.len() {
                let Some((key, view)) = self.find_row_view(ix, cx) else {
                    continue;
                };
                match view {
                    RowView::User(row) => {
                        let text = row.read(cx).item_text();
                        for range in find_ranges(&text, &finder.query) {
                            finder.matches.push(FindMatch {
                                row: key.clone(),
                                part: FindPart::Question,
                                range,
                            });
                        }
                    }
                    RowView::Assistant(row) => {
                        let texts = row.update(cx, |r, cx| r.find_texts(cx));
                        for (part, state) in texts {
                            let id = state.entity_id();
                            if finder.observed.insert(id) {
                                finder._subscriptions.push(cx.observe(
                                    &state,
                                    |t: &mut Transcript, state, cx| {
                                        let Some(finder) = &mut t.find else {
                                            return;
                                        };
                                        let text = state.read(cx).rendered_text();
                                        if finder.searched.get(&state.entity_id()) != Some(&text) {
                                            finder.dirty = true;
                                            cx.notify();
                                        }
                                    },
                                ));
                            }
                            let text = state.read(cx).rendered_text();
                            for range in find_ranges(text.as_str(), &finder.query) {
                                finder.matches.push(FindMatch {
                                    row: key.clone(),
                                    part: FindPart::Answer(part.clone()),
                                    range,
                                });
                            }
                            finder.searched.insert(id, text);
                            finder.states.insert((key.clone(), part), state);
                        }
                    }
                }
            }
        }
        // The same match stays current; else the first from the top of the
        // view down, else the first.
        let top = self.list.logical_scroll_top().item_ix;
        let keys = &self.keys;
        let row_of = |m: &FindMatch| keys.iter().position(|k| *k == m.row);
        let had_current = previous.is_some();
        finder.current = previous
            .and_then(|p| finder.matches.iter().position(|m| *m == p))
            .or_else(|| {
                finder
                    .matches
                    .iter()
                    .position(|m| row_of(m).is_some_and(|ix| ix >= top))
            })
            .or_else(|| (!finder.matches.is_empty()).then_some(0));
        let reveal = reveal || (!had_current && finder.current.is_some());
        self.find = Some(finder);
        self.paint_find(cx);
        if reveal {
            self.reveal_match(cx);
        }
        cx.notify();
    }

    /// Paints every match, the current one stronger, and clears what no
    /// longer matches.
    fn paint_find(&mut self, cx: &mut Context<Self>) {
        let Some(mut finder) = self.find.take() else {
            return;
        };
        let t = cx.conduit().clone();
        let (soft, strong) = find_fills(&t);
        finder.painted_dark = Some(t.dark);
        let mut answers: HashMap<(String, String), Vec<RangeHighlight>> = HashMap::new();
        let mut questions: HashMap<String, Vec<(Range<usize>, Hsla)>> = HashMap::new();
        for (i, m) in finder.matches.iter().enumerate() {
            let fill = if finder.current == Some(i) {
                strong
            } else {
                soft
            };
            match &m.part {
                FindPart::Question => questions
                    .entry(m.row.clone())
                    .or_default()
                    .push((m.range.clone(), fill)),
                FindPart::Answer(part) => answers
                    .entry((m.row.clone(), part.clone()))
                    .or_default()
                    .push(RangeHighlight::new(m.range.clone(), fill)),
            }
        }
        let mut painted = HashMap::new();
        for (key, highlights) in answers {
            let Some(state) = finder.states.get(&key) else {
                continue;
            };
            // Text that changed since it was searched rejects the set; the
            // search runs again once it has (the state is observed).
            let marks = highlights.clone();
            let text = state.update(cx, |s, cx| {
                (s.set_range_highlights(highlights, cx).ok()).map(|()| s.rendered_text())
            });
            if let Some(text) = text {
                let id = state.entity_id();
                painted.insert(id, (state.clone(), found::keep(id, text, marks, cx)));
            }
        }
        for (id, (state, _)) in &finder.painted {
            if !painted.contains_key(id) {
                state.update(cx, |s, cx| s.clear_range_highlights(cx));
            }
        }
        // A text that is read anew before its match was scrolled to: the match still is.
        let asked = (finder.painted.values()).find_map(|(_, found)| found.still_to_show());
        finder.painted = painted;
        if let Some(asked) = asked
            && let Some((found, range)) = finder.current_found()
        {
            found.show(range, asked, self.covered(), cx);
        }
        found::tidy(cx);
        let mut painted_rows = HashSet::new();
        // A question drawn another way (Markdown or plain text) may change
        // height: measured again before a match is revealed in it.
        let mut redrawn = vec![];
        for (row, ranges) in questions {
            if let Some(RowView::User(view)) = self.rows.get(&row) {
                if view.update(cx, |r, cx| r.set_find_highlights(ranges, cx)) {
                    redrawn.push(row.clone());
                }
                painted_rows.insert(row);
            }
        }
        for row in &finder.painted_rows {
            if !painted_rows.contains(row)
                && let Some(RowView::User(view)) = self.rows.get(row)
                && view.update(cx, |r, cx| r.set_find_highlights(vec![], cx))
            {
                redrawn.push(row.clone());
            }
        }
        for row in &redrawn {
            self.remeasure_row(row);
        }
        finder.painted_rows = painted_rows;
        self.find = Some(finder);
    }

    fn covered(&self) -> (Pixels, Pixels) {
        (px(self.top_inset), px(self.bottom_inset()))
    }

    /// The person moves the view: it goes to no match any more.
    pub(super) fn let_go_of_match(&self) {
        for (_, found) in self.find.iter().flat_map(|finder| finder.painted.values()) {
            found.let_go();
        }
    }

    /// Scrolls the current match into view: its row, then its line.
    fn reveal_match(&mut self, cx: &mut Context<Self>) {
        let Some(finder) = &self.find else {
            return;
        };
        let Some(m) = finder.current.and_then(|i| finder.matches.get(i)).cloned() else {
            return;
        };
        let Some(ix) = self.keys.iter().position(|k| *k == m.row) else {
            return;
        };
        let state = match &m.part {
            FindPart::Answer(part) => finder.states.get(&(m.row.clone(), part.clone())).cloned(),
            FindPart::Question => None,
        };
        let found = finder.current_found();
        self.stop_following();
        if let Some((found, range)) = found {
            let now = cx.background_executor().now();
            found.show(range, now, self.covered(), cx);
        }
        // Measured once is not on screen: a row below or above the view
        // comes in first.
        let shown = self.on_screen(ix);
        match (&state, shown) {
            // On screen: the answer scrolls to the line itself.
            (Some(_), true) => {}
            (None, true) => self.list.scroll_to_reveal_item(ix),
            // Off screen: its row comes in first.
            (_, false) => self.list.scroll_to(ListOffset {
                item_ix: ix,
                offset_in_item: px(0.),
            }),
        }
        if let Some(state) = state {
            // Every chunk of the answer laid out while it reveals: a chunk
            // held far from the view (`LazyChunk`) could not scroll to it.
            if let Some(RowView::Assistant(view)) = self.rows.get(&m.row) {
                view.update(cx, |r, cx| r.reveal_text(cx));
            }
            let range = m.range.clone();
            let _ = state.update(cx, |s, cx| s.reveal_range(range, cx));
        }
        cx.notify();
    }
}

#[cfg(test)]
mod tests {
    use conduit_components::theme::{DesignPrefs, install};
    use conduit_protocol::{
        ChatDetail, ChatMessageDto, ChatResult, ChatSummary, Event, MessageBlockDto,
        MessageBlockKind, TurnBlocks, methods,
    };
    use gpui_kit::{AppContext as _, InputEvent as _, ParentElement as _, Styled as _};
    use gpui_kit::{TestAppContext, VisualTestContext, div, point, size};

    use super::*;
    use crate::l10n::L10n;
    use crate::stores::chat::{ChatStore, Subscribe, empty_block};
    use crate::stores::rpc::fake::FakeDaemon;
    use crate::views::chat::rows::{RowHost, RowSink};

    fn message(id: &str, role: &str, content: &str) -> ChatMessageDto {
        ChatMessageDto {
            open_web_ui_links: false,
            context_summary: None,
            artifacts: vec![],
            sibling_ids: vec![],
            parent_id: None,
            slot: None,
            merged: None,
            answer: None,
            question_actions: None,
            author_name: None,
            retry_without_effort: false,
            comparison: vec![],
            mergeable_ids: vec![],
            id: id.into(),
            role: role.into(),
            content: content.into(),
            shown_text: None,
            timestamp_ms: 1,
            model: (role == "assistant").then(|| "m".into()),
            model_name: None,
            streaming: false,
            error_code: None,
            versions: vec![],
            sources: vec![],
            usage: None,
            rating: None,
            files: vec![],
            // The daemon sends an answer's text as a text block.
            blocks: if role == "assistant" && !content.is_empty() {
                vec![MessageBlockDto {
                    markdown: Some(content.into()),
                    ..empty_block(MessageBlockKind::Text)
                }]
            } else {
                vec![]
            },
            queued: None,
            held: false,
            question_ran_out: false,
            server_rows: vec![],
            server_written: None,
            answer_parts: None,
            regenerate_from: None,
            time_line_ms: None,
            hidden: false,
        }
    }

    /// `messages` open in a transcript, drawn once.
    fn open(
        messages: Vec<ChatMessageDto>,
        cx: &mut TestAppContext,
    ) -> (
        Entity<ChatStore>,
        Entity<Transcript>,
        &mut VisualTestContext,
    ) {
        let (store, transcript) = transcript_for(messages, cx);
        let cx = cx.add_empty_window();
        draw(&transcript, cx);
        (store, transcript, cx)
    }

    /// The store and transcript for `messages`, in no window yet.
    fn transcript_for(
        messages: Vec<ChatMessageDto>,
        cx: &mut TestAppContext,
    ) -> (Entity<ChatStore>, Entity<Transcript>) {
        cx.update(|cx| {
            gpui_kit::init(cx);
            install(
                ConduitTheme::new("conduit", false, DesignPrefs::default(), gpui_kit::black()),
                cx,
            );
            cx.set_global(L10n::new("en"));
            cx.set_global(conduit_components::Strings::default());
        });
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ChatsGet>(ChatResult {
            chat: Some(ChatDetail {
                shared_link: None,
                has_older: false,
                hermes: None,
                abilities: Default::default(),
                temporary: false,
                share_id: None,
                read_only: false,
                summary: ChatSummary {
                    unread: false,
                    on_device: false,
                    answering: false,
                    awaiting_approval: false,
                    read_only: false,
                    stored_title: None,
                    id: "c1".into(),
                    title: "A chat".into(),
                    updated_at_ms: 1,
                    pinned: false,
                    archived: false,
                    folder_id: None,
                    model: None,
                    tags: vec![],
                    shared: false,
                    menu: Default::default(),
                },
                messages,
                system_prompt: None,
                tasks: vec![],
            }),
        });
        let subscribe: Subscribe = Rc::new(|_, _| {});
        let rpc = daemon.rpc();
        let store = cx.new(|cx| ChatStore::new(rpc, subscribe, "c1".into(), cx));
        cx.run_until_parked();
        let host = RowHost {
            store: store.downgrade(),
            pane: RowSink::None,
            server_id: None,
            composer: None,
        };
        let transcript = cx.new(|cx| Transcript::new(store.clone(), host, cx));
        (store, transcript)
    }

    /// A window whose root holds the transcript 400 pt tall: its own frames
    /// build the accessibility tree.
    struct Pane(Entity<Transcript>);

    impl gpui_kit::Render for Pane {
        fn render(
            &mut self,
            _: &mut gpui_kit::Window,
            _: &mut gpui_kit::Context<Self>,
        ) -> impl gpui_kit::IntoElement {
            div()
                .w(px(800.))
                .h(px(400.))
                .flex()
                .flex_col()
                .child(self.0.clone())
        }
    }

    /// Typing a search that finds a match partway down a long answer, with
    /// an assistive client on, reveals the match (the list lays its rows out
    /// again, scrolled) without pushing the answer's accessibility nodes
    /// twice: a debug build panicked ("Duplicate a11y node id"), a release
    /// build dropped them (gpui-pre patch 8).
    #[gpui_kit::test]
    fn a_match_partway_down_a_long_answer_is_revealed_with_accessibility_on(
        cx: &mut TestAppContext,
    ) {
        let text = (1..=60)
            .map(|i| {
                if i == 30 {
                    format!("Paragraph {i} hides the needle in the middle.")
                } else {
                    format!("Paragraph {i}: plain words about tides and harbours.")
                }
            })
            .collect::<Vec<_>>()
            .join("\n\n");
        let (_, transcript) = transcript_for(
            vec![
                message("u1", "user", "Tell me about tides."),
                message("a1", "assistant", &text),
            ],
            cx,
        );
        let pane = Pane(transcript.clone());
        let (_, cx) = cx.add_window_view(move |_, _| pane);
        cx.update(|window, _| window.simulate_a11y_activation());
        let frames = |cx: &mut VisualTestContext| {
            for _ in 0..3 {
                cx.run_until_parked();
                cx.update(|window, cx| window.draw(cx).clear(cx));
            }
        };
        frames(cx);
        transcript.update(cx, |t, cx| t.set_find(Some("needle".into()), cx));
        frames(cx);
        assert_eq!(
            transcript.read_with(cx, |t, _| t.find_status()),
            Some((Some(1), 1)),
            "the match is found and current"
        );
    }

    /// `messages` in a window of their own, drawn.
    fn painted(
        messages: Vec<ChatMessageDto>,
        cx: &mut TestAppContext,
    ) -> (Entity<Transcript>, &mut VisualTestContext) {
        let (_, transcript) = transcript_for(messages, cx);
        let pane = Pane(transcript.clone());
        let (_, cx) = cx.add_window_view(move |_, _| pane);
        frames(cx);
        (transcript, cx)
    }

    fn frames(cx: &mut VisualTestContext) {
        for _ in 0..4 {
            cx.run_until_parked();
            cx.update(|window, cx| window.draw(cx).clear(cx));
        }
    }

    /// The fills of the current match, and of another one.
    const STRONG: &str = "fill-0.30";
    const SOFT: &str = "fill-0.10";

    /// What stands in the text as an element is marked like a word, and no more once
    /// Find closes.
    #[gpui_kit::test]
    fn a_match_in_an_element_of_the_text_is_marked(cx: &mut TestAppContext) {
        let text = "- Mooring:\n  > [!NOTE]  \n  > Double the lines.\n\nRead \
            [guide.pdf](https://docs.example.org/guide.pdf) and $\\alpha$ first \
            [7](conduit-cite:7). Take note.";
        let (transcript, cx) = painted(vec![message("a1", "assistant", text)], cx);
        let find = |query: Option<&str>, cx: &mut VisualTestContext| {
            let query = query.map(str::to_string);
            transcript.update(cx, |t, cx| t.set_find(query, cx));
            frames(cx);
            transcript.read_with(cx, |t, _| t.find_status())
        };
        for query in ["guide", "alpha", "7"] {
            assert_eq!(find(Some(query), cx), Some((Some(1), 1)), "{query}");
            let mark = cx.debug_bounds(STRONG).expect(query).size;
            assert!(mark.width > px(4.) && mark.height > px(4.), "{query}");
        }
        // The title, then the word.
        assert_eq!(find(Some("note"), cx), Some((Some(1), 2)));
        assert!(cx.debug_bounds(STRONG).is_some());
        transcript.update(cx, |t, cx| t.find_step(true, cx));
        frames(cx);
        assert!(cx.debug_bounds(STRONG).is_none() && cx.debug_bounds(SOFT).is_some());
        assert_eq!(cx.update(|_, cx| found::kept(cx)), 1);
        find(None, cx);
        assert!(cx.debug_bounds(STRONG).is_none() && cx.debug_bounds(SOFT).is_none());
        assert_eq!(cx.update(|_, cx| found::kept(cx)), 0);
    }

    /// A note's title far down is brought into view, with its mark.
    #[gpui_kit::test]
    fn a_match_in_a_title_far_down_is_scrolled_to(cx: &mut TestAppContext) {
        let plain = |n: usize| format!("Paragraph {n}: plain words about harbours.\n\n").repeat(30);
        for (note, searched_again) in [
            ("> [!TIP]  \n  > Double the lines.", false),
            ("> [!TIP]  \n  > Double the lines.", true),
            ("> [!TIP]", false),
        ] {
            let text = format!("{}- Mooring:\n  {note}\n\n{}", plain(1), plain(2));
            let (transcript, cx) = painted(vec![message("a1", "assistant", &text)], cx);
            transcript.update(cx, |t, cx| {
                t.set_find(Some("tip".into()), cx);
                if searched_again {
                    t.find_rows_changed();
                }
            });
            frames(cx);
            let mark = cx.debug_bounds(STRONG).expect("a mark");
            assert!(mark.top() >= px(0.), "{note}: {mark:?}");
            assert!(mark.bottom() <= px(400.), "{note}: {mark:?}");
            // Once: the person scrolls away.
            let list = transcript.read_with(cx, |t, _| t.list_state().clone());
            list.scroll_to(ListOffset {
                item_ix: 0,
                offset_in_item: px(0.),
            });
            transcript.update(cx, |_, cx| cx.notify());
            frames(cx);
            assert_eq!(list.logical_scroll_top().offset_in_item, px(0.), "{note}");
        }
    }

    /// The answer's height with `text`, and Find for "zephyr" in it, which moves nothing.
    fn finds_zephyr<'a>(
        text: &str,
        cx: &'a mut TestAppContext,
    ) -> (Pixels, Entity<Transcript>, &'a mut VisualTestContext) {
        let (transcript, cx) = painted(vec![message("a1", "assistant", text)], cx);
        let height = |cx: &mut VisualTestContext| {
            let answer = cx.debug_bounds("answer-text-a1").expect("the answer");
            answer.size.height
        };
        let before = height(cx);
        transcript.update(cx, |t, cx| t.set_find(Some("zephyr".into()), cx));
        frames(cx);
        let status = transcript.read_with(cx, |t, _| t.find_status());
        assert_eq!(status, Some((Some(1), 1)), "{text}");
        assert_eq!(height(cx), before, "{text}");
        (before, transcript, cx)
    }

    /// The words of a formula that can't be drawn take the same room with a match in
    /// them.
    #[gpui_kit::test]
    fn a_match_in_words_that_are_no_element_moves_nothing(cx: &mut TestAppContext) {
        let long = "the lamps along the quay ".repeat(12);
        finds_zephyr(&format!("Read $\\frac{{{long} zephyr$ first."), cx);
    }

    /// What stands on a line of its own, and a picture in one, is marked and brought into
    /// view, too.
    #[gpui_kit::test]
    fn a_match_in_a_block_or_a_picture_is_marked(cx: &mut TestAppContext) {
        let far = "Plain words about harbours.\n\n".repeat(30);
        for text in [
            "$$\nzephyr + 1\n$$",
            "$$\n\\frac{zephyr\n$$",
            "![Zephyr](https://pics.example.org/a.png)",
            "![Quay](https://pics.example.org/a.png)\n![Zephyr](https://pics.example.org/b.png)",
            "See ![Zephyr](https://pics.example.org/a.png) here.",
            "[Zephyr](https://docs.example.org/guide.pdf)",
            "```mermaid\ngraph LR\n  zephyr --> quay\n```",
        ] {
            let (.., cx) = finds_zephyr(&format!("First.\n\n{text}\n\nLast."), cx);
            let mark = cx.debug_bounds(STRONG).expect(text).size;
            assert!(mark.width > px(4.) && mark.height > px(4.), "{text}");
            assert!(cx.debug_bounds(SOFT).is_none(), "{text}");

            let text = format!("{far}{text}\n\n{far}");
            let (transcript, cx) = painted(vec![message("a1", "assistant", &text)], cx);
            transcript.update(cx, |t, cx| t.set_find(Some("zephyr".into()), cx));
            frames(cx);
            let mark = cx.debug_bounds(STRONG).expect("a mark far down");
            let seen = mark.top() < px(400.) && mark.bottom() > px(0.);
            assert!(seen, "{text}: {mark:?}");
        }
    }

    /// A diagram taller than the view is brought in by its top, below the header, and the
    /// list rests there. A wheel turned before it does has the last word.
    #[gpui_kit::test]
    fn a_match_in_a_diagram_taller_than_the_view_is_scrolled_to_once(cx: &mut TestAppContext) {
        let far = "Plain words about harbours.\n\n".repeat(30);
        let steps: String = (0..40)
            .map(|n| format!("  quay_{n} --> quay_{}\n", n + 1))
            .collect();
        let text = format!("{far}```mermaid\ngraph TD\n{steps}  quay_40 --> zephyr\n```\n\n{far}");
        for turned in [false, true] {
            let (transcript, cx) = painted(vec![message("a1", "assistant", &text)], cx);
            transcript.update(cx, |t, cx| t.set_top_inset(88., cx));
            frames(cx);
            let list = transcript.read_with(cx, |t, _| t.list_state().clone());
            let at = || list.logical_scroll_top().offset_in_item;
            let frame = |cx: &mut VisualTestContext| {
                cx.run_until_parked();
                cx.update(|window, cx| window.draw(cx).clear(cx));
                at()
            };
            let find = |cx: &mut gpui_kit::App| {
                transcript.update(cx, |t, cx| t.set_find(Some("zephyr".into()), cx))
            };
            if turned {
                // Before the page is drawn, which would have it there already.
                let turned_to = cx.update(|window, cx| {
                    find(cx);
                    let wheel = gpui_kit::ScrollEvent {
                        position: point(px(400.), px(200.)),
                        delta: gpui_kit::ScrollDelta::Pixels(point(px(0.), px(-40.))),
                        ..Default::default()
                    };
                    window.dispatch_event(wheel.to_platform_input(), cx);
                    at()
                });
                assert!(turned_to > px(0.));
                let places: Vec<_> = (0..12).map(|_| frame(cx)).collect();
                assert!(places.iter().all(|at| *at == turned_to), "{places:?}");
                continue;
            }
            cx.update(|_, cx| find(cx));
            let places: Vec<_> = (0..12).map(|_| frame(cx)).collect();
            let mark = cx.debug_bounds(STRONG).expect("a mark");
            assert!(mark.size.height > px(400.), "{mark:?}");
            assert!(places[4..].iter().all(|at| *at == places[4]), "{places:?}");
            assert!(mark.top() > px(88.) && mark.top() < px(120.), "{mark:?}");
        }
    }

    /// A link to a PDF that nothing opens is words like any other: they wrap, and the
    /// text view has a place for each, on which it paints a match.
    #[gpui_kit::test]
    fn a_link_that_opens_nothing_is_words(cx: &mut TestAppContext) {
        let (line, ..) = finds_zephyr("Read [zephyr](guides/lamps.pdf) first.", cx);
        let long = "the lamps along the quay ".repeat(24);
        let text = format!("Read [Guide to {long} zephyr](guides/lamps.pdf) first.");
        let (height, transcript, cx) = finds_zephyr(&text, cx);
        // In one piece it takes three lines at most: what is before it, it, and the rest.
        assert!(height > line * 3., "{height}, a short answer is {line}");
        transcript.read_with(cx, |t, cx| {
            let finder = t.find.as_ref().expect("Find");
            let shown = finder.states.values().next().expect("a text").read(cx);
            let source = text.find("zephyr").expect("the word");
            let place = shown.rendered_text().range_for_source(source..source + 6);
            assert_eq!(place.as_ref(), Some(&finder.matches[0].range));
        });
    }

    /// A line deep in a long block of code is brought into view, once.
    #[gpui_kit::test]
    fn a_match_in_code_is_scrolled_to(cx: &mut TestAppContext) {
        const LINES: usize = 80;
        let code: Vec<String> = (0..LINES)
            .map(|n| {
                if n == 50 {
                    "let mooring = 2;".into()
                } else {
                    format!("let quay_{n} = 1;")
                }
            })
            .collect();
        let plain = "Plain words about harbours.\n\n".repeat(20);
        let text = format!("{plain}```rust\n{}\n```\n\n{plain}", code.join("\n"));
        let (transcript, cx) = painted(vec![message("a1", "assistant", &text)], cx);
        transcript.update(cx, |t, cx| t.set_find(Some("mooring".into()), cx));
        frames(cx);
        let status = transcript.read_with(cx, |t, _| t.find_status());
        assert_eq!(status, Some((Some(1), 1)));
        let block = cx.debug_bounds("code-card-text").expect("the code");
        let line = block.size.height / LINES as f32;
        let top = block.top() + line * 50.;
        assert!(
            top >= px(-1.) && top + line <= px(401.),
            "the line at {top}"
        );
        let list = transcript.read_with(cx, |t, _| t.list_state().clone());
        list.scroll_to(ListOffset {
            item_ix: 0,
            offset_in_item: px(0.),
        });
        transcript.update(cx, |_, cx| cx.notify());
        frames(cx);
        assert_eq!(list.logical_scroll_top().offset_in_item, px(0.));
    }

    /// The title of a note's card is found, before its words, also without any.
    #[gpui_kit::test]
    fn the_title_of_a_card_is_found(cx: &mut TestAppContext) {
        for (words, found) in [("A tip: double the lines.", 2), ("", 1)] {
            let card = MessageBlockDto {
                r#type: Some("tip".into()),
                markdown: Some(words.into()),
                ..empty_block(MessageBlockKind::Alert)
            };
            let answer = ChatMessageDto {
                blocks: vec![card],
                ..message("a1", "assistant", "")
            };
            let (_, transcript, cx) = open(vec![answer], cx);
            find(&transcript, Some("TIP"), cx);
            assert_eq!(status(&transcript, cx), Some((Some(1), found)));
            let first = transcript.read_with(cx, |t, _| t.find_matches()[0].clone());
            assert_eq!(first.part, FindPart::Answer("alert-title0".into()));
        }
    }

    /// Lays the transcript out 400 pt tall, then again once the text parsed
    /// off the main thread has landed.
    fn draw(transcript: &Entity<Transcript>, cx: &mut VisualTestContext) {
        for settle in [false, true, true] {
            if settle {
                cx.run_until_parked();
            }
            let view = transcript.clone();
            cx.draw(point(px(0.), px(0.)), size(px(800.), px(400.)), |_, _| {
                div().flex().flex_col().size_full().child(view)
            });
        }
    }

    fn find(transcript: &Entity<Transcript>, query: Option<&str>, cx: &mut VisualTestContext) {
        let query = query.map(str::to_string);
        transcript.update(cx, |t, cx| t.set_find(query, cx));
        draw(transcript, cx);
    }

    fn status(
        transcript: &Entity<Transcript>,
        cx: &mut VisualTestContext,
    ) -> Option<(Option<usize>, usize)> {
        transcript.read_with(cx, |t, _| t.find_status())
    }

    #[gpui_kit::test]
    fn finds_questions_and_answers_in_reading_order_and_wraps(cx: &mut TestAppContext) {
        let (_, transcript, cx) = open(
            vec![
                // Found as drawn, by the core's text for it.
                ChatMessageDto {
                    shown_text: Some("How far is the @moon?".into()),
                    ..message("u1", "user", "How far is the <@M:m|it>?")
                },
                message(
                    "a1",
                    "assistant",
                    "The moon is about 384,400 km away.\n\nThe **Moon** orbits once a month.",
                ),
            ],
            cx,
        );
        find(&transcript, Some("MOON"), cx);
        let matches = transcript.read_with(cx, |t, _| t.find_matches().to_vec());
        let parts: Vec<_> = matches.iter().map(|m| m.part.clone()).collect();
        assert_eq!(matches.len(), 3, "{matches:?}");
        assert_eq!(parts[0], FindPart::Question);
        assert!(matches!(parts[1], FindPart::Answer(_)));
        // Markdown is found as drawn: the bold "Moon", not "**Moon**".
        assert!(matches!(parts[2], FindPart::Answer(_)));
        assert_eq!(status(&transcript, cx), Some((Some(1), 3)));
        let step = |forward: bool, cx: &mut VisualTestContext| {
            transcript.update(cx, |t, cx| t.find_step(forward, cx));
            status(&transcript, cx).and_then(|s| s.0)
        };
        assert_eq!(step(true, cx), Some(2));
        assert_eq!(step(true, cx), Some(3));
        assert_eq!(step(true, cx), Some(1), "wraps to the first");
        assert_eq!(step(false, cx), Some(3), "and back to the last");

        find(&transcript, Some("mars"), cx);
        assert_eq!(status(&transcript, cx), Some((None, 0)));
        find(&transcript, Some(""), cx);
        assert_eq!(status(&transcript, cx), None, "nothing to find");
        find(&transcript, None, cx);
        assert_eq!(status(&transcript, cx), None);
        assert!(transcript.read_with(cx, |t, _| t.find_matches().is_empty()));
    }

    #[gpui_kit::test]
    fn finds_rows_never_drawn_and_scrolls_to_them(cx: &mut TestAppContext) {
        let mut messages = vec![message("u0", "user", "Where is the lighthouse needle?")];
        for i in 1..40 {
            messages.push(message(
                &format!("a{i}"),
                "assistant",
                &format!("Answer {i} of many, long enough to take a line."),
            ));
            messages.push(message(&format!("u{i}"), "user", &format!("Question {i}?")));
        }
        let (_, transcript, cx) = open(messages, cx);
        let list = transcript.read_with(cx, |t, _| t.list_state().clone());
        // A tall chat sits at its end: the first question is not laid out.
        assert!(list.bounds_for_item(0).is_none());
        find(&transcript, Some("needle"), cx);
        assert_eq!(status(&transcript, cx), Some((Some(1), 1)));
        draw(&transcript, cx);
        assert!(
            list.bounds_for_item(0).is_some(),
            "the current match's row is scrolled into view"
        );
        // Answers off screen are searched too.
        find(&transcript, Some("answer 3"), cx);
        let count = status(&transcript, cx).map(|s| s.1);
        // "Answer 3", "Answer 30" … "Answer 39".
        assert_eq!(count, Some(11));
    }

    #[gpui_kit::test]
    fn an_answer_measured_once_but_off_screen_is_scrolled_to(cx: &mut TestAppContext) {
        let mut messages = vec![
            message("u0", "user", "First question?"),
            message("a0", "assistant", "The haystack hides one needle here."),
        ];
        for i in 1..40 {
            messages.push(message(&format!("u{i}"), "user", &format!("Question {i}?")));
            messages.push(message(
                &format!("a{i}"),
                "assistant",
                &format!("Answer {i} of many, long enough to take a line."),
            ));
        }
        let (_, transcript, cx) = open(messages, cx);
        let list = transcript.read_with(cx, |t, _| t.list_state().clone());
        // Drawn at the top once (so measured), then back at the end.
        list.scroll_to(ListOffset {
            item_ix: 0,
            offset_in_item: px(0.),
        });
        draw(&transcript, cx);
        assert!(list.bounds_for_item(1).is_some());
        list.scroll_to(ListOffset {
            item_ix: 79,
            offset_in_item: px(0.),
        });
        draw(&transcript, cx);
        assert_eq!(list.item_is_above_viewport(1), Some(true));
        find(&transcript, Some("needle"), cx);
        draw(&transcript, cx);
        assert_eq!(
            list.item_is_above_viewport(1),
            Some(false),
            "the answer with the match is scrolled into view"
        );
    }

    fn long_chat() -> Vec<ChatMessageDto> {
        let mut messages = vec![message("u0", "user", "First question?")];
        for i in 1..40 {
            messages.push(message(
                &format!("a{i}"),
                "assistant",
                &format!("Answer {i} of many, long enough to take a line."),
            ));
            messages.push(message(&format!("u{i}"), "user", &format!("Question {i}?")));
        }
        messages
    }

    /// Where row `ix` lands on screen once Find reveals `query`'s match in
    /// it, the row having started 20 pt from the list's top (inside an
    /// `inset` the header and the Find bar float over).
    fn revealed_at(query: &str, ix: usize, inset: f32, cx: &mut TestAppContext) -> f32 {
        let (_, transcript, cx) = open(long_chat(), cx);
        transcript.update(cx, |t, cx| t.set_top_inset(inset, cx));
        draw(&transcript, cx);
        let list = transcript.read_with(cx, |t, _| t.list_state().clone());
        list.scroll_to(ListOffset {
            item_ix: ix,
            offset_in_item: px(inset - 20.),
        });
        draw(&transcript, cx);
        // `bounds_for_item` leaves the list's top padding out: on screen a
        // row is that much lower.
        let screen = |list: &gpui_kit::ListState| {
            f32::from(list.bounds_for_item(ix).expect("drawn").top()) + inset
        };
        assert!((screen(&list) - 20.).abs() < 1.);
        find(&transcript, Some(query), cx);
        assert_eq!(status(&transcript, cx), Some((Some(1), 1)));
        draw(&transcript, cx);
        draw(&transcript, cx);
        screen(&list)
    }

    /// Under the main window's header and the Find bar (both over the
    /// list's top inset, 88 = 48 + 40), a match is brought exactly to the
    /// inset's edge: a question's row lands on it; an answer's matched line
    /// does (moving the inset by 16 moves the row by exactly 16), however far
    /// into its row the line is.
    #[gpui_kit::test]
    fn a_match_under_the_header_and_find_bar_is_brought_below_them(cx: &mut TestAppContext) {
        // "Question 20?" (row 40).
        let question = revealed_at("question 20?", 40, 88., &mut cx.clone());
        assert!(
            (question - 88.).abs() < 0.5,
            "the question's row at {question}, not at the inset's edge (88)"
        );
        // "Answer 20 of many…" (row 39), its row still partly in view below
        // the inset (40, then 56), so Find scrolls to the matched line: the
        // line lands on the inset's edge, so the row moves with the edge.
        // (Under a deeper inset the whole row hides and Find brings the row
        // itself to the edge, as the question's above.)
        let at_40 = revealed_at("answer 20 of", 39, 40., &mut cx.clone());
        let at_56 = revealed_at("answer 20 of", 39, 56., &mut cx.clone());
        assert!(
            ((at_56 - at_40) - 16.).abs() < 0.5,
            "the answer's match does not land on the inset's edge: its row at {at_40} under 40, {at_56} under 56"
        );
        // The line is inside the row, near its top: the row sits just above
        // the edge, and came down from 20.
        assert!(at_56 <= 56. && at_56 > 20., "the answer's row at {at_56}");
    }

    /// Opening and closing the Find bar changes the inset under it; the
    /// row being read stays where it is on screen.
    #[gpui_kit::test]
    fn a_new_top_inset_keeps_the_reading_position(cx: &mut TestAppContext) {
        let (_, transcript, cx) = open(long_chat(), cx);
        transcript.update(cx, |t, cx| t.set_top_inset(48., cx));
        draw(&transcript, cx);
        let list = transcript.read_with(cx, |t, _| t.list_state().clone());
        list.scroll_to(ListOffset {
            item_ix: 30,
            offset_in_item: px(0.),
        });
        draw(&transcript, cx);
        // On screen: `bounds_for_item` leaves the top padding (the inset)
        // out.
        let at = |inset: f32| f32::from(list.bounds_for_item(31).expect("drawn").top()) + inset;
        let before = at(48.);
        for inset in [88., 48.] {
            transcript.update(cx, |t, cx| t.set_top_inset(inset, cx));
            draw(&transcript, cx);
            let now = at(inset);
            assert!(
                (now - before).abs() < 1.,
                "inset {inset}: the row jumped from {before} to {now}"
            );
        }
    }

    /// The inset changes by the Find bar's height when the top row has less
    /// than that scrolled out (closing) or left in view (opening): the
    /// difference carries into the next row over, and what is read stays
    /// exactly where it was.
    #[gpui_kit::test]
    fn a_new_top_inset_across_a_row_boundary_keeps_the_reading_position(cx: &mut TestAppContext) {
        let (_, transcript, cx) = open(long_chat(), cx);
        let list = transcript.read_with(cx, |t, _| t.list_state().clone());
        let height = |ix: usize| {
            let b = list.bounds_for_item(ix).expect("drawn");
            f32::from(b.bottom() - b.top())
        };
        // On screen: `bounds_for_item` leaves the top padding (the inset)
        // out.
        let at = |inset: f32| f32::from(list.bounds_for_item(31).expect("drawn").top()) + inset;
        for (from, to, offset) in [
            // Closing: row 30 has only 10 scrolled out.
            (88., 48., None),
            // Opening: row 30 is 10 from its end.
            (48., 88., Some(10.)),
        ] {
            transcript.update(cx, |t, cx| t.set_top_inset(from, cx));
            draw(&transcript, cx);
            list.scroll_to(ListOffset {
                item_ix: 30,
                offset_in_item: px(0.),
            });
            draw(&transcript, cx);
            let into = match offset {
                None => 10.,
                Some(left) => height(30) - left,
            };
            list.scroll_to(ListOffset {
                item_ix: 30,
                offset_in_item: px(into),
            });
            draw(&transcript, cx);
            let before = at(from);
            transcript.update(cx, |t, cx| t.set_top_inset(to, cx));
            draw(&transcript, cx);
            let now = at(to);
            assert!(
                (now - before).abs() < 1.,
                "{from} -> {to}: the row moved from {before} to {now}"
            );
        }
    }

    #[gpui_kit::test]
    fn an_answer_streaming_in_is_searched_as_it_grows(cx: &mut TestAppContext) {
        let (store, transcript, cx) = open(
            vec![
                message("u1", "user", "Tell me about tides."),
                message("a1", "assistant", ""),
            ],
            cx,
        );
        find(&transcript, Some("high water"), cx);
        assert_eq!(status(&transcript, cx), Some((None, 0)));
        for lines in [1, 3] {
            let text = (1..=lines)
                .map(|i| format!("High water number {i}."))
                .collect::<Vec<_>>()
                .join("\n\n");
            store.update(cx, |s, cx| {
                s.on_event(
                    &Event::TurnBlocks(TurnBlocks {
                        open_web_ui_links: None,
                        artifacts: vec![],
                        chat_id: "c1".into(),
                        message_id: "a1".into(),
                        blocks: vec![MessageBlockDto {
                            markdown: Some(text),
                            ..empty_block(MessageBlockKind::Text)
                        }],
                        tasks: None,
                        change: None,
                    }),
                    cx,
                )
            });
            // The new words are released over the next frames (a steady
            // pace), and searched as they show.
            for _ in 0..20 {
                cx.executor()
                    .advance_clock(std::time::Duration::from_millis(16));
                draw(&transcript, cx);
            }
            assert_eq!(
                status(&transcript, cx).map(|s| s.1),
                Some(lines),
                "{lines} lines"
            );
        }
        // The first match became current as it arrived, and stays so.
        assert_eq!(status(&transcript, cx).and_then(|s| s.0), Some(1));
    }

    fn found<'a>(haystack: &'a str, needle: &str) -> Vec<&'a str> {
        find_ranges(haystack, needle)
            .into_iter()
            .map(|r| &haystack[r])
            .collect()
    }

    #[test]
    fn matches_ignore_case_and_never_overlap() {
        assert_eq!(
            found("Tide, tide and TIDE.", "tide"),
            ["Tide", "tide", "TIDE"]
        );
        assert_eq!(found("aaaa", "aa"), ["aa", "aa"]);
        for needle in ["pier at", "pier\nat"] {
            assert_eq!(found("the pier\nat noon", needle), ["pier\nat"]);
        }
        assert!(found("moon", "").is_empty());
        assert!(found("moon", "sun").is_empty());
        assert!(found("", "x").is_empty());
    }

    #[test]
    fn ranges_land_on_character_boundaries() {
        let text = "Größe und GRÖSSE · Überblick über Ü";
        assert_eq!(found(text, "über"), ["Über", "über"]);
        assert_eq!(found(text, "größe"), ["Größe"]);
        // A character that folds to two keeps its own bytes.
        let dotted = "İstanbul";
        for r in find_ranges(dotted, "i") {
            assert!(dotted.is_char_boundary(r.start) && dotted.is_char_boundary(r.end));
        }
        assert_eq!(found("日本語のテキスト", "テキ"), ["テキ"]);
    }

    #[test]
    fn the_current_match_paints_stronger() {
        for dark in [false, true] {
            let t = ConduitTheme::new(
                "conduit",
                dark,
                conduit_components::theme::DesignPrefs::default(),
                gpui_kit::black(),
            );
            let (soft, strong) = find_fills(&t);
            assert!(strong.a > soft.a * 2.);
        }
    }
}
