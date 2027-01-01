//! What the page on screen talks to, and so whose absence is news there.

use gpui_kit::App;

use crate::stores::Stores;
use crate::stores::composer::{ComposerStore, is_hermes_agent_id};
use crate::stores::navigation::{AreaItem, Selection};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum TalksTo {
    /// The account's server.
    Server,
    /// A server of its own, over the network: Hermes, a Direct connection, Apple's cloud.
    Elsewhere,
    /// Something on this computer, which needs no network.
    Here,
}

impl TalksTo {
    /// The main window's page. `composer`: its chat pane's.
    pub fn of_page(stores: &Stores, composer: &ComposerStore, cx: &App) -> Self {
        match stores.navigation.read(cx).selection() {
            Selection::Chat(_)
            | Selection::New { .. }
            | Selection::Area(AreaItem::HermesSession(_)) => Self::of_chat(stores, composer, cx),
            Selection::Area(
                AreaItem::HermesRoom(_)
                | AreaItem::HermesBot(_)
                | AreaItem::HermesHidden
                | AreaItem::HermesJobs
                | AreaItem::HermesCapabilities,
            ) => Self::hermes(stores, cx),
            Selection::Area(_) => Self::Server,
        }
    }

    /// Where the next message of `composer` goes, an `@` model's first. The account's server
    /// while that isn't known yet: the chosen model named is the last chat's until then.
    pub fn of_chat(stores: &Stores, composer: &ComposerStore, cx: &App) -> Self {
        let session = (composer.chat_id()).is_some_and(|id| id.starts_with("local:hermes_"));
        let known = composer.mention.is_some() || composer.list_answered();
        let model = composer.next_model().filter(|_| known);
        if session || model.is_some_and(|m| is_hermes_agent_id(&m.id)) {
            return Self::hermes(stores, cx);
        }
        let Some(model) = model.filter(|m| m.from_device) else {
            return Self::Server;
        };
        // `direct:<connection>:<model>`
        let connection = model.id.split(':').nth(1).unwrap_or_default();
        if connection == "apple-on-device" {
            return Self::Here;
        }
        let direct = stores.session.read(cx).direct.as_ref();
        Self::at(
            direct
                .and_then(|d| d.connections.iter().find(|c| c.id == connection))
                .map(|c| c.base_url.as_str()),
        )
    }

    fn hermes(stores: &Stores, cx: &App) -> Self {
        let hermes = stores.session.read(cx).hermes.as_ref();
        Self::at(hermes.map(|h| h.base_url.as_str()))
    }

    fn at(address: Option<&str>) -> Self {
        let url = address.and_then(|a| url::Url::parse(a).ok());
        let here = url.is_some_and(|url| match url.host() {
            Some(url::Host::Domain(name)) => name.eq_ignore_ascii_case("localhost"),
            Some(url::Host::Ipv4(ip)) => ip.is_loopback(),
            Some(url::Host::Ipv6(ip)) => ip.is_loopback(),
            None => false,
        });
        if here { Self::Here } else { Self::Elsewhere }
    }

    /// Whether the offline notice is true here: the account's server is away, and either
    /// that one is needed, or the network is and has gone.
    pub fn misses(self, stores: &Stores, cx: &App) -> bool {
        stores.session.read(cx).server_unreachable(cx)
            && match self {
                Self::Server => true,
                Self::Elsewhere => stores.connection.read(cx).online() == Some(false),
                Self::Here => false,
            }
    }
}
