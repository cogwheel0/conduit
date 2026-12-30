//! A draft's words with what was picked in them (`@`, `$`): people, channels and
//! skills, by their place. They are read as the words alone, and stored and joined
//! as both.

use std::ops::Deref;

use conduit_protocol::{ComposerMentionDto, MentionKind};

#[derive(Clone, Debug, Default, PartialEq)]
pub struct DraftWords {
    text: String,
    mentions: Vec<ComposerMentionDto>,
}

impl DraftWords {
    /// `text`, with those of `mentions` whose name stands at its place. Any other
    /// is text: a message names nothing that nobody picked.
    pub fn new(text: impl Into<String>, mentions: &[ComposerMentionDto]) -> Self {
        let text = text.into();
        let mut mentions = mentions.to_vec();
        if !mentions.is_empty() {
            let units: Vec<u16> = text.encode_utf16().collect();
            mentions.retain(|m| stands(&units, m));
        }
        Self { text, mentions }
    }

    pub fn mentions(&self) -> &[ComposerMentionDto] {
        &self.mentions
    }

    /// As a save has them: nothing where nothing is picked.
    pub(super) fn picked(&self) -> Option<Vec<ComposerMentionDto>> {
        (!self.mentions.is_empty()).then(|| self.mentions.clone())
    }

    pub fn into_parts(self) -> (String, Vec<ComposerMentionDto>) {
        (self.text, self.mentions)
    }

    /// `below` under these, a blank line between them.
    pub(super) fn above(self, below: Self) -> Self {
        match (self.trim().is_empty(), below.trim().is_empty()) {
            (true, _) => below,
            (_, true) => self,
            _ => {
                let head = format!("{}\n\n", self.text);
                let by = head.encode_utf16().count() as i64;
                let below_it = below.mentions.into_iter().map(|mut m| {
                    m.start += by;
                    m.end += by;
                    m
                });
                Self {
                    text: head + &below.text,
                    mentions: self.mentions.into_iter().chain(below_it).collect(),
                }
            }
        }
    }
}

fn stands(text: &[u16], mention: &ComposerMentionDto) -> bool {
    let (Ok(start), Ok(end)) = (usize::try_from(mention.start), usize::try_from(mention.end))
    else {
        return false;
    };
    let sigil = match mention.kind {
        MentionKind::Skill => '$',
        _ => '@',
    };
    let name = format!("{sigil}{}", mention.label);
    text.get(start..end)
        .is_some_and(|there| there.iter().copied().eq(name.encode_utf16()))
}

impl Deref for DraftWords {
    type Target = str;

    fn deref(&self) -> &str {
        &self.text
    }
}

impl From<&str> for DraftWords {
    fn from(text: &str) -> Self {
        Self::new(text, &[])
    }
}

impl From<String> for DraftWords {
    fn from(text: String) -> Self {
        Self::new(text, &[])
    }
}

impl PartialEq<str> for DraftWords {
    fn eq(&self, text: &str) -> bool {
        self.text == text
    }
}

impl PartialEq<&str> for DraftWords {
    fn eq(&self, text: &&str) -> bool {
        self.text == *text
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn skill(start: i64, end: i64) -> ComposerMentionDto {
        ComposerMentionDto {
            start,
            end,
            id: "tide-tables".into(),
            label: "Tides".into(),
            id_type: "M".into(),
            kind: MentionKind::Skill,
        }
    }

    /// Places are counted as the daemon counts, in UTF-16.
    #[test]
    fn a_name_that_is_not_at_its_place_is_text() {
        for (text, at, stays) in [
            ("Ask $Tides now", 4, true),
            ("🌊 $Tides", 3, true),
            ("🌊 $Tides", 2, false),
            ("Ask  $Tides now", 4, false),
            ("Ask $Tide now", 4, false),
            ("", 0, false),
        ] {
            let words = DraftWords::new(text, &[skill(at, at + 6)]);
            assert_eq!(!words.mentions().is_empty(), stays, "{text}");
        }
        assert!(
            DraftWords::new("$Tides", &[skill(-1, 5)])
                .mentions()
                .is_empty()
        );
    }

    #[test]
    fn a_name_below_other_words_moves_with_its_own() {
        let named = || DraftWords::new("$Tides", &[skill(0, 6)]);
        let both = named().above(named());
        assert_eq!(both, "$Tides\n\n$Tides");
        assert_eq!(both.mentions(), [skill(0, 6), skill(8, 14)]);
        let below = DraftWords::from("🌊").above(named());
        assert_eq!(below.mentions(), [skill(4, 10)]);
        assert_eq!(DraftWords::from(" ").above(named()), named());
    }
}
