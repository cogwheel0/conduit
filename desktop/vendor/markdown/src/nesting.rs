//! Conduit's own: quotes, lists and footnotes are read up to 32 deep. What is
//! deeper is text, as it is written.

use crate::mdast::{Node, Paragraph, Text};
use alloc::{string::String, vec, vec::Vec};

/// How many quotes, list items and footnotes can stand in each other. The mark of
/// a further one is text.
pub(crate) const CONTAINERS: usize = 32;

/// How deep a tree is: a list and its item for each container, and as much again
/// as anybody marks words in words. A table's rows and a paragraph's words can
/// come on top.
const DEPTH: usize = 2 * CONTAINERS + 20;

/// How many HTML elements can stand in each other in a stretch of HTML.
const ELEMENTS: usize = 50;

/// `tree`, read from `source`, with what is too deep in it as text.
pub(crate) fn limited(mut tree: Node, source: &str) -> Node {
    limit(&mut tree, source, 0);
    tree
}

fn limit(node: &mut Node, source: &str, depth: usize) {
    let in_words = matches!(
        node,
        Node::Paragraph(_)
            | Node::Heading(_)
            | Node::TableCell(_)
            | Node::Emphasis(_)
            | Node::Strong(_)
            | Node::Delete(_)
            | Node::Link(_)
            | Node::LinkReference(_)
    );
    // Items and rows are only cut together with their list or table.
    let whole = !matches!(node, Node::List(_) | Node::Table(_) | Node::TableRow(_));
    let Some(children) = node.children_mut() else {
        return;
    };
    let mut elements = 0_usize;
    for child in children {
        let deep_html = match child {
            Node::Html(html) if in_words => {
                let (opened, _) = nesting(&html.value);
                elements = elements.saturating_add_signed(opened);
                elements > ELEMENTS
            }
            Node::Html(html) => nesting(&html.value).1 > ELEMENTS,
            _ => false,
        };
        let deep = depth >= DEPTH && whole && child.children().is_some_and(|c| !c.is_empty());
        if deep || deep_html {
            let text = as_text(child, source, in_words);
            discard(core::mem::replace(child, text));
        } else {
            // No deeper than the limit, a table and its words.
            limit(child, source, depth + 1);
        }
    }
}

/// `node` as the text it was read from.
fn as_text(node: &Node, source: &str, in_words: bool) -> Node {
    let position = node.position().cloned();
    let value = position
        .as_ref()
        .and_then(|at| source.get(at.start.offset..at.end.offset))
        .map_or_else(String::new, Into::into);
    let text = Node::Text(Text {
        value,
        position: position.clone(),
    });
    if in_words {
        text
    } else {
        Node::Paragraph(Paragraph {
            children: vec![text],
            position,
        })
    }
}

/// Drops `node` level by level.
fn discard(node: Node) {
    let mut left: Vec<Node> = vec![node];
    while let Some(mut node) = left.pop() {
        if let Some(children) = node.children_mut() {
            left.append(children);
        }
    }
}

/// How many elements `html` leaves open, and how many stand in each other in it.
/// Those that end by themselves count for none.
fn nesting(html: &str) -> (isize, usize) {
    const ALONE: [&str; 22] = [
        "area", "base", "br", "col", "dd", "dt", "embed", "hr", "img", "input", "li", "link",
        "meta", "option", "p", "source", "td", "th", "track", "tr", "wbr", "colgroup",
    ];
    let (mut open, mut deepest) = (0_isize, 0_isize);
    for tag in html.split('<').skip(1) {
        let (closing, rest) = tag
            .strip_prefix('/')
            .map_or((false, tag), |rest| (true, rest));
        let end = rest
            .find(|c: char| !c.is_ascii_alphanumeric())
            .unwrap_or(rest.len());
        let name = &rest[..end];
        if !name.starts_with(|c: char| c.is_ascii_alphabetic())
            || ALONE.iter().any(|alone| name.eq_ignore_ascii_case(alone))
            || rest.split('>').next().is_some_and(|tag| tag.ends_with('/'))
        {
            continue;
        }
        open += if closing { -1 } else { 1 };
        deepest = deepest.max(open);
    }
    (open, deepest.unsigned_abs())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{to_mdast, ParseOptions};
    use alloc::string::ToString;

    /// The words of `text` and the depth of its tree, read as the app reads it: on
    /// a thread like those of the system's queues.
    fn read(text: String) -> (String, usize) {
        extern crate std;
        fn depth(node: &Node) -> usize {
            let children = node.children().into_iter().flatten();
            1 + children.map(depth).max().unwrap_or(0)
        }
        std::thread::Builder::new()
            .stack_size(512 * 1024)
            .spawn(move || {
                let tree = to_mdast(&text, &ParseOptions::gfm()).unwrap();
                (tree.to_string(), depth(&tree))
            })
            .unwrap()
            .join()
            .unwrap()
    }

    #[test]
    fn what_is_too_deep_is_text() {
        for (open, close) in [
            (">", ""),
            ("- ", ""),
            ("> 1. ", ""),
            ("[^a]: ", ""),
            ("**a ", " a**"),
            ("*a _b ", " b_ a*"),
            ("~~a ", " a~~"),
            ("a <b>", "</b>"),
        ] {
            for times in [40, 400, 4_000] {
                let text = open.repeat(times) + "tide" + &close.repeat(times);
                let (words, depth) = read(text);
                assert!(words.contains("tide"), "{} {}", open, times);
                assert!(depth <= DEPTH + 6, "{} {}: {}", open, times, depth);
            }
        }
    }

    #[test]
    fn nothing_is_lost_where_it_is_cut() {
        let (words, _) = read("> ".repeat(CONTAINERS + 3) + "tide");
        assert_eq!(words, "> > > tide");
        let (words, _) = read("**a ".repeat(200) + "tide" + &" a**".repeat(200));
        assert_eq!(words.matches('a').count(), 400);
        assert!(words.contains("**a tide a**"), "{}", words);
    }

    #[test]
    fn html_is_text_where_too_much_stands_in_each_other() {
        let html = |times| "<div>".repeat(times) + "tide" + &"</div>".repeat(times);
        let kind = |text: &str| {
            let Node::Root(root) = to_mdast(text, &ParseOptions::gfm()).unwrap() else {
                panic!()
            };
            matches!(root.children[..], [Node::Html(_)])
        };
        assert!(kind(&html(ELEMENTS)) && !kind(&html(ELEMENTS + 1)));
        // Many beside each other are none in each other.
        assert!(kind(&(html(1) + &"<p>a<br><i>b</i>".repeat(200))));
    }
}
