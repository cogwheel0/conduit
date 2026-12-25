//! Two servers at one host are told apart by their names in the lists, which
//! have the port, wherever an account or its server is shown.

use conduit_protocol::{LibreChatAccountSummary, methods};
use gpui_kit::TestAppContext;
use serde_json::json;

use crate::stores::accounts::tests::{account, list};
use crate::views::accounts::{account_row, libre_chat_account_row};
use crate::views::settings::server_sheet::{self, ServerSheet};
use crate::views::sheet::{self, SheetBody as _, bench::bench};

#[gpui_kit::test]
fn two_servers_at_one_host_are_named_apart(cx: &mut TestAppContext) {
    let (daemon, stores, vcx) = bench(cx);
    let on = |id: &str, port: u16| {
        let mut a = account(id, "Avery", id == "a", true);
        a.server_id = format!("srv-{port}");
        a.connection.name = format!("10.0.0.2:{port}");
        a.connection.url = format!("http://10.0.0.2:{port}");
        a
    };
    let two = vec![on("a", 3000), on("b", 8080)];
    let libre_chat: LibreChatAccountSummary = serde_json::from_value(json!({
        "id": "lc", "baseUrl": "http://10.0.0.2:3080", "title": "10.0.0.2:3080",
    }))
    .unwrap();
    vcx.update(|_, cx| {
        let shown = [
            account_row(&two[0], cx).server,
            account_row(&two[1], cx).server,
            libre_chat_account_row(&libre_chat, cx).server,
        ];
        assert_eq!(shown, ["10.0.0.2:3000", "10.0.0.2:8080", "10.0.0.2:3080"]);
    });

    // The server's sheet is headed by the name in the lists; its field keeps
    // the saved one, which it edits.
    stores.accounts.update(vcx, |a, cx| a.adopt(list(two), cx));
    daemon.returns::<methods::ServersAddressesList>(
        serde_json::from_value(json!({
            "serverId": "srv-8080", "name": "10.0.0.2", "removable": true,
            "addresses": [{"id": "e1", "url": "http://10.0.0.2:8080", "inUse": true}],
        }))
        .unwrap(),
    );
    let s = stores.clone();
    vcx.update(|window, cx| server_sheet::open(&s, "srv-8080", window, cx));
    vcx.run_until_parked();
    vcx.update(|_, cx| {
        let sheet = sheet::current::<ServerSheet>(cx).expect("the sheet is down");
        let sheet = sheet.read(cx);
        assert_eq!(sheet.label(cx), "10.0.0.2:8080");
        assert_eq!(sheet.name.read(cx).value(), "10.0.0.2");
    });
}
