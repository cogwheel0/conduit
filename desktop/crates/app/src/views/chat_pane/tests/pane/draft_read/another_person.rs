//! Another person signs in to an account whose id stays.

use super::*;

fn a_sidebar(
    stores: &Stores,
    cx: &mut TestAppContext,
) -> Entity<crate::views::sidebar::SidebarView> {
    let s = stores.clone();
    let (view, _) = cx
        .add_window_view(move |window, cx| crate::views::sidebar::SidebarView::new(s, window, cx));
    view
}

/// Another person signs in to the account in charge, with the window still there or in
/// the next one, whatever is open: that and the search go, as with another account. For
/// the same person they stay. The account has a saved sign-in: the list says all along
/// that it has a session, and only the word for who is in charge changes. The sidebar is
/// another one after the sign-in page, and its field has what the list is searched by.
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
        let mut fields = vec![];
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
            if has {
                fields.push(a_sidebar(&stores, &mut vcx.cx));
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
        // One made after that, beside the one from before.
        fields.push(a_sidebar(&stores, &mut vcx.cx));
        vcx.run_until_parked();
        let query = stores
            .chat_list
            .read_with(vcx, |c, _| c.query().to_string());
        let open = stores
            .navigation
            .read_with(vcx, |n, _| n.selection().clone());
        for field in &fields {
            let shown = field.read_with(vcx, |s, cx| (s.searched_words(cx), s.search_shown(cx)));
            assert_eq!(shown, (query.clone(), same), "the field, same: {same}");
        }
        let kept = ("lantern".to_string(), before);
        let over = (String::new(), Selection::New { temporary: false });
        assert_eq!(
            (query, open),
            if same { kept } else { over },
            "same: {same}, the window goes: {goes}, a note: {note}"
        );
    }
}

/// Words typed after the session ended are of who typed them: another person who then
/// signs in to the account finds neither these nor those before in the box or among the
/// stored drafts. With a saved sign-in the list doesn't say that the session ended.
#[gpui_kit::test]
fn words_typed_after_the_session_ended_are_not_the_next_persons(cx: &mut TestAppContext) {
    use crate::stores::accounts::tests::{account, list};
    use conduit_protocol::AccountList;
    for told in [true, false] {
        let (daemon, stores, pane, vcx) = bench(cx);
        vcx.update(|_, cx| crate::stores::chat_list::follow_person(&stores, cx));
        let accounts = two_accounts(&daemon);
        types_in_new_chat(&accounts, &stores, &pane, vcx);
        let says = |word: &str, has: bool, vcx: &mut VisualTestContext| {
            stores.accounts.update(vcx, |a, cx| {
                let all = list(vec![account("a", "Avery", true, has)]);
                let in_charge = word.to_string();
                a.adopt(AccountList { in_charge, ..all }, cx)
            });
            vcx.run_until_parked();
        };
        says("avery", true, vcx);
        accounts.lock().unwrap().no_session = true;
        if told {
            says("nobody", false, vcx);
        }
        vcx.simulate_input(" and more");
        wait_past_saves(vcx);
        {
            let mut there = accounts.lock().unwrap();
            assert_eq!(there.drafts["a"], "Peas first", "told: {told}");
            there.no_session = false;
            there.kept_in = Some("second".into());
            there.drafts.insert("a".into(), "Cleo's own".into());
        }
        says("cleo", true, vcx);
        wait_past_saves(vcx);
        vcx.executor()
            .advance_clock(std::time::Duration::from_secs(15));
        wait_past_saves(vcx);
        let stored = accounts.lock().unwrap().drafts["a"].clone();
        let box_has = pane.read_with(vcx, |p, cx| p.composer.read(cx).text(cx));
        assert_eq!(
            (stored.as_str(), box_has.as_str()),
            ("Cleo's own", "Cleo's own"),
            "told: {told}"
        );
    }
}
