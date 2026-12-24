//! A file's name or path from a terminal, as it is shown: what could make it
//! read as another one (control characters, and the marks that turn the reading
//! direction round) doesn't show as itself. The core has the same rule
//! (`undisguised_name.dart`), with the same cases. What is read, saved or
//! deleted goes by the exact path.

fn disguises(c: char) -> bool {
    matches!(
        c,
        '\0'..='\x1f'
            | '\x7f'
            | '\u{61c}'
            | '\u{200e}'
            | '\u{200f}'
            | '\u{202a}'..='\u{202e}'
            | '\u{2066}'..='\u{2069}'
    )
}

/// `name` with a `_` for each such character.
pub fn undisguised_name(name: &str) -> String {
    name.replace(disguises, "_")
}

/// `name` with each such character spelled out (`[U+202E]`), for a question
/// that must not leave open which of two alike names it means.
pub fn spelled_out_name(name: &str) -> String {
    let mut out = String::new();
    for c in name.chars() {
        if disguises(c) {
            out.push_str(&format!("[U+{:04X}]", c as u32));
        } else {
            out.push(c);
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_core_shared_cases() {
        use crate::shared_cases::{cases, same, str_at, verdict};

        let results = cases("undisguised_name.json")
            .iter()
            .map(|case| {
                let f = case.take(&["text", "shown", "spelled"]);
                let at = |key| str_at(f, key).unwrap().to_string();
                let text = at("text");
                let got = (undisguised_name(&text), spelled_out_name(&text));
                (case.name.clone(), same(got, (at("shown"), at("spelled"))))
            })
            .collect();
        verdict("undisguised_name.json", results, &[]);
    }
}
