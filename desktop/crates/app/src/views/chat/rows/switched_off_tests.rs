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
