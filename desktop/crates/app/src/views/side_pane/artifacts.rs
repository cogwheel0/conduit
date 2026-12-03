//! Which artifact the side pane shows: one of the chat's artifacts as the
//! window shows the chat (its versions, stepped with the arrows), or one
//! block that is not part of any (a diagram, a chart, a page in an answer
//! that makes none of its own).
//!
//! The rules follow Open WebUI's Artifacts panel (`Artifacts.svelte`,
//! `updateContents` and the `selection` block): a new artifact is shown as
//! it arrives, a shorter list keeps the place as far as it can, and a
//! block's Preview shows the artifact that holds its code.

use conduit_protocol::ArtifactKindDto;

use crate::stores::chat::ShownArtifact;
use crate::views::chat::preview::PreviewKind;

/// A code block shown on its own.
#[derive(Clone, Debug, PartialEq)]
pub struct Block {
    /// The row it is in ([`crate::stores::chat::ChatStore::row_key`]).
    pub key: String,
    pub kind: PreviewKind,
    pub lang: String,
    pub code: String,
}

/// What the pane shows.
#[derive(Clone, Debug, PartialEq)]
pub enum Showing {
    /// The chat has no artifact and no block was asked for.
    Nothing,
    /// The chat's artifact at this index.
    Artifact(usize),
    Block(Block),
}

/// The pane's place among the chat's artifacts.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Selection {
    index: usize,
    /// How many artifacts the chat had when last looked at.
    len: usize,
    block: Option<Block>,
}

impl Selection {
    /// Follows the chat's artifacts, now `entries`: a longer list shows its
    /// newest (and leaves a block shown on its own), a shorter one keeps
    /// the place or its last. A block shown on its own stays only while
    /// `on_screen` says its row still shows it (another version shown, an
    /// edit or a deletion takes it away).
    pub fn sync(&mut self, entries: &[ShownArtifact], mut on_screen: impl FnMut(&Block) -> bool) {
        let len = entries.len();
        if len > self.len {
            self.index = len - 1;
            self.block = None;
        } else if len == 0 {
            self.index = 0;
        } else if self.index >= len {
            self.index = len - 1;
        }
        self.len = len;
        if self.block.as_ref().is_some_and(|b| !on_screen(b)) {
            self.block = None;
        }
    }

    pub fn showing(&self) -> Showing {
        match &self.block {
            Some(b) => Showing::Block(b.clone()),
            None if self.len == 0 => Showing::Nothing,
            None => Showing::Artifact(self.index),
        }
    }

    /// The artifact the arrows stand on (none while a block shows).
    pub fn index(&self) -> Option<usize> {
        (self.block.is_none() && self.len > 0).then_some(self.index)
    }

    /// The arrows: one artifact back (`-1`) or on (`1`), within the list.
    /// From a block shown on its own, they start at the newest.
    pub fn step(&mut self, by: isize) {
        if self.len == 0 {
            return;
        }
        if self.block.take().is_some() {
            self.index = self.len - 1;
            return;
        }
        self.index = self.index.saturating_add_signed(by).min(self.len - 1);
    }

    /// Preview on a block in row `key`: the artifact of that row holding
    /// its code, else the block on its own.
    pub fn show_block(&mut self, entries: &[ShownArtifact], block: Block) {
        self.len = entries.len();
        let code = block.code.trim();
        let holds = |e: &ShownArtifact| {
            e.key == block.key
                && !code.is_empty()
                && match e.artifact.kind {
                    ArtifactKindDto::Html => e.artifact.content.contains(code),
                    ArtifactKindDto::Svg => e.artifact.content.trim() == code,
                    ArtifactKindDto::Unknown => false,
                }
        };
        match entries.iter().position(holds) {
            Some(at) => {
                self.index = at;
                self.block = None;
            }
            None => self.block = Some(block),
        }
    }

    /// The newest artifact of the answer `key` stands for (one that just
    /// completed a page), else the chat's newest.
    pub fn show_newest_of(&mut self, entries: &[ShownArtifact], key: &str) {
        let at = entries.iter().rposition(|e| e.key == key);
        self.reset(entries.len());
        if let Some(at) = at {
            self.index = at;
        }
    }

    /// Back to the newest artifact of a chat with `len` of them (another
    /// chat in front: nothing of the last one stays).
    pub fn reset(&mut self, len: usize) {
        *self = Self {
            index: len.saturating_sub(1),
            len,
            block: None,
        };
    }
}

#[cfg(test)]
mod tests {
    use conduit_protocol::ArtifactDto;

    use super::*;

    fn page(key: &str, content: &str) -> ShownArtifact {
        ShownArtifact {
            key: key.into(),
            artifact: ArtifactDto {
                kind: ArtifactKindDto::Html,
                content: content.into(),
            },
        }
    }

    fn block(key: &str, code: &str) -> Block {
        Block {
            key: key.into(),
            kind: PreviewKind::Html,
            lang: "html".into(),
            code: code.into(),
        }
    }

    #[test]
    fn a_new_artifact_is_shown_as_it_arrives_and_a_shorter_list_keeps_the_place() {
        let mut s = Selection::default();
        let rows = |_: &Block| true;
        let mut list = vec![page("a1", "<p>one</p>")];
        s.sync(&list, rows);
        assert_eq!(s.showing(), Showing::Artifact(0));
        list.push(page("a2", "<p>two</p>"));
        list.push(page("a3", "<p>three</p>"));
        s.sync(&list, rows);
        assert_eq!(s.showing(), Showing::Artifact(2));
        s.step(-1);
        s.step(-1);
        s.step(-1);
        assert_eq!(s.index(), Some(0));
        // The same list again (a token streamed): the place holds.
        s.sync(&list, rows);
        assert_eq!(s.index(), Some(0));
        // The answer shown last went (deleted, another version shown).
        s.step(1);
        s.step(1);
        list.pop();
        s.sync(&list, rows);
        assert_eq!(s.index(), Some(1));
        list.clear();
        s.sync(&list, rows);
        assert_eq!(s.showing(), Showing::Nothing);
    }

    #[test]
    fn preview_shows_the_artifact_of_its_own_row_that_holds_the_code() {
        let list = vec![
            page("a1", "<body><p>same</p></body>"),
            page("a2", "<body><p>same</p></body>"),
            page("a2", "<body><b>other</b></body>"),
        ];
        let mut s = Selection::default();
        s.sync(&list, |_| true);
        s.show_block(&list, block("a2", "<p>same</p>\n"));
        assert_eq!(s.showing(), Showing::Artifact(1));
        s.show_block(&list, block("a1", "<p>same</p>"));
        assert_eq!(s.showing(), Showing::Artifact(0));
        // A diagram, or code no artifact holds: on its own, until the
        // arrows go back to the artifacts.
        let mermaid = block("a2", "graph TD; A-->B");
        s.show_block(&list, mermaid.clone());
        assert_eq!(s.showing(), Showing::Block(mermaid));
        assert_eq!(s.index(), None);
        s.step(-1);
        assert_eq!(s.showing(), Showing::Artifact(2));
    }

    #[test]
    fn a_block_goes_with_its_row_and_a_new_artifact_replaces_it() {
        let list = vec![page("a1", "<p>one</p>")];
        let mut s = Selection::default();
        s.sync(&list, |_| true);
        s.show_block(&list, block("a1", "graph TD; A-->B"));
        // The answer was deleted.
        s.sync(&list, |b: &Block| b.key != "a1");
        assert_eq!(s.showing(), Showing::Artifact(0));
        s.show_block(&list, block("a1", "graph TD; A-->B"));
        let longer = vec![page("a1", "<p>one</p>"), page("a2", "<p>two</p>")];
        s.sync(&longer, |_| true);
        assert_eq!(s.showing(), Showing::Artifact(1));
    }
}
