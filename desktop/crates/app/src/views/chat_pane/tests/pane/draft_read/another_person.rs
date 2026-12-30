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

/// Lists the account in charge as `Accounts::said`.
fn lists_accounts(daemon: &FakeDaemon, accounts: &Arc<Mutex<Accounts>>) {
    use crate::stores::accounts::tests::{account, list};
    let there = accounts.clone();
    daemon.on::<methods::AccountsList>(move |_| {
        let there = there.lock().unwrap();
        let (word, ended) = there.said.clone();
        let mut all = list(vec![account(&there.in_charge, "Avery", true, !ended)]);
        all.in_charge = word;
        Ok(serde_json::to_value(all).unwrap())
    });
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
        lists_accounts(&daemon, &accounts);
        let in_charge = |word: &str| AccountList {
            in_charge: word.into(),
            ..list(vec![account("a", "Avery", true, true)])
        };
        types_in_new_chat(&accounts, &stores, &pane, vcx);
        accounts.lock().unwrap().said.0 = "before".into();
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
            accounts.lock().unwrap().said.0 = word.into();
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
/// stored drafts, and neither does the one after that. For the same person they stay. So
/// it is with a window made anew before each, whose box knows of no sign-in before. With
/// a saved sign-in the list doesn't say that the session ended.
#[gpui_kit::test]
fn words_typed_after_the_session_ended_are_not_the_next_persons(cx: &mut TestAppContext) {
    use crate::stores::accounts::tests::{account, list};
    use conduit_protocol::AccountList;
    for (told, anew) in [(true, false), (false, false), (true, true), (false, true)] {
        let (daemon, stores, mut pane, mut vcx) = bench(cx);
        vcx.update(|_, cx| crate::stores::chat_list::follow_person(&stores, cx));
        let accounts = two_accounts(&daemon);
        lists_accounts(&daemon, &accounts);
        types_in_new_chat(&accounts, &stores, &pane, vcx);
        let says = |word: String, has: bool, vcx: &mut VisualTestContext| {
            accounts.lock().unwrap().said = (word.clone(), !has);
            stores.accounts.update(vcx, |a, cx| {
                let all = list(vec![account("a", "Avery", true, has)]);
                let in_charge = word;
                a.adopt(AccountList { in_charge, ..all }, cx)
            });
            vcx.run_until_parked();
        };
        let types = |words: &str, pane: &Entity<ChatPane>, vcx: &mut VisualTestContext| {
            pane.update_in(vcx, |p, window, cx| p.focus_composer(window, cx));
            vcx.simulate_input(words);
            wait_past_saves(vcx);
        };
        let stored = || accounts.lock().unwrap().drafts["a"].clone();
        says("sign-in 0".into(), true, vcx);
        wait_past_saves(vcx);
        // Whose stored drafts the account has, one sign-in after the other.
        let mut before = "first";
        for (n, person) in ["first", "second", "second", "third", "third"]
            .into_iter()
            .enumerate()
        {
            let at = format!(
                "told: {told}, a window anew: {anew}, sign-in {}: {person}",
                n + 1
            );
            if anew {
                vcx.update(|window, _| window.remove_window());
                vcx.run_until_parked();
                let last = vcx;
                (pane, vcx) = pane_in_a_window(&stores, &mut last.cx);
                wait_past_saves(vcx);
            }
            let had = stored();
            accounts.lock().unwrap().no_session = true;
            if told {
                says(format!("ended {n}"), false, vcx);
            }
            types(" and more", &pane, vcx);
            assert_eq!(stored(), had, "{at}");
            let same = person == before;
            let own = if same {
                had.clone()
            } else {
                format!("Of the {person}")
            };
            {
                let mut there = accounts.lock().unwrap();
                there.no_session = false;
                there.kept_in = Some(person.into());
                there.drafts.insert("a".into(), own.clone());
            }
            says(format!("sign-in {}", n + 1), true, vcx);
            vcx.executor()
                .advance_clock(std::time::Duration::from_secs(15));
            wait_past_saves(vcx);
            let has = if same { format!("{own} and more") } else { own };
            let in_box = pane.read_with(vcx, |p, cx| p.composer.read(cx).text(cx));
            assert_eq!((stored(), in_box), (has.clone(), has.clone()), "{at}");
            types(" since", &pane, vcx);
            assert_eq!(stored(), format!("{has} since"), "{at}");
            before = person;
        }
    }
}
