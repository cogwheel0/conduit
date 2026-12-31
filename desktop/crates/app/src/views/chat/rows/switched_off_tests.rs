//! An answer and a question offer nothing the chat's abilities say the account
//! may not do.

use conduit_protocol::ChatAbilities;

use super::*;
use crate::stores::chat::empty_block;

#[test]
fn a_message_offers_only_what_the_chats_abilities_leave_it() {
    use MessageAction as A;
    let item = RowItem {
        blocks: vec![conduit_protocol::MessageBlockDto {
            markdown: Some("High water is at noon.".into()),
            ..empty_block(MessageBlockKind::Text)
        }],
        text: "High water is at noon.".into(),
        stored: true,
        last_answer: true,
        runs_again: true,
        retry_without_effort: true,
        continuable: true,
        ..Default::default()
    };
    let all = ChatAbilities {
        rate: true,
        branch: true,
        continue_response: true,
        ..Default::default()
    };
    let l10n = crate::l10n::L10n::new("en");
    let offer = |abilities: ChatAbilities| {
        let flags = RowFlags {
            can_branch: true,
            can_run_again: true,
            abilities,
            ..Default::default()
        };
        (
            AnswerActions::offered(&item, &flags, true, true, &l10n),
            flags.can_edit(),
        )
    };
    let (full, edits) = offer(all.clone());
    assert!(edits && full.rate && full.regenerate_with);
    let without = |gone: &[A]| -> Vec<A> {
        (full.available.iter().copied())
            .filter(|a| !gone.contains(a))
            .collect()
    };
    for a in [
        A::ReadAloud,
        A::Regenerate,
        A::RetryWithoutEffort,
        A::EditAnswer,
    ] {
        assert!(full.available.contains(&a), "{a:?}");
    }

    let (got, edits) = offer(ChatAbilities {
        edit_messages: false,
        ..all.clone()
    });
    assert!(!edits && got.regenerate_with);
    assert_eq!(got.available, without(&[A::EditAnswer]));

    let (got, edits) = offer(ChatAbilities {
        regenerate: false,
        ..all.clone()
    });
    assert!(edits && !got.regenerate_with);
    // Continue Response has a permission of its own.
    assert_eq!(
        got.available,
        without(&[A::Regenerate, A::RetryWithoutEffort])
    );

    let (got, _) = offer(ChatAbilities {
        read_aloud: false,
        ..all.clone()
    });
    assert_eq!(got.available, without(&[A::ReadAloud]));

    let (got, _) = offer(ChatAbilities { rate: false, ..all });
    assert!(!got.rate);
    assert_eq!(got.available, full.available);
}

/// A temporary chat's answer can be asked for again, but has no branch, edit
/// or rating.
#[test]
fn a_temporary_chat_runs_an_answer_again_and_no_more() {
    use MessageAction as A;
    let item = RowItem {
        stored: true,
        last_answer: true,
        runs_again: true,
        retry_without_effort: true,
        continuable: true,
        text: "High water is at noon.".into(),
        ..Default::default()
    };
    let flags = RowFlags {
        can_run_again: true,
        abilities: ChatAbilities {
            fork: true,
            rate: true,
            branch: true,
            delete_messages: true,
            continue_response: true,
            ..Default::default()
        },
        ..Default::default()
    };
    let l10n = crate::l10n::L10n::new("en");
    let offer = AnswerActions::offered(&item, &flags, true, true, &l10n);
    for (action, offered) in [
        (A::Regenerate, true),
        (A::RetryWithoutEffort, true),
        (A::Fork, false),
        (A::EditAnswer, false),
        (A::ContinueResponse, false),
        (A::Delete, false),
    ] {
        assert_eq!(offer.available.contains(&action), offered, "{action:?}");
    }
    assert!(offer.regenerate_with && !offer.rate && !flags.can_edit());
}

/// The answer being read aloud keeps its Stop, also where the account may have
/// none read any more.
#[test]
fn an_answer_being_read_can_still_be_stopped() {
    let item = RowItem {
        key: "a1".into(),
        blocks: vec![conduit_protocol::MessageBlockDto {
            markdown: Some("High water is at noon.".into()),
            ..empty_block(MessageBlockKind::Text)
        }],
        text: "High water is at noon.".into(),
        stored: true,
        ..Default::default()
    };
    let l10n = crate::l10n::L10n::new("en");
    for (reading, stays) in [(None, false), (Some("a1"), true), (Some("a2"), false)] {
        let flags = RowFlags {
            reading: reading.map(Into::into),
            abilities: ChatAbilities {
                read_aloud: false,
                ..Default::default()
            },
            ..Default::default()
        };
        let offer = AnswerActions::offered(&item, &flags, true, true, &l10n);
        let offered = offer.available.contains(&MessageAction::ReadAloud);
        assert_eq!(offered, stays, "{reading:?}");
    }
}

/// Another answer of a comparison has Rate This Answer… only where the account
/// may rate.
#[test]
fn a_comparisons_other_answer_is_rated_only_where_the_account_may() {
    let item = RowItem {
        stored: true,
        ..Default::default()
    };
    let of = ColumnOf {
        current: false,
        message: "q1".into(),
        versions: vec!["b1".into()],
        version: (1, 1),
        row_writes: false,
    };
    for rate in [true, false] {
        let flags = RowFlags {
            can_branch: true,
            can_run_again: true,
            abilities: ChatAbilities {
                rate,
                ..Default::default()
            },
            ..Default::default()
        };
        assert_eq!(ColumnOffer::of(&flags, &item, &of).rates, rate);
    }
}

/// A menu that was open as something was switched off doesn't do it any more.
#[test]
fn a_command_goes_by_what_the_account_may_do_as_it_runs() {
    use super::super::actions::{RowCommand as C, allowed};
    let none = ChatAbilities {
        regenerate: false,
        edit_messages: false,
        delete_messages: false,
        read_aloud: false,
        ..Default::default()
    };
    let all = ChatAbilities {
        delete_messages: true,
        ..Default::default()
    };
    for command in [
        C::Regenerate(None),
        C::RetryWithoutEffort,
        C::EditAnswer,
        C::Delete,
        C::ReadAloud,
    ] {
        assert!(allowed(&all, &command, false), "{command:?}");
        assert!(!allowed(&none, &command, false), "{command:?}");
    }
    assert!(allowed(&none, &C::ReadAloud, true), "it can't be stopped");
    assert!(allowed(&none, &C::Fork, false));
}
