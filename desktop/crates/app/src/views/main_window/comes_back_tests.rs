//! What the window asks for as it comes to the front again.

use conduit_protocol::methods::{ChatsList, SystemNetwork};
use gpui_kit::TestAppContext;
use serde_json::json;

use super::chat_menu_tests::{bench, chats};

/// The daemon hears of it, too: another address of the server may be the
/// better one by now.
#[gpui_kit::test]
fn the_chats_are_listed_and_the_address_looked_at_again(cx: &mut TestAppContext) {
    let daemon = chats();
    let (stores, _, vcx) = bench(&daemon, cx);
    vcx.update(|window, _| window.activate_window());
    vcx.run_until_parked();
    stores
        .connection
        .update(vcx, |c, _| c.set_connected_for_test());
    let before = daemon.calls::<ChatsList>().len();
    vcx.deactivate_window();
    vcx.run_until_parked();
    assert_eq!(daemon.calls::<ChatsList>().len(), before);
    assert!(daemon.calls::<SystemNetwork>().is_empty());
    vcx.update(|window, _| window.activate_window());
    vcx.run_until_parked();
    assert_eq!(daemon.calls::<ChatsList>().len(), before + 1);
    assert_eq!(
        daemon.calls::<SystemNetwork>(),
        vec![json!({"online": true})]
    );
}
