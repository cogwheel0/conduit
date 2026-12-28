//! `system.capabilities` with the rule for pages (`Capabilities::embed_rule`)
//! only while it is `account`'s: the answer doesn't say whose it is, and on a
//! switch the daemon may have the next account's before it tells of the account.

use conduit_daemon::RpcError;
use conduit_protocol::{Capabilities, NoParams, methods};

use crate::stores::accounts::scope_of;
use crate::stores::rpc::Rpc;

/// The account list is read after the capabilities: still `account` then, they
/// were its own.
pub async fn capabilities(rpc: Rpc, account: Option<String>) -> Result<Capabilities, RpcError> {
    let mut capabilities = rpc.call::<methods::SystemCapabilities>(&NoParams).await?;
    if capabilities.embed_rule.is_some() {
        let list = rpc.call::<methods::AccountsList>(&NoParams).await?;
        if scope_of(&list) != account {
            capabilities.embed_rule = None;
        }
    }
    Ok(capabilities)
}

#[cfg(test)]
mod tests {
    use conduit_protocol::AccountList;
    use gpui_kit::TestAppContext;

    use super::*;
    use crate::stores::rpc::fake::FakeDaemon;

    #[gpui_kit::test]
    fn a_rule_is_taken_only_from_the_account_it_was_asked_for(cx: &mut TestAppContext) {
        let read = |listed: &str, cx: &mut TestAppContext| {
            let daemon = FakeDaemon::new();
            daemon.returns::<methods::SystemCapabilities>(Capabilities {
                notes: true,
                embed_rule: Some(String::new()),
                ..Default::default()
            });
            let list: AccountList = serde_json::from_value(serde_json::json!({
                "accounts": [],
                "activeAccountId": listed,
            }))
            .unwrap();
            daemon.returns::<methods::AccountsList>(list);
            let answer = capabilities(daemon.rpc(), Some("avery".into()));
            cx.foreground_executor().block_test(answer).unwrap()
        };
        assert_eq!(read("avery", cx).embed_rule.as_deref(), Some(""));
        let other = read("blake", cx);
        assert_eq!(other.embed_rule, None);
        assert!(other.notes, "what else it says stays");
    }
}
