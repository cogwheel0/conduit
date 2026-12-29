//! Conduit's own: no text may end the app that reads it.
extern crate std;

use crate::mdast::{Break, Node, Paragraph, Root, Text};
use crate::message::Message;
use crate::unist::{Point, Position};
use alloc::{vec, vec::Vec};
use core::cell::Cell;
use std::panic::{catch_unwind, AssertUnwindSafe};

std::thread_local!(static READING: Cell<bool> = const { Cell::new(false) });

/// Whether this thread is in [`to_mdast`][crate::to_mdast], which catches a panic
/// there. A panic hook asks it, so as not to report what ends nothing.
pub fn is_reading() -> bool {
    READING.with(Cell::get)
}

/// What `parse` makes of `value`, or [`as_written`] if it panics.
pub(crate) fn guarded(
    value: &str,
    parse: impl FnOnce() -> Result<Node, Message>,
) -> Result<Node, Message> {
    struct Reading(bool);
    impl Drop for Reading {
        fn drop(&mut self) {
            READING.with(|reading| reading.set(self.0));
        }
    }
    let reading = Reading(READING.with(|reading| reading.replace(true)));
    // What the parser leaves behind is its own, and dropped.
    let parsed = catch_unwind(AssertUnwindSafe(parse));
    drop(reading);
    parsed.unwrap_or_else(|_| Ok(as_written(value)))
}

/// `value` as one paragraph with its line breaks, nothing in it read as markup.
fn as_written(value: &str) -> Node {
    let mut children: Vec<Node> = vec![];
    let mut start = Point::new(1, 1, 0);
    for line in value.split_inclusive('\n') {
        let text = line.trim_end_matches(['\n', '\r']);
        let at = |offset: usize| Point::new(start.line, offset + 1, start.offset + offset);
        if !text.is_empty() {
            children.push(Node::Text(Text {
                value: text.into(),
                position: Some(Position {
                    start: at(0),
                    end: at(text.len()),
                }),
            }));
        }
        let next = Point::new(start.line + 1, 1, start.offset + line.len());
        if line.ends_with('\n') && next.offset < value.len() {
            children.push(Node::Break(Break {
                position: Some(Position {
                    start: at(text.len()),
                    end: next.clone(),
                }),
            }));
        }
        start = next;
    }
    let lines = value.split('\n').count();
    let last = value.len() - value.rfind('\n').map_or(0, |at| at + 1);
    let position = Some(Position {
        start: Point::new(1, 1, 0),
        end: Point::new(lines, last + 1, value.len()),
    });
    Node::Root(Root {
        children: vec![Node::Paragraph(Paragraph {
            children,
            position: position.clone(),
        })],
        position,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_text_that_panics_is_as_it_is_written() {
        let text = "1. é *a*\r\n\n  b";
        let node = guarded(text, || panic!("words")).unwrap();
        assert!(!is_reading());
        let Node::Root(root) = node else { panic!() };
        let [Node::Paragraph(paragraph)] = &root.children[..] else {
            panic!()
        };
        for position in [&root.position, &paragraph.position] {
            assert_eq!(position, &Some(Position::new(1, 1, 0, 3, 4, text.len())));
        }
        let mut shown = alloc::string::String::new();
        for child in &paragraph.children {
            match child {
                Node::Text(text_node) => {
                    let at = text_node.position.as_ref().unwrap();
                    assert_eq!(&text[at.start.offset..at.end.offset], text_node.value);
                    shown.push_str(&text_node.value);
                }
                Node::Break(_) => shown.push('\n'),
                _ => panic!(),
            }
        }
        assert_eq!(shown, "1. é *a*\n\n  b");
    }

    #[test]
    fn it_says_when_it_reads() {
        let read = guarded("", || {
            assert!(is_reading());
            // One in another ends for itself.
            assert!(guarded("", || panic!()).is_ok() && is_reading());
            Ok(as_written(""))
        });
        assert!(read.is_ok() && !is_reading());
    }
}
