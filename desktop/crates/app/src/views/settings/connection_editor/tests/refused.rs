//! What a personal connection's Save was refused for: heard, and in view.

use gpui_kit::{TestAppContext, VisualTestContext, px, size};

use super::{bench, draw_sheet, entry, methods, open, open_with, sheet};
use crate::views::sheet::bench::{drawn, in_view, scrolled};

/// What Save was refused for is in view in a window too low for the form, on every
/// press, whichever field it names.
#[gpui_kit::test]
fn what_a_save_is_refused_for_comes_into_view(cx: &mut TestAppContext) {
    for (field, issue, place, away) in [
        ("spec", "specInvalid", "connection-spec-issue", 0.),
        ("url", "urlInvalid", "field-refused", 1.),
    ] {
        let (daemon, stores, vcx) = bench(cx);
        daemon.on::<methods::IntegrationsSave>(move |_| {
            let mut e = conduit_daemon::RpcError::internal("the form has a problem");
            e.args.insert(field.into(), issue.into());
            Err(e)
        });
        let sheet = open(&stores, None, vcx);
        sheet.update(vcx, |s, cx| {
            s.spec_type = "json".into();
            cx.notify();
        });
        let window = vcx.update(|_, cx| sheet::current_window(cx)).unwrap();
        let vcx = VisualTestContext::from_window(window, vcx).into_mut();
        vcx.simulate_resize(size(px(600.), px(260.)));
        drawn(vcx);
        for press in 1..=2 {
            scrolled(away, vcx);
            if press == 2 {
                assert!(!in_view(place, vcx), "the premise: {field} is out of view");
            }
            sheet.update(vcx, |s, cx| s.save(cx));
            drawn(vcx);
            assert!(in_view(place, vcx), "{field}, press {press}");
        }
        vcx.update(|_, cx| sheet::dismiss(cx));
    }
}

/// A Save refused twice in the same words, with no edit between, is
/// heard twice, whichever field it names (the JSON document, the URL);
/// a redraw says nothing more.
#[gpui_kit::test]
fn each_refusal_is_heard(cx: &mut TestAppContext) {
    use conduit_components::announce::AnnouncementLog;
    let l = crate::l10n::L10n::new("en");
    for (field, issue, refused) in [
        ("spec", "specInvalid", l.personal_connections_spec_invalid()),
        ("url", "urlInvalid", l.personal_connections_url_invalid()),
    ] {
        let (daemon, stores, vcx) = bench(cx);
        vcx.update(|_, cx| AnnouncementLog::install(cx));
        daemon.on::<methods::IntegrationsSave>(move |_| {
            let mut e = conduit_daemon::RpcError::internal("the form has a problem");
            e.args.insert(field.into(), issue.into());
            Err(e)
        });
        let sheet = open(&stores, None, vcx);
        if field == "spec" {
            sheet.update(vcx, |s, cx| {
                s.spec_type = "json".into();
                cx.notify();
            });
        }
        let heard = |vcx: &mut VisualTestContext| {
            vcx.update(|_, cx| AnnouncementLog::texts(cx))
                .iter()
                .filter(|t| t.as_ref() == refused)
                .count()
        };
        for _ in 0..2 {
            sheet.update(vcx, |s, cx| s.save(cx));
            vcx.run_until_parked();
            draw_sheet(vcx);
        }
        draw_sheet(vcx);
        assert_eq!(heard(vcx), 2, "the second {field} refusal was not heard");
        vcx.update(|_, cx| sheet::dismiss(cx));
    }
}

/// The question before a connection is deleted is one account's: the list is told to
/// delete it only for that one.
#[gpui_kit::test]
fn a_connection_is_deleted_for_the_account_that_was_asked(cx: &mut gpui_kit::TestAppContext) {
    use std::cell::Cell;
    use std::rc::Rc;

    use super::super::Change;
    use crate::stores::accounts::tests::other;
    use crate::views::sheet::bench::wrongly_asked;
    let mut wrong = vec![];
    for next in [None, Some(other())] {
        let (_daemon, stores, vcx) = bench(cx);
        let told = Rc::new(Cell::new(0));
        let tells = told.clone();
        let tell = Rc::new(move |change, _: &mut gpui_kit::App| {
            tells.set(tells.get() + usize::from(matches!(change, Change::Delete(_))))
        });
        let sheet = open_with(&stores, Some(entry(true, true)), tell, vcx);
        wrong.extend(wrongly_asked(
            &stores,
            next,
            || told.get(),
            vcx,
            |vcx| sheet.update_in(vcx, |s, window, cx| s.delete(window, cx)),
        ));
        vcx.update(|_, cx| sheet::dismiss(cx));
        vcx.run_until_parked();
    }
    assert!(wrong.is_empty(), "{wrong:#?}");
}
