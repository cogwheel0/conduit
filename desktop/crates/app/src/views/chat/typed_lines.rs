//! The lines of a message that somebody typed. Markdown joins lines with no empty one
//! between them; a person who pressed Shift-Return, or pasted a list of things, meant
//! each to stand alone, and the phones and Open WebUI's page show it so. An answer and a
//! channel's message come from the daemon with their breaks made already.

use std::borrow::Cow;

use gpui_kit::component::text::markdown_ast as mdast;

/// `text` with the line breaks inside its paragraphs as Markdown's own, which draw.
/// Where those are is what the text view's parser says, so lists, code, quotes, tables
/// and formulas stay as they are.
pub fn typed_lines(text: &str) -> Cow<'_, str> {
    if !text.trim_end().contains('\n') {
        return text.into();
    }
    let mut options = markdown::ParseOptions::gfm();
    options.constructs.math_text = true;
    options.constructs.math_flow = true;
    let Ok(root) = markdown::to_mdast(text, &options) else {
        return text.into();
    };
    let mut ends = vec![];
    line_ends(&root, text, &mut ends);
    if ends.is_empty() {
        return text.into();
    }
    let mut out = String::with_capacity(text.len() + ends.len() * 2);
    let mut from = 0;
    for at in ends {
        let line = text[from..at].trim_end_matches('\r');
        out.push_str(line);
        // Two spaces break a line, but not after a tab; a backslash would become part
        // of an address at the line's end.
        out.push_str(if line.ends_with('\t') { "\\" } else { "  " });
        from += line.len();
    }
    out.push_str(&text[from..]);
    out.into()
}

/// Where each line of the prose under `node` ends, in order.
fn line_ends(node: &mdast::Node, text: &str, out: &mut Vec<usize>) {
    if let mdast::Node::Text(_) = node
        && let Some(position) = node.position()
        && let Some(source) = text.get(position.start.offset..position.end.offset)
    {
        let ends = source.match_indices('\n');
        out.extend(ends.map(|(at, _)| position.start.offset + at));
    }
    for child in node.children().into_iter().flatten() {
        line_ends(child, text, out);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn lines_break_in_prose_and_nowhere_else() {
        for (typed, drawn) in [
            ("The blue one\nThe old one", "The blue one  \nThe old one"),
            ("One\r\nTwo\r\n", "One  \r\nTwo\r\n"),
            (
                "**One**\n`two`\n[three](https://a.example.test)\nfour",
                "**One**  \n`two`  \n[three](https://a.example.test)  \nfour",
            ),
            (
                "https://a.example.test/b\nc",
                "https://a.example.test/b  \nc",
            ),
            ("Tab\t\nnext", "Tab\t\\\nnext"),
            ("Quay\nand pier\n\nBoats", "Quay  \nand pier\n\nBoats"),
            ("- one\n- two\n  more", "- one\n- two  \n  more"),
            ("> one\n> two", "> one  \n> two"),
            ("Costs $5\nand $6\nnow", "Costs $5\nand $6  \nnow"),
        ] {
            assert_eq!(typed_lines(typed), drawn, "{typed:?}");
        }
        for kept in [
            "One line",
            "One\n\nTwo",
            "Hard  \nbreak\\\nhere",
            "- one\n- two\n1. three",
            "```\na\nb\n```",
            "    a\n    b",
            "`a\nb`",
            "| a | b |\n|---|---|\n| 1 | 2 |",
            "$$\na\n+ b\n$$",
            "# One\n---\n",
        ] {
            assert!(
                matches!(typed_lines(kept), Cow::Borrowed(text) if text == kept),
                "{kept:?}"
            );
        }
    }
}
