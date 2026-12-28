//! Whether the Hermes in use has an MCP catalog to add servers from: 1.0
//! removed it.

use conduit_daemon::protocol::NoParams;
use conduit_protocol::methods;
use gpui_kit::{AsyncApp, Context, WeakEntity};

use super::{CatalogAsk, HermesAdminStore};

/// What is known of the catalog of the connection in use.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum McpCatalogOffer {
    #[default]
    Unasked,
    /// Asked, and offered until the answer says otherwise.
    Asked,
    Removed,
}

impl HermesAdminStore {
    /// Reads the catalog beside the servers, to learn whether there is one.
    /// A read that fails leaves it offered: opening it says why.
    pub fn probe_mcp_catalog(&mut self, cx: &mut Context<Self>) {
        let Some(rpc) = self.rpc() else { return };
        if self.mcp_catalog_offer != McpCatalogOffer::Unasked {
            return;
        }
        self.mcp_catalog_offer = McpCatalogOffer::Asked;
        let asked = self.ask_catalog();
        let call = rpc.call::<methods::HermesMcpCatalog>(&NoParams);
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            if !call.await.is_ok_and(|catalog| catalog.removed) {
                return;
            }
            let _ = this.update(cx, |s, cx| s.mcp_catalog_gone(&asked, cx));
        })
        .detach();
    }

    /// The connection `asked` was read from has no catalog: nothing, once
    /// another is in use.
    pub fn mcp_catalog_gone(&mut self, asked: &CatalogAsk, cx: &mut Context<Self>) {
        if self.take_catalog(asked, vec![]) {
            self.mcp_catalog_offer = McpCatalogOffer::Removed;
            self.changed(cx);
        }
    }
}
