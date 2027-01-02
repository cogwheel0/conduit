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
    /// `text`, with those of `mentions` whose name stands at its place, in that
    /// order; of two that overlap the first. Any other is text: a message names
    /// nothing that nobody picked. The daemon's `DraftMentions` has the same rule
    /// (`draft_mentions.json`).
    pub fn new(text: impl Into<String>, mentions: &[ComposerMentionDto]) -> Self {
        let text = text.into();
        let mut mentions = mentions.to_vec();
        if !mentions.is_empty() {
            let units: Vec<u16> = text.encode_utf16().collect();
            mentions.sort_by_key(|m| (m.start, m.end));
            let mut from = 0;
            mentions.retain(|m| {
                let counts = m.start >= from && stands(&units, m);
                if counts {
                    from = m.end;
                }
                counts
            });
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

    /// What stands behind `start`, a blank line between them. None where these don't
    /// begin with it.
    pub(super) fn behind(&self, start: &str) -> Option<Self> {
        let rest = self.text.strip_prefix(start)?;
        if !rest.is_empty() && !start.is_empty() && !rest.starts_with("\n\n") {
            return None;
        }
        let rest = rest.trim_start_matches('\n');
        let before = &self.text[..self.text.len() - rest.len()];
        let by = before.encode_utf16().count() as i64;
        let picked = self.mentions.iter().cloned().map(|mut m| {
            m.start -= by;
            m.end -= by;
            m
        });
        Some(Self::new(rest, &picked.collect::<Vec<_>>()))
    }

    /// `below` under these, a blank line between them.
    pub fn above(self, below: Self) -> Self {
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

    /// What stands under `these`, if anything does ([`Self::above`]).
    pub(super) fn under(&self, these: &str) -> Option<Self> {
        let text = self.text.strip_prefix(these)?.trim_start();
        let head = &self.text[..self.text.len() - text.len()];
        let by = head.encode_utf16().count() as i64;
        let its = self.mentions.iter().filter(|m| m.start >= by);
        let mentions = its.cloned().map(|mut m| {
            m.start -= by;
            m.end -= by;
            m
        });
        (!text.is_empty()).then(|| Self {
            text: text.to_string(),
            mentions: mentions.collect(),
        })
    }
}

/// `text` as the daemon sends it to Open WebUI, each of `mentions` as its token. Its
/// `composerWireText` has the same rule (`mention_wire.json`).
pub fn wire_text(text: &str, mentions: &[ComposerMentionDto]) -> String {
    if mentions.is_empty() {
        return text.to_string();
    }
    let units: Vec<u16> = text.encode_utf16().collect();
    let mut places: Vec<(usize, usize, &ComposerMentionDto)> = (mentions.iter())
        .filter_map(|m| {
            let start = usize::try_from(m.start).ok()?;
            let end = usize::try_from(m.end).ok()?;
            (start < end && end <= units.len()).then_some((start, end, m))
        })
        .collect();
    places.sort_by_key(|(start, ..)| *start);
    let mut wire = String::new();
    let mut from = 0;
    for (start, end, m) in places {
        let start = start.max(from);
        if start >= end {
            continue;
        }
        wire += &String::from_utf16_lossy(&units[from..start]);
        wire += &match m.kind {
            MentionKind::Skill => format!("<${}|{}>", m.id, m.label),
            _ => format!("<@{}:{}|{}>", m.id_type, m.id, m.label),
        };
        from = end;
    }
    wire + &String::from_utf16_lossy(&units[from..])
}

fn stands(text: &[u16], mention: &ComposerMentionDto) -> bool {
    let (Ok(start), Ok(end)) = (usize::try_from(mention.start), usize::try_from(mention.end))
    else {
        return false;
    };
    if mention.label.is_empty() {
        return false;
    }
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
    use crate::shared_cases::{cases, same, str_at, verdict};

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

    const FILE: &str = "draft_mentions.json";

    #[test]
    fn the_shared_cases_of_what_stands() {
        let results = cases(FILE)
            .iter()
            .map(|case| {
                let fields = case.take(&["text", "mentions", "stands"]);
                let given: Vec<ComposerMentionDto> =
                    serde_json::from_value(fields["mentions"].clone()).expect("mentions");
                let stands = fields["stands"].as_array().expect("their places");
                let want: Vec<_> = (stands.iter())
                    .map(|at| given[at.as_u64().expect("an index") as usize].clone())
                    .collect();
                let words = DraftWords::new(str_at(fields, "text").expect("a text"), &given);
                (case.name.clone(), same(words.mentions().to_vec(), want))
            })
            .collect();
        verdict(FILE, results, &[]);
    }

    #[test]
    fn the_shared_cases_of_what_goes_out() {
        const FILE: &str = "mention_wire.json";
        let results = cases(FILE)
            .iter()
            .map(|case| {
                let fields = case.take(&["text", "mentions", "wire"]);
                let mentions: Vec<ComposerMentionDto> =
                    serde_json::from_value(fields["mentions"].clone()).expect("mentions");
                let got = wire_text(str_at(fields, "text").expect("a text"), &mentions);
                let want = str_at(fields, "wire").expect("a wire").to_string();
                (case.name.clone(), same(got, want))
            })
            .collect();
        verdict(FILE, results, &[]);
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
        for these in ["🌊", "$Tides", ""] {
            let both = DraftWords::new(these, &[skill(0, 6)]).above(named());
            assert_eq!(both.under(these), Some(named()), "{these:?}");
        }
        assert_eq!(named().under("$Tides"), None);
        assert_eq!(named().under("Rope"), None);
    }
}
