//! Where fenced code begins and ends in a message's markdown, read line by
//! line: in list items and quotes too. The daemon sends every fence closed and
//! in its place, so the marks before it are all there is to know.

/// An open fence.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Fence {
    mark: char,
    run: usize,
    /// The quotes it stands in: each line of it has their marks.
    quotes: usize,
    column: usize,
}

impl Fence {
    /// The fence that `line` opens, behind the marks of quotes and list items.
    pub fn opened_by(line: &str) -> Option<Self> {
        let line = line.trim_end();
        let (rest, quotes) = behind_marks(line);
        let mark = rest.chars().next().filter(|c| *c == '`' || *c == '~')?;
        let run = rest.chars().take_while(|c| *c == mark).count();
        // Backticks with more of them on the line are a code span.
        if run < 3 || mark == '`' && rest[run..].contains('`') {
            return None;
        }
        Some(Self {
            mark,
            run,
            quotes,
            column: line.len() - rest.len(),
        })
    }

    /// Whether `line` closes it.
    pub fn closed_by(&self, line: &str) -> bool {
        let line = line.trim_end();
        let marks = self.marks_of(line);
        let indented = line.len() - marks.len() >= self.column + 4;
        !indented && marks.len() >= self.run
    }

    /// Whether `line` can still become its closing one.
    pub fn may_be_closed_by(&self, line: &str) -> bool {
        !self.marks_of(line).is_empty()
    }

    /// The fence's marks on `line` if it has nothing else, behind its quotes'.
    fn marks_of<'a>(&self, line: &'a str) -> &'a str {
        let mut rest = line.trim();
        for _ in 0..self.quotes {
            rest = rest.strip_prefix('>').unwrap_or(rest).trim_start();
        }
        if rest.chars().all(|c| c == self.mark) {
            rest
        } else {
            ""
        }
    }
}

/// `line` behind the marks of the quotes and list items it begins, and how many
/// quotes those are.
fn behind_marks(line: &str) -> (&str, usize) {
    let mut rest = line.trim();
    let mut quotes = 0;
    loop {
        if let Some(quoted) = rest.strip_prefix('>') {
            quotes += 1;
            rest = quoted.trim_start();
            continue;
        }
        let digits = rest.bytes().take_while(u8::is_ascii_digit).count();
        let marker = match rest.as_bytes().get(digits) {
            Some(b'-' | b'*' | b'+') if digits == 0 => 1,
            Some(b'.' | b')') if (1..10).contains(&digits) => digits + 1,
            _ => return (rest, quotes),
        };
        let item = &rest[marker..];
        if !item.starts_with([' ', '\t']) {
            return (rest, quotes);
        }
        rest = item.trim_start();
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_fence_is_found_behind_the_marks_of_lists_and_quotes() {
        for (open, close) in [
            ("```sh", "```"),
            ("   ```", "```  "),
            ("- ```sh", "  ```"),
            ("12) ~~~", "    ~~~~"),
            ("      ```", "      ```"),
            ("> ```sh", "> ```"),
            ("> - > ```", ">   > ```"),
        ] {
            let fence = Fence::opened_by(open).unwrap_or_else(|| panic!("{open}"));
            assert!(fence.closed_by(close), "{open} {close}");
            assert!(!fence.closed_by("x ```") && !fence.closed_by(""), "{open}");
        }
        for line in ["text", "``", "```a``` b", "-```", "1```", "- - -", "**a**"] {
            assert_eq!(Fence::opened_by(line), None, "{line}");
        }
        // What is code in it doesn't close it.
        let fence = Fence::opened_by("```md").unwrap();
        for code in ["> ```", "- ```", "    ```", "``", "~~~", "```sh"] {
            assert!(!fence.closed_by(code), "{code}");
        }
    }
}
