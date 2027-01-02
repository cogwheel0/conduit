//! What a channel's timeline lists, as plain data: the rows in order, with
//! their keys, built from the store's messages.
//!
//! * A **day** row heads each day's first message ("Today", "Yesterday",
//!   then the date), by the core's rule ([`timeline_days`]).
//! * Messages from one sender **group** under one name and avatar while
//!   they follow each other within [`GROUP_WINDOW_MS`]; a day, another
//!   sender, a gap or an app's private answer starts a new group, by the
//!   core's rule (`channelPostHasHeading`).
//! * An app's **private answer** follows its message.
//! * **Older** heads the list while earlier messages are left to load.

use std::fmt::Display;

use chrono::{DateTime, NaiveDate, TimeZone};
use conduit_protocol::{ChannelAppReplyEvent, ChannelMessageDto};

use crate::l10n::L10n;
use crate::views::timeline_days::timeline_days;

/// Within this, a sender's messages share one heading. The core's
/// `kChannelPostPause`: `channel_post_headings.json` holds both to it.
pub const GROUP_WINDOW_MS: i64 = 5 * 60 * 1000;

#[derive(Clone, Debug, PartialEq)]
pub enum TimelineRow {
    /// Earlier messages are left to load (or loading).
    Older,
    /// The day of the messages under it.
    Day(NaiveDate),
    Message {
        id: String,
        /// Draws the sender's name and avatar.
        group_start: bool,
    },
    /// An app's answer to the user alone, under message `message_id`.
    AppReply {
        message_id: String,
        app_id: String,
    },
    /// In a thread: the message it hangs off, then a line with how many
    /// replies it has.
    Parent(String),
    RepliesDivider,
    /// Nothing posted yet.
    Empty,
    /// There is nothing to show, as it could not be read.
    Unread,
}

impl TimelineRow {
    /// What the list keys the row by: the same row keeps its key as rows
    /// come and go around it.
    pub fn key(&self) -> String {
        match self {
            Self::Older => "older".into(),
            Self::Day(d) => format!("day-{d}"),
            Self::Message { id, .. } => format!("m-{id}"),
            Self::AppReply { message_id, app_id } => format!("r-{message_id}-{app_id}"),
            Self::Parent(id) => format!("p-{id}"),
            Self::RepliesDivider => "replies".into(),
            Self::Empty => "empty".into(),
            Self::Unread => "unread".into(),
        }
    }
}

/// A channel's rows: `messages` oldest first, `replies` the app answers on
/// show, `has_older` whether earlier messages are left, `unread` whether none could be
/// read: then only what wasn't sent is there, under why.
pub fn channel_rows<Tz: TimeZone>(
    messages: &[ChannelMessageDto],
    replies: &[ChannelAppReplyEvent],
    has_older: bool,
    loaded: bool,
    unread: bool,
    now: &DateTime<Tz>,
) -> Vec<TimelineRow> {
    let mut rows = Vec::with_capacity(messages.len() + 8);
    if unread {
        rows.push(TimelineRow::Unread);
        push_messages(&mut rows, messages, replies, true, now);
        return rows;
    }
    if has_older {
        rows.push(TimelineRow::Older);
    }
    if messages.is_empty() {
        if loaded && !has_older {
            rows.push(TimelineRow::Empty);
        }
        return rows;
    }
    push_messages(&mut rows, messages, replies, true, now);
    rows
}

/// A thread's rows: its parent, how many replies, then the replies.
pub fn thread_rows<Tz: TimeZone>(
    parent: Option<&ChannelMessageDto>,
    replies: &[ChannelMessageDto],
    app_replies: &[ChannelAppReplyEvent],
    has_older: bool,
    unread: bool,
    now: &DateTime<Tz>,
) -> Vec<TimelineRow> {
    let mut rows = Vec::with_capacity(replies.len() + 4);
    if let Some(parent) = parent {
        rows.push(TimelineRow::Parent(parent.id.clone()));
        for r in app_replies.iter().filter(|r| r.message_id == parent.id) {
            rows.push(TimelineRow::AppReply {
                message_id: r.message_id.clone(),
                app_id: r.app_id.clone(),
            });
        }
        if !unread {
            rows.push(TimelineRow::RepliesDivider);
        }
    }
    if unread {
        rows.push(TimelineRow::Unread);
    } else if has_older {
        rows.push(TimelineRow::Older);
    }
    push_messages(&mut rows, replies, app_replies, false, now);
    rows
}

fn push_messages<Tz: TimeZone>(
    rows: &mut Vec<TimelineRow>,
    messages: &[ChannelMessageDto],
    replies: &[ChannelAppReplyEvent],
    days: bool,
    now: &DateTime<Tz>,
) {
    let times: Vec<Option<i64>> = messages.iter().map(|m| Some(m.created_at_ms)).collect();
    let mut previous: Option<&ChannelMessageDto> = None;
    for (message, place) in messages.iter().zip(timeline_days(&times, now)) {
        let new_day = place.filter(|p| p.starts);
        if let Some(place) = new_day.filter(|_| days) {
            rows.push(TimelineRow::Day(place.day));
        }
        let had_replies = previous.is_some_and(|p| replies.iter().any(|r| r.message_id == p.id));
        let group_start = match previous {
            None => true,
            Some(p) => {
                new_day.is_some()
                    || had_replies
                    || p.sender_key != message.sender_key
                    || p.sender_key.is_empty()
                    || message.created_at_ms - p.created_at_ms > GROUP_WINDOW_MS
                    // An inline reply shows what it answers: it heads itself.
                    || message.reply_to_id.is_some()
            }
        };
        rows.push(TimelineRow::Message {
            id: message.id.clone(),
            group_start,
        });
        for r in replies.iter().filter(|r| r.message_id == message.id) {
            rows.push(TimelineRow::AppReply {
                message_id: r.message_id.clone(),
                app_id: r.app_id.clone(),
            });
        }
        previous = Some(message);
    }
}

/// How `before` turns into `after` (by key): the rows kept at the start
/// and the end, so only the middle is spliced and the scroll position holds.
pub fn splice_range(before: &[String], after: &[String]) -> (usize, usize) {
    let prefix = before.iter().zip(after).take_while(|(a, b)| a == b).count();
    let max_suffix = before.len().min(after.len()) - prefix;
    let suffix = before
        .iter()
        .rev()
        .zip(after.iter().rev())
        .take(max_suffix)
        .take_while(|(a, b)| a == b)
        .count();
    (prefix, suffix)
}

/// Initials for a monogram avatar: the first letters of the first two
/// words ("Riley Example" → "RE"), or the first letter alone.
pub fn initials(name: &str) -> String {
    let mut words = name.split_whitespace().filter_map(|w| w.chars().next());
    match (words.next(), words.next()) {
        (Some(a), Some(b)) => format!("{}{}", a.to_uppercase(), b.to_uppercase()),
        (Some(a), None) => a.to_uppercase().to_string(),
        _ => "?".into(),
    }
}

/// Who is typing, as the line above the composer; None for nobody. The
/// phone's rule: `channel_typing.json` holds both to it.
pub fn typing_text(names: &[String], l: &L10n) -> Option<String> {
    Some(match names {
        [] => return None,
        [one] => l.channel_typing_one(one),
        [a, b] => l.channel_typing_two(a, b),
        _ => l.channel_typing_many(),
    })
}

/// The first `sign` in `text` at or after `from`, or its length. `found` keeps
/// the last answer, for one rule that asks further and further on: the text is
/// read once, however often it asks.
fn next(text: &str, sign: char, from: usize, found: &mut usize) -> usize {
    if *found < from {
        *found = text[from..].find(sign).map_or(text.len(), |i| from + i);
    }
    *found
}

/// `content` with mention markup as `@Name` (Copy Text). The core's rule
/// (`stripMentions`): `channel_mentions.json` holds both to it.
pub fn strip_mentions(content: &str) -> String {
    let mut out = String::with_capacity(content.len());
    let (mut bar, mut close) = (0, 0);
    let (mut copied, mut from) = (0, 0);
    while let Some(start) = content[from..].find("<@").map(|i| from + i) {
        from = start + 1;
        let [_, _, b'A'..=b'Z', b':', ..] = content.as_bytes()[start..] else {
            continue;
        };
        let id = start + 4;
        let end = next(content, '>', id, &mut close);
        if end == content.len() {
            break;
        }
        let label = next(content, '|', id, &mut bar) + 1;
        // Neither the id nor the label is empty.
        if label - 1 == id || label >= end {
            continue;
        }
        out.push_str(&content[copied..start]);
        out.push('@');
        out.push_str(&content[label..end]);
        copied = end + 1;
        from = copied;
    }
    out.push_str(&content[copied..]);
    out
}

/// What VoiceOver gets of a message: who and when, and a mention by its name.
pub fn spoken(name: &impl Display, time: &impl Display, content: &str) -> String {
    format!("{name}, {time}: {}", strip_mentions(content))
}

#[cfg(test)]
mod tests {
    use chrono::Local;

    use super::*;

    #[test]
    fn the_core_shared_mention_cases() {
        use crate::shared_cases::{cases, same, str_at, verdict};
        const FILE: &str = "channel_mentions.json";
        let results = cases(FILE)
            .iter()
            .map(|case| {
                let f = case.take(&["text", "shown", "mentions", "alerts"]);
                let got = strip_mentions(str_at(f, "text").unwrap());
                let want = str_at(f, "shown").unwrap().to_string();
                (case.name.clone(), same(got, want))
            })
            .collect();
        verdict(FILE, results, &[]);

        // Read once, not once from each opening.
        for opening in ["<@", "<@U:u2|", "<@U:u2>"] {
            let long = opening.repeat(200_000);
            assert!(strip_mentions(&long) == long, "{opening}");
        }
    }

    #[test]
    fn the_core_shared_typing_cases() {
        use crate::shared_cases::{cases, same, str_at, verdict};
        const FILE: &str = "channel_typing.json";
        let results = cases(FILE)
            .iter()
            .map(|case| {
                let f = case.take(&["typing", "expected"]);
                let names: Vec<String> = serde_json::from_value(f["typing"].clone()).unwrap();
                let want = str_at(f, "expected").map(str::to_string);
                let got = typing_text(&names, &L10n::new("en"));
                (case.name.clone(), same(got, want))
            })
            .collect();
        verdict(FILE, results, &[]);
    }

    fn message(id: &str, sender: &str, at: i64) -> ChannelMessageDto {
        serde_json::from_value(serde_json::json!({
            "id": id, "channelId": "c1", "createdAtMs": at, "senderKey": sender,
        }))
        .unwrap()
    }

    fn reply(message_id: &str) -> ChannelAppReplyEvent {
        serde_json::from_value(serde_json::json!({
            "channelId": "c1", "messageId": message_id, "appId": "a1", "reply": {},
        }))
        .unwrap()
    }

    fn starts(rows: &[TimelineRow]) -> Vec<(String, bool)> {
        rows.iter()
            .filter_map(|r| match r {
                TimelineRow::Message { id, group_start } => Some((id.clone(), *group_start)),
                _ => None,
            })
            .collect()
    }

    #[test]
    fn a_senders_run_shares_one_heading_until_a_gap_or_another_sender() {
        let noon = Local.with_ymd_and_hms(2026, 11, 10, 12, 0, 0).unwrap();
        let t = noon.timestamp_millis();
        let messages = vec![
            message("a", "u1", t),
            message("b", "u1", t + 60_000),
            message("c", "u2", t + 120_000),
            message("d", "u2", t + 120_000 + GROUP_WINDOW_MS + 1),
            message("e", "u2", t + 120_000 + GROUP_WINDOW_MS + 2),
        ];
        let rows = channel_rows(&messages, &[reply("d")], true, true, false, &noon);
        assert_eq!(rows[0], TimelineRow::Older);
        assert_eq!(rows[1], TimelineRow::Day(noon.date_naive()));
        assert_eq!(
            starts(&rows),
            [
                ("a".into(), true),
                ("b".into(), false),
                ("c".into(), true),
                ("d".into(), true),
                // After an app's private answer, a new group.
                ("e".into(), true),
            ]
        );
        assert!(rows.iter().any(|r| r.key() == "r-d-a1"));
    }

    #[test]
    fn the_cores_shared_heading_cases() {
        use crate::shared_cases::{cases, same, str_at, verdict};
        const FILE: &str = "channel_post_headings.json";
        let results = cases(FILE)
            .iter()
            .map(|case| {
                let f = case.take(&["posts", "headings"]);
                let posts = f["posts"].as_array().unwrap();
                let mut answered = vec![];
                let mut now = Local::now();
                let messages: Vec<ChannelMessageDto> = posts
                    .iter()
                    .enumerate()
                    .map(|(i, post)| {
                        let post = post.as_object().unwrap();
                        let at: chrono::NaiveDateTime =
                            str_at(post, "at").unwrap().parse().unwrap();
                        now = at.and_local_timezone(Local).unwrap();
                        let id = format!("m{i}");
                        if post.contains_key("appAnswered") {
                            answered.push(reply(&id));
                        }
                        let sender = str_at(post, "sender").unwrap();
                        let mut message = message(&id, sender, now.timestamp_millis());
                        message.reply_to_id = post.get("answers").map(|_| "a1".to_string());
                        message
                    })
                    .collect();
                let rows = channel_rows(&messages, &answered, false, true, false, &now);
                let got: Vec<bool> = starts(&rows)
                    .into_iter()
                    .map(|(_, starts)| starts)
                    .collect();
                let want: Vec<bool> = serde_json::from_value(f["headings"].clone()).unwrap();
                (case.name.clone(), same(got, want))
            })
            .collect();
        verdict(FILE, results, &[]);
    }

    #[test]
    fn each_day_gets_its_heading_and_an_empty_channel_says_so() {
        let one = Local.with_ymd_and_hms(2026, 11, 9, 23, 59, 0).unwrap();
        let two = Local.with_ymd_and_hms(2026, 11, 10, 0, 1, 0).unwrap();
        let rows = channel_rows(
            &[
                message("a", "u1", one.timestamp_millis()),
                message("b", "u1", two.timestamp_millis()),
            ],
            &[],
            false,
            true,
            false,
            &two,
        );
        let keys: Vec<String> = rows.iter().map(TimelineRow::key).collect();
        assert_eq!(keys, ["day-2026-11-09", "m-a", "day-2026-11-10", "m-b"]);
        assert_eq!(starts(&rows), [("a".into(), true), ("b".into(), true)]);
        assert_eq!(
            channel_rows(&[], &[], false, true, false, &two),
            [TimelineRow::Empty]
        );
        assert!(channel_rows(&[], &[], false, false, false, &two).is_empty());
    }

    /// What wasn't sent stands under it.
    #[test]
    fn why_nothing_could_be_read_stands_over_what_was_not_sent() {
        let noon = Local.with_ymd_and_hms(2026, 11, 10, 12, 0, 0).unwrap();
        let t = noon.timestamp_millis();
        let unsent = [message("a", "u1", t)];
        let keys =
            |rows: Vec<TimelineRow>| -> Vec<String> { rows.iter().map(TimelineRow::key).collect() };
        let unread = TimelineRow::Unread.key();
        assert_eq!(
            keys(channel_rows(&unsent, &[], false, true, true, &noon)),
            [unread.as_str(), "day-2026-11-10", "m-a"]
        );
        let parent = message("p", "u1", t - 1);
        assert_eq!(
            keys(thread_rows(Some(&parent), &unsent, &[], false, true, &noon)),
            ["p-p", unread.as_str(), "m-a"]
        );
    }

    #[test]
    fn a_thread_starts_with_its_parent() {
        let t = 1_790_000_000_000;
        let parent = message("p", "u1", t);
        let rows = thread_rows(
            Some(&parent),
            &[message("r1", "u2", t + 1)],
            &[],
            false,
            false,
            &Local::now(),
        );
        let keys: Vec<String> = rows.iter().map(TimelineRow::key).collect();
        assert_eq!(keys, ["p-p", "replies", "m-r1"]);
    }

    #[test]
    fn a_splice_keeps_what_did_not_change_at_either_end() {
        let k = |v: &[&str]| v.iter().map(|s| s.to_string()).collect::<Vec<_>>();
        assert_eq!(
            splice_range(&k(&["a", "b", "c"]), &k(&["a", "b", "c", "d"])),
            (3, 0)
        );
        assert_eq!(
            splice_range(&k(&["older", "a", "b"]), &k(&["older", "z", "a", "b"])),
            (1, 2)
        );
        assert_eq!(splice_range(&k(&["a", "b"]), &k(&["a", "b"])), (2, 0));
        assert_eq!(splice_range(&k(&["a"]), &k(&[])), (0, 0));
        assert_eq!(initials("Riley Example"), "RE");
        assert_eq!(initials("juniper"), "J");
        assert_eq!(initials(""), "?");
    }
}
