//! Conduit's own: quotes, lists and footnotes are read up to 10 deep. What is
//! deeper is text, as it is written.

use crate::mdast::{Node, Paragraph, Text};
use alloc::{collections::BTreeMap, string::String, vec, vec::Vec};
use html5ever::{parse_document, tendril::TendrilSink, ParseOpts};
use markup5ever_rcdom::{NodeData, RcDom};

/// How many quotes, list items and footnotes can stand in each other. The mark of
/// a further one is text. Like the others below, this is small enough for the
/// smallest stack a text is read on, 512 KB, in a debug build too; of 2,547
/// documents none has more than 4 of these, 4 marks or 8 elements.
pub(crate) const CONTAINERS: usize = 10;

/// How many marks can stand in each other in words: bold, a link, an HTML element.
/// A further one is text.
const MARKS: usize = 8;

/// How many HTML elements can stand in each other in a block of HTML.
const ELEMENTS: usize = 20;

/// `tree`, read from `source`, with what is too deep in it as text.
pub(crate) fn limited(mut tree: Node, source: &str) -> Node {
    limit(&mut tree, source, 0);
    tree
}

/// Limits what is in `node`, which stands in so many `marks` and ones itself.
fn limit(node: &mut Node, source: &str, marks: usize) {
    let in_words = is_mark(node)
        || matches!(
            node,
            Node::Paragraph(_) | Node::Heading(_) | Node::TableCell(_)
        );
    let Some(children) = node.children_mut() else {
        return;
    };
    let pairs = if in_words {
        pairs(children)
    } else {
        Vec::new()
    };
    // The elements that are open there: each has the words up to its end in it.
    let mut elements = 0_usize;
    for (index, child) in children.iter_mut().enumerate() {
        let pair = pairs.get(index).copied().unwrap_or(Pair::No);
        elements += usize::from(pair == Pair::Opens);
        let inner = marks + elements + usize::from(is_mark(child));
        let deep = match child {
            Node::Html(html) if !in_words => deep_html(&html.value),
            Node::Html(_) => pair != Pair::No && inner > MARKS,
            _ => inner > MARKS,
        };
        elements -= usize::from(pair == Pair::Closes);
        if deep {
            let text = as_text(child, source, in_words);
            discard(core::mem::replace(child, text));
        } else {
            limit(child, source, inner);
        }
    }
}

/// What a tag in words does: it opens or closes an element, or stands alone.
#[derive(Clone, Copy, PartialEq)]
enum Pair {
    No,
    Opens,
    Closes,
}

/// What each of `children` does. A closing tag ends the last open element of its
/// name; a tag without the other one stands alone.
fn pairs(children: &[Node]) -> Vec<Pair> {
    let mut pairs = vec![Pair::No; children.len()];
    let mut open: BTreeMap<String, Vec<usize>> = BTreeMap::new();
    for (index, child) in children.iter().enumerate() {
        let Node::Html(html) = child else { continue };
        let Some(tag) = html.value.trim().strip_prefix('<') else {
            continue;
        };
        let closing = tag.strip_prefix('/');
        let name: String = closing
            .unwrap_or(tag)
            .chars()
            .take_while(char::is_ascii_alphanumeric)
            .map(|c| c.to_ascii_lowercase())
            .collect();
        if closing.is_none() {
            open.entry(name).or_default().push(index);
        } else if let Some(opened) = open.get_mut(&name).and_then(Vec::pop) {
            pairs[opened] = Pair::Opens;
            pairs[index] = Pair::Closes;
        }
    }
    pairs
}

/// Whether too many elements stand in each other in `html`, read as it is when it
/// is drawn: what a closing tag ends depends on what is open.
fn deep_html(html: &str) -> bool {
    if html.matches('<').count() <= ELEMENTS {
        return false;
    }
    let page = parse_document(RcDom::default(), ParseOpts::default()).one(html);
    let mut left = vec![(page.document.clone(), 0)];
    while let Some((node, depth)) = left.pop() {
        // The page itself, its `html` and its `body` come on top.
        if depth > ELEMENTS + 2 && matches!(node.data, NodeData::Element { .. }) {
            return true;
        }
        let children = node.children.borrow();
        left.extend(children.iter().map(|child| (child.clone(), depth + 1)));
    }
    false
}

/// Whether `node` marks words in words.
fn is_mark(node: &Node) -> bool {
    matches!(
        node,
        Node::Emphasis(_)
            | Node::Strong(_)
            | Node::Delete(_)
            | Node::Link(_)
            | Node::LinkReference(_)
    )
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
            ("**a <b>b *c ", " c* b</b> a**"),
            ("> - **a <b>b ", " b</b> a**"),
        ] {
            for times in [5, 40, 1_000] {
                let text = open.repeat(times) + "tide" + &close.repeat(times);
                let (words, depth) = read(text);
                assert!(words.contains("tide"), "{} {}", open, times);
                let limit = 2 * CONTAINERS + MARKS + 4;
                assert!(depth <= limit, "{} {}: {}", open, times, depth);
            }
        }
    }

    #[test]
    fn nothing_is_lost_where_it_is_cut() {
        let (words, _) = read("> ".repeat(CONTAINERS + 3) + "tide");
        assert_eq!(words, "> > > tide");
        let marked = |times| read("**a ".repeat(times) + "tide" + &" a**".repeat(times)).0;
        assert!(!marked(MARKS).contains('*'));
        assert!(marked(MARKS + 1).contains("**a tide a**"));
        assert_eq!(marked(200).matches('a').count(), 400);
    }

    /// The tags of `text` that are words.
    fn as_words(text: &str) -> Vec<String> {
        let tree = to_mdast(text, &ParseOptions::gfm()).unwrap();
        let mut left = vec![&tree];
        let mut words = Vec::new();
        while let Some(node) = left.pop() {
            match node {
                Node::Text(text) if text.value.starts_with('<') => words.push(text.value.clone()),
                _ => left.extend(node.children().into_iter().flatten().rev()),
            }
        }
        words
    }

    #[test]
    fn a_closing_tag_in_words_ends_the_element_of_its_name() {
        let around = |open: &str, close: &str, times| {
            String::from("a ") + &open.repeat(times) + "tide" + &close.repeat(times)
        };
        assert!(as_words(&around("<b>", "</b>", MARKS)).is_empty());
        assert_eq!(as_words(&around("<b>", "</b>", MARKS + 1)), ["<b>", "</b>"]);
        // One that ends nothing makes no room for another.
        assert_eq!(
            as_words(&around("<b></i>", "</b>", MARKS + 1)),
            ["<b>", "</b>"]
        );
        // One that is never closed has nothing in it.
        assert!(as_words(&around("<b>", "", 200)).is_empty());
        assert!(as_words(&"a <b>tide</b> <br> ".repeat(200)).is_empty());
    }

    #[test]
    fn html_is_text_where_too_much_stands_in_each_other() {
        let html = |open: &str, times| open.repeat(times) + "tide" + &"</div>".repeat(times);
        let kept = |text: &str| {
            let Node::Root(root) = to_mdast(text, &ParseOptions::gfm()).unwrap() else {
                panic!()
            };
            matches!(root.children[..], [Node::Html(_)])
        };
        assert!(kept(&html("<div>", ELEMENTS)));
        for open in ["<div>", "<div></i>", "<div><!-- </div> -->", "<div/>"] {
            assert!(!kept(&html(open, ELEMENTS + 1)), "{}", open);
        }
        // One that ends nothing makes no room for others.
        assert!(!kept(
            &("</div>".repeat(ELEMENTS) + &html("<div>", ELEMENTS + 1))
        ));
        // Many beside each other are none in each other.
        assert!(kept(&(html("<div>", 1) + &"<p>a<br><i>b</i>".repeat(200))));
    }
}
