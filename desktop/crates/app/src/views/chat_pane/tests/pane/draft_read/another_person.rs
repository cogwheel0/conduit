//! Another person signs in to an account whose id stays.

use super::*;

/// Another person signs in to the account in charge, with the window still there or in
/// the next one, whatever is open: that and the search go, as with another account. For
/// the same person they stay. The account has a saved sign-in: the list says all along
/// that it has a session, and only the word for who is in charge changes.
#[gpui_kit::test]
fn what_is_shown_starts_over_for_another_person_only(cx: &mut TestAppContext) {
    use crate::stores::accounts::tests::{account, list};
    use crate::stores::navigation::{AreaItem, Selection};
    use conduit_protocol::AccountList;
    for (same, goes, note) in [true, false]
        .into_iter()
        .flat_map(|same| [(same, false), (same, true)])
        .flat_map(|(same, goes)| [(same, goes, false), (same, goes, true)])
    {
        let (daemon, stores, pane, vcx) = bench(cx);
        vcx.update(|_, cx| crate::stores::chat_list::follow_person(&stores, cx));
        let accounts = two_accounts(&daemon);
        let in_charge = |word: &str| AccountList {
            in_charge: word.into(),
            ..list(vec![account("a", "Avery", true, true)])
        };
        types_in_new_chat(&accounts, &stores, &pane, vcx);
        stores
            .accounts
            .update(vcx, |a, cx| a.adopt(in_charge("before"), cx));
        let mut pane = Some(pane);
        stores.navigation.update(vcx, |n, cx| match note {
            true => n.open_item(AreaItem::Note("n1".into()), cx),
            false => n.open("c1", cx),
        });
        stores
            .chat_list
            .update(vcx, |c, cx| c.set_query("lantern", cx));
        vcx.run_until_parked();
        let before = stores
            .navigation
            .read_with(vcx, |n, _| n.selection().clone());
        for has in [false, true] {
            {
                let mut there = accounts.lock().unwrap();
                there.no_session = !has;
                if !same {
                    there.kept_in = Some("second".into());
                }
            }
            let word = if has { "again" } else { "before" };
            stores
                .accounts
                .update(vcx, |a, cx| a.adopt(in_charge(word), cx));
            if goes && !has {
                drop(pane.take());
                vcx.update(|window, _| window.remove_window());
            }
            vcx.run_until_parked();
            if goes && has {
                pane = Some(pane_in_a_window(&stores, &mut vcx.cx).0);
                vcx.run_until_parked();
            }
        }
        let query = stores
            .chat_list
            .read_with(vcx, |c, _| c.query().to_string());
        let open = stores
            .navigation
            .read_with(vcx, |n, _| n.selection().clone());
        let kept = ("lantern".to_string(), before);
        let over = (String::new(), Selection::New { temporary: false });
        assert_eq!(
            (query, open),
            if same { kept } else { over },
            "same: {same}, the window goes: {goes}, a note: {note}"
        );
    }
}
