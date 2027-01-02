//! Two changes of the profile whose answers cross.

use super::*;

/// The name and the photo are saved while a status is on its way: each answer brings only
/// what was asked for with it, whichever comes last.
#[gpui_kit::test]
fn each_answer_takes_only_what_is_its_own(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    let profile = |name: &str, status: &str| {
        serde_json::json!({"id": "u1", "name": name, "statusEditable": true,
                           "statusMessage": status})
    };
    for status_last in [true, false] {
        let first = profile("Avery", "Planting");
        daemon.on::<methods::ProfileGet>(move |_| Ok(first.clone()));
        // Neither knows of the other.
        let named = profile("Avery Q", "Planting");
        daemon.on::<methods::ProfileUpdate>(move |_| Ok(named.clone()));
        let set = profile("Avery", "Watering");
        daemon.on::<methods::ProfileSetStatus>(move |_| Ok(set.clone()));
        let temp = crate::temp_dir_for_test();
        let scratch = temp.path().to_path_buf();
        let stores = cx.update(|cx| {
            crate::views::test_globals(cx);
            Stores::for_test(daemon.rpc(), &scratch, cx)
        });
        let (view, vcx) =
            cx.add_window_view(move |window, cx| ProfilePane::new(stores, window, cx));
        vcx.run_until_parked();
        let status = daemon.hold::<methods::ProfileSetStatus>();
        let details = daemon.hold::<methods::ProfileUpdate>();
        view.update_in(vcx, |p, window, cx| {
            p.status_message
                .update(cx, |i, cx| i.set_value("Watering", window, cx));
            p.set_status(false, window, cx);
            p.name
                .update(cx, |i, cx| i.set_value("Avery Q", window, cx));
            p.save(window, cx);
        });
        let (sooner, later) = match status_last {
            true => (details, status),
            false => (status, details),
        };
        for held in [sooner, later] {
            held.release();
            vcx.run_until_parked();
            let message = view.read_with(vcx, |p, _| {
                p.profile.as_ref().unwrap().status_message.clone()
            });
            assert_eq!(message.as_deref(), Some("Watering"), "last: {status_last}");
        }
        view.read_with(vcx, |p, _| {
            let name = &p.profile.as_ref().unwrap().name;
            assert_eq!(name, "Avery Q", "status last: {status_last}");
        });
    }
}
