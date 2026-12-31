//! Where fenced code and display math begin and end in a message's markdown,
//! read line by line as CommonMark does: in list items and quotes too, whose
//! marks and indent are no part of the code.

/// Reads a text line by line, and says of each what it is to a fence.
#[derive(Clone, Debug, Default)]
pub struct Fences {
    /// The quotes and list items that are open, from the outside in.
    open: Vec<Container>,
    /// The last line was a paragraph's, which goes on in the next one wherever
    /// that begins.
    paragraph: bool,
    /// The last line was a list item's mark alone: a blank one ends that item.
    bare_item: bool,
    /// The marks that opened the code or the math the next line stands in.
    fence: Option<(u8, usize)>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Container {
    Quote,
    /// A list item, and how far its content is indented.
    Item(usize),
}

/// What a line is to the fences around it.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Line<'a> {
    Outside,
    Opening,
    /// Code: without the marks and the indent of where it stands, and its own
    /// indent. `closing` where it may still become the closing line.
    Code {
        text: &'a str,
        closing: bool,
    },
    Closing,
    /// A line of display math, its `$$` too.
    Math,
}

/// A place in a line, behind the marks of some containers. `base` is the column
/// their content begins at, which can be inside the tab at `offset`.
#[derive(Clone, Copy)]
struct Place {
    offset: usize,
    column: usize,
    base: usize,
}

impl Fences {
    /// Whether the next line stands in fenced code or display math.
    pub fn in_block(&self) -> bool {
        self.fence.is_some()
    }

    /// Whether it stands in display math.
    pub fn in_math(&self) -> bool {
        self.fence.is_some_and(|(mark, _)| mark == b'$')
    }

    /// Takes in the next line, with or without its end.
    pub fn read<'a>(&mut self, line: &'a str) -> Line<'a> {
        let line = line.trim_end_matches(['\n', '\r']);
        let (mut depth, mut place) = self.enter(line);
        if let Some((mark, run)) = self.fence {
            if depth == self.open.len() {
                let (indent, offset) = indent(line, place);
                let text = &line[offset..];
                let marks = marks(text, mark);
                let alone = indent < 4 && text[marks..].trim().is_empty();
                let closes = alone && marks >= run;
                if closes {
                    self.fence = None;
                }
                if mark == b'$' {
                    return Line::Math;
                }
                if closes {
                    return Line::Closing;
                }
                let closing = alone && marks > 0;
                return Line::Code { text, closing };
            }
            // Its container ends, and the code with it.
            self.fence = None;
            self.paragraph = false;
        }

        let mut bare_item = std::mem::take(&mut self.bare_item);
        // A paragraph goes on without the marks of what it stands in.
        let mut lazy = self.paragraph && depth < self.open.len();
        let interrupts = self.paragraph && !lazy;
        loop {
            let (indent, offset) = indent(line, place);
            let rest = &line[offset..];
            if rest.is_empty() {
                // An item goes on over a blank line, a quote without its mark
                // doesn't.
                self.leave(depth - usize::from(bare_item && depth == self.open.len()));
                return Line::Outside;
            }
            self.bare_item = false;
            if indent > 3 {
                // Code by its indent, or more of the paragraph.
                if !self.paragraph {
                    self.open.truncate(depth);
                }
                return Line::Outside;
            }
            if rest.starts_with('>') {
                self.leave(depth);
                self.open.push(Container::Quote);
                (depth, lazy) = (depth + 1, false);
                place = after_quote(line, offset, place.base + indent);
                continue;
            }
            if let Some(fence) = opening(rest) {
                self.leave(depth);
                self.fence = Some(fence);
                return if fence.0 == b'$' {
                    Line::Math
                } else {
                    Line::Opening
                };
            }
            let underlines = self.paragraph && !lazy && is_underline(rest);
            if underlines || is_rule(rest) || is_heading(rest) {
                self.leave(depth);
                return Line::Outside;
            }
            if let Some((marker, first)) = list_marker(rest) {
                let column = place.base + indent + marker;
                let after = Place {
                    offset: offset + marker,
                    column,
                    base: column,
                };
                let (gap, content) = self::indent(line, after);
                let empty = content == line.len();
                // One in the middle of a paragraph has something in it, and
                // begins with 1.
                if !interrupts || !empty && first {
                    let space = if empty || gap > 4 { 1 } else { gap };
                    // The parser counts a tab as one here.
                    let width = indent + marker + space.min(content - after.offset).max(1);
                    self.leave(depth);
                    self.open.push(Container::Item(width));
                    (self.bare_item, bare_item) = (empty, false);
                    (depth, lazy) = (depth + 1, false);
                    place = skip(line, after, space);
                    continue;
                }
            }
            if !lazy {
                self.open.truncate(depth);
            }
            self.paragraph = true;
            return Line::Outside;
        }
    }

    /// Whether the code whose opening line was read last has begun in `rest`,
    /// what follows it.
    pub fn code_begins(&self, rest: &str) -> bool {
        let mut fences = self.clone();
        rest.split('\n').any(|line| match fences.read(line) {
            Line::Code { text, .. } => !text.trim().is_empty(),
            Line::Closing => true,
            _ => !line.trim().is_empty(),
        })
    }

    fn leave(&mut self, depth: usize) {
        self.open.truncate(depth);
        self.paragraph = false;
    }

    /// How many of the open containers `line` is in, and where their content
    /// begins.
    fn enter(&self, line: &str) -> (usize, Place) {
        let mut place = Place {
            offset: 0,
            column: 0,
            base: 0,
        };
        for (depth, container) in self.open.iter().enumerate() {
            let (indent, offset) = indent(line, place);
            match *container {
                Container::Quote if indent < 4 && line[offset..].starts_with('>') => {
                    place = after_quote(line, offset, place.base + indent);
                }
                Container::Item(width) if indent >= width || offset == line.len() => {
                    place = skip(line, place, width);
                }
                _ => return (depth, place),
            }
        }
        (self.open.len(), place)
    }
}

/// Behind the quote's mark at `offset` and `column`, and the space after it.
fn after_quote(line: &str, offset: usize, column: usize) -> Place {
    let place = Place {
        offset: offset + 1,
        column: column + 1,
        base: column + 1,
    };
    if indent(line, place).0 > 0 {
        skip(line, place, 1)
    } else {
        place
    }
}

fn next_column(byte: u8, column: usize) -> Option<usize> {
    match byte {
        b' ' => Some(column + 1),
        b'\t' => Some(column + 4 - column % 4),
        _ => None,
    }
}

/// How far what is behind `place` is indented, and where it begins.
fn indent(line: &str, place: Place) -> (usize, usize) {
    let mut column = place.column;
    for (at, byte) in line.bytes().enumerate().skip(place.offset) {
        match next_column(byte, column) {
            Some(next) => column = next,
            None => return (column.saturating_sub(place.base), at),
        }
    }
    (column.saturating_sub(place.base), line.len())
}

/// `place`, `columns` of its indent further.
fn skip(line: &str, place: Place, columns: usize) -> Place {
    let base = place.base + columns;
    let (mut offset, mut column) = (place.offset, place.column);
    while column < base
        && let Some(next) = (line.as_bytes().get(offset)).and_then(|b| next_column(*b, column))
        && next <= base
    {
        (offset, column) = (offset + 1, next);
    }
    Place {
        offset,
        column,
        base,
    }
}

fn marks(text: &str, mark: u8) -> usize {
    text.bytes().take_while(|byte| *byte == mark).count()
}

/// The mark of the fence `text` opens, and how many of it.
fn opening(text: &str) -> Option<(u8, usize)> {
    let mark = *text.as_bytes().first()?;
    let run = marks(text, mark);
    // Backticks with more of them on the line are a code span, and dollars a
    // formula in the text.
    let opens = match mark {
        b'~' => run > 2,
        b'`' => run > 2 && !text[run..].contains('`'),
        b'$' => run > 1 && !text[run..].contains('$'),
        _ => false,
    };
    opens.then_some((mark, run))
}

fn is_rule(text: &str) -> bool {
    let mark = text.as_bytes()[0];
    matches!(mark, b'-' | b'*' | b'_')
        && text.bytes().all(|b| b == mark || b == b' ' || b == b'\t')
        && text.bytes().filter(|b| *b == mark).count() > 2
}

fn is_underline(text: &str) -> bool {
    let mark = text.as_bytes()[0];
    matches!(mark, b'-' | b'=') && text[marks(text, mark)..].trim().is_empty()
}

fn is_heading(text: &str) -> bool {
    let run = marks(text, b'#');
    (1..7).contains(&run) && (text.len() == run || text[run..].starts_with([' ', '\t']))
}

/// How long the mark of the list item is that `text` begins, and whether that
/// can be a list's first in the middle of a paragraph.
fn list_marker(text: &str) -> Option<(usize, bool)> {
    let digits = text.bytes().take_while(u8::is_ascii_digit).count();
    let marker = match text.as_bytes().get(digits) {
        Some(b'-' | b'*' | b'+') if digits == 0 => 1,
        Some(b'.' | b')') if (1..10).contains(&digits) => digits + 1,
        _ => return None,
    };
    let ends = text.len() == marker || text[marker..].starts_with([' ', '\t']);
    ends.then_some((marker, digits == 0 || &text[..digits] == "1"))
}

/// Whether a block's source ends with its closing fence: with a line of the
/// fence's marks that the parser didn't take for one of its `code`. So nothing
/// has to be told from what is before it on the line: that can be the marks of a
/// quote or code that looks like them.
pub fn fence_closed(source: &str, code: &str) -> bool {
    let source = source.trim_end_matches(['\n', '\r']);
    let Some(mark) = source.chars().next().filter(|c| matches!(c, '`' | '~')) else {
        // An indented block: complete as it stands.
        return true;
    };
    let run = source.chars().take_while(|c| *c == mark).count();
    let last = source.lines().next_back().unwrap_or_default().trim_end();
    let marks = last.chars().rev().take_while(|c| *c == mark).count();
    let code_lines = code.split('\n').count() * usize::from(!code.is_empty());
    marks >= run && source.lines().count() > code_lines + 1
}

#[cfg(test)]
mod tests {
    use super::*;

    /// What each line of `text` is: `.` outside, `[` opening, `x` code, `]`
    /// closing, `$` math.
    fn roles(text: &str) -> String {
        let mut fences = Fences::default();
        let role = |line| match fences.read(line) {
            Line::Outside => '.',
            Line::Opening => '[',
            Line::Code { .. } => 'x',
            Line::Closing => ']',
            Line::Math => '$',
        };
        text.split('\n').map(role).collect()
    }

    #[test]
    fn a_fence_is_found_where_its_container_has_it() {
        for (text, expected) in [
            ("```sh\na\n```\nb", "[x]."),
            ("   ```\na\n```  ", "[x]"),
            ("- ```sh\n  a\n  ```", "[x]"),
            ("12) ~~~\n    a\n    ~~~~", "[x]"),
            ("- a\n  - b\n\n    ```\n    a\n    ```", "...[x]"),
            ("> ```sh\n> a\n> ```", "[x]"),
            ("> - > ```\n>   > a\n>   > ```", "[x]"),
            ("-\t```\n\ta\n\t```", "[x]"),
            // What is code in it doesn't close it.
            (
                "```md\n> ```\n- ```\n    ```\n``\n~~~\n```sh\n```",
                "[xxxxxx]",
            ),
            ("````\n```\n````", "[x]"),
            // The closing line's indent is counted from where the fence stands.
            (">```\n>x\n>    ```\ny", "[x]."),
            ("   ```\nx\n    ```\n```", "[xx]"),
            ("- ```\n  x\n     ```\n", "[x]."),
            // Four spaces are code by themselves, and more of a paragraph.
            ("    ```python\nb", ".."),
            ("a\n    ```python\nb", "..."),
            ("- a\n\n      ```\nb", "...."),
            // It ends with its item or its quote.
            ("- ```\n  a\nb", "[x."),
            ("> ```\n> a\nb", "[x."),
            ("> ```\n\n```\na", "[.[x"),
            // Display math is no text: what looks like an item, a quote or a
            // fence in it is none, and it ends the paragraph before it.
            ("$$\n- x\n$$\n  ```\na\n  ```", "$$$[x]"),
            ("a\n$$\nx\n$$\n2. ```\n   b\n   ```", ".$$$[x]"),
            ("$$ x\n> y\n```\n   $$\n    $$\nb", "$$$$.."),
            ("- $$\n  x\n  $$$\n  ```", "$$$["),
            ("> $$\n> x\n```", "$$["),
            ("$$x$$\n```\n$\n```", ".[x]"),
            // No fence.
            ("text\n``\n```a``` b\n-```\n1```\n- - -\n**a**", "......."),
        ] {
            assert_eq!(roles(text), expected, "{text}");
        }
    }

    #[test]
    fn code_begins_with_its_first_character() {
        for (opening, rest, begins) in [
            ("```", "", false),
            ("```", "\n  \n", false),
            ("```", ">", true),
            ("```", "\n x", true),
            ("> ```", ">", false),
            ("> ```", "> \n> ", false),
            ("> ```", "> >", true),
            ("- ```", "  ", false),
            ("- ```", "  -", true),
        ] {
            let mut fences = Fences::default();
            assert_eq!(fences.read(opening), Line::Opening);
            assert_eq!(fences.code_begins(rest), begins, "{opening} {rest:?}");
        }
    }
}
