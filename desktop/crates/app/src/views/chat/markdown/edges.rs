//! The room between two texts that are one answer: a long one is cut into pieces
//! ([`super::stable_chunks`]), and Hermes stores a message for each step. Each is
//! drawn on its own, and Kit gives a heading or a rule its room only where
//! something stands beside it in the same text. This is that room, so that a cut
//! moves nothing.

use conduit_components::theme::PARAGRAPH_GAP;

use super::Fences;

/// What a text begins or ends with, as far as it has a room of its own.
#[derive(Clone, Copy, Debug, PartialEq)]
enum Edge {
    Heading(u8),
    Rule,
    Other,
}

/// The room between `above` and `below`, at a text size of `body`, as Kit has it
/// between the same blocks of one text (`BlockNode::render` in gpui-base's
/// `text/node.rs`; the transcript's `parts` tests hold the two together).
pub fn room_between_texts(above: &str, below: &str, body: f32) -> f32 {
    let rule = body * 1.6;
    let (above, below) = (end_of(above), start_of(below));
    let under = match above {
        Edge::Heading(level) => heading(level, body).0 * 0.35,
        Edge::Rule => rule,
        Edge::Other => PARAGRAPH_GAP,
    };
    let over = match (above, below) {
        (_, Edge::Other) => 0.,
        (Edge::Heading(_), Edge::Heading(level)) => heading(level, body).0 * 0.25,
        (_, Edge::Heading(level)) => {
            let (size, section) = heading(level, body);
            (size * section - under).max(0.)
        }
        (Edge::Rule, Edge::Rule) => 0.,
        (_, Edge::Rule) => (rule - under).max(0.),
    };
    under + over
}

/// A heading's size, and the room above its section by that size.
fn heading(level: u8, body: f32) -> (f32, f32) {
    let (scale, section) = match level {
        1 => (1.8, 1.1),
        2 => (4. / 3., 1.6),
        3 => (17. / 15., 1.4),
        4 => (1., 1.4),
        5 => (14. / 15., 1.4),
        _ => (13. / 15., 1.4),
    };
    (body * scale, section)
}

fn start_of(text: &str) -> Edge {
    let mut lines = text.lines().skip_while(|line| line.trim().is_empty());
    let Some(first) = lines.next() else {
        return Edge::Other;
    };
    if let Some(level) = hashes(first) {
        return Edge::Heading(level);
    }
    if is_rule(first) {
        return Edge::Rule;
    }
    if !is_words(first) {
        return Edge::Other;
    }
    // A heading by the line under it.
    lines
        .take_while(|line| !line.trim().is_empty())
        .find_map(|line| underline(line).or((!is_words(line)).then_some(0)))
        .filter(|level| *level > 0)
        .map_or(Edge::Other, Edge::Heading)
}

fn end_of(text: &str) -> Edge {
    let text = text.trim_end();
    let (before, last) = text.rsplit_once('\n').unwrap_or(("", text));
    let words_above = before.rsplit('\n').next().is_some_and(is_words);
    let edge = match (hashes(last), underline(last)) {
        (Some(level), _) => Edge::Heading(level),
        (_, Some(level)) if words_above => Edge::Heading(level),
        _ if is_rule(last) => Edge::Rule,
        _ => return Edge::Other,
    };
    // Only now: it reads the whole text.
    let mut fences = Fences::default();
    for line in before.split_inclusive('\n') {
        fences.read(line);
    }
    if fences.in_block() { Edge::Other } else { edge }
}

/// `line` without up to three spaces before it: with more it is code.
fn unindented(line: &str) -> Option<&str> {
    let text = line.trim_start_matches(' ');
    (line.len() - text.len() < 4 && !text.starts_with('\t')).then_some(text.trim_end())
}

fn hashes(line: &str) -> Option<u8> {
    let text = unindented(line)?;
    let level = text.bytes().take_while(|b| *b == b'#').count();
    let after = &text[level..];
    ((1..=6).contains(&level) && (after.is_empty() || after.starts_with([' ', '\t'])))
        .then_some(level as u8)
}

fn underline(line: &str) -> Option<u8> {
    let text = unindented(line).filter(|text| !text.is_empty())?;
    let only = |mark: u8| text.bytes().all(|b| b == mark);
    only(b'=').then_some(1).or(only(b'-').then_some(2))
}

fn is_rule(line: &str) -> bool {
    let Some(text) = unindented(line) else {
        return false;
    };
    let marks: Vec<u8> = text.bytes().filter(|b| !b" \t".contains(b)).collect();
    marks.len() >= 3 && b"-*_".contains(&marks[0]) && marks.iter().all(|b| *b == marks[0])
}

/// Whether `line` is a paragraph's: not blank, and no other block's beginning.
fn is_words(line: &str) -> bool {
    let Some(text) = unindented(line) else {
        return false;
    };
    !text.is_empty()
        && !text.starts_with(['>', '|', '<'])
        && !text.starts_with("```")
        && !text.starts_with("~~~")
        && !text.starts_with("$$")
        && hashes(line).is_none()
        && !is_rule(line)
        && !super::is_list_or_table(line)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_text_ends_and_begins_as_its_blocks_do() {
        for (text, start, end) in [
            ("Words", Edge::Other, Edge::Other),
            ("\n## Pier\n\nWords", Edge::Heading(2), Edge::Other),
            ("Words\n\n###### Pier\n", Edge::Other, Edge::Heading(6)),
            ("####### Pier", Edge::Other, Edge::Other),
            ("#Pier", Edge::Other, Edge::Other),
            ("    # Pier", Edge::Other, Edge::Other),
            ("Pier\n===\n\nWords", Edge::Heading(1), Edge::Other),
            ("Words\n\nPier\nTwo\n---", Edge::Other, Edge::Heading(2)),
            ("---\n\nWords\n\n* * *", Edge::Rule, Edge::Rule),
            ("Words\n\n---", Edge::Other, Edge::Rule),
            ("- lamp\n- bell", Edge::Other, Edge::Other),
            ("```sh\n# Pier", Edge::Other, Edge::Other),
            ("```sh\nls\n```\n# Pier", Edge::Other, Edge::Heading(1)),
        ] {
            assert_eq!((start_of(text), end_of(text)), (start, end), "{text:?}");
        }
    }
}
