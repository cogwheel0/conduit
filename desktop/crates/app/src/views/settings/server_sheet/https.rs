//! The `https` address of each `http` one on a server's sheet, with Use https.

use std::rc::Rc;

use conduit_components::ActiveConduitTheme as _;
use conduit_components::views::kit::Button;
use conduit_protocol::{ServerAddressDto, ServerHttpsOfferRequest, methods};
use gpui_kit::prelude::*;
use gpui_kit::{AnyElement, AsyncApp, Context, SharedString, WeakEntity, Window, div, px};

use super::ServerSheet;
use crate::l10n::ActiveL10n as _;
use crate::views::https_address::is_http;
use crate::views::privacy;

/// What was asked for one saved address, and what there is to offer.
pub(super) struct Offer {
    saved: ServerAddressDto,
    /// None also when that couldn't be told: it is asked for again.
    address: Option<String>,
    asking: bool,
    /// Asked for again meanwhile: once more when this one gives none.
    again: bool,
}

fn same(a: &ServerAddressDto, b: &ServerAddressDto) -> bool {
    a.id == b.id
        && a.url == b.url
        && a.allow_self_signed_certificates == b.allow_self_signed_certificates
        && a.tailscale_routing == b.tailscale_routing
}

impl ServerSheet {
    /// Asks for each `http` address there is nothing to offer for yet, as it is
    /// saved.
    pub(super) fn ask_https(&mut self, cx: &mut Context<Self>) {
        let Some(addresses) = &self.addresses else {
            return;
        };
        let saved = &addresses.addresses;
        self.offers
            .retain(|o| saved.iter().any(|a| same(a, &o.saved)));
        let new: Vec<ServerAddressDto> =
            saved.iter().filter(|a| is_http(&a.url)).cloned().collect();
        for saved in new {
            match self.offers.iter_mut().find(|o| same(&saved, &o.saved)) {
                Some(o) if o.asking => o.again = true,
                Some(o) if o.address.is_some() => {}
                _ => self.ask_https_for(saved, cx),
            }
        }
    }

    fn ask_https_for(&mut self, saved: ServerAddressDto, cx: &mut Context<Self>) {
        let call = self
            .rpc(cx)
            .call::<methods::ServersHttpsOffer>(&ServerHttpsOfferRequest {
                url: saved.url.clone(),
                allow_self_signed_certificates: saved.allow_self_signed_certificates,
                tailscale_routing: saved.tailscale_routing.clone(),
                server_id: Some(self.server_id.clone()),
                endpoint_id: Some(saved.id.clone()),
            });
        self.offers.retain(|o| !same(&saved, &o.saved));
        self.offers.push(Offer {
            saved: saved.clone(),
            address: None,
            asking: true,
            again: false,
        });
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            let address = call.await.ok().and_then(|offer| offer.address);
            let _ = this.update(cx, |s, cx| {
                let Some(o) = s.offers.iter_mut().find(|o| same(&saved, &o.saved)) else {
                    return;
                };
                o.address = address;
                o.asking = false;
                if o.again && o.address.is_none() {
                    s.ask_https_for(saved, cx);
                }
                cx.notify();
            });
        })
        .detach();
    }

    /// Use https for the address `id`: in its editor, whose Save checks it and
    /// asks what there is to ask.
    pub fn use_https(&mut self, id: &str, window: &mut Window, cx: &mut Context<Self>) {
        let address = self
            .offers
            .iter()
            .find(|o| o.saved.id == id)
            .and_then(|o| o.address.clone());
        let (Some(address), false) = (address, self.busy) else {
            return;
        };
        self.edit(Some(id), window, cx);
        if let Some(editor) = self.editor.clone() {
            editor.update(cx, |e, cx| {
                e.url.update(cx, |i, cx| i.set_value(address, window, cx));
                e.save(window, cx);
            });
        }
    }

    pub(super) fn https_offers(&self, cx: &mut Context<Self>) -> Vec<AnyElement> {
        let t = cx.conduit().clone();
        let l10n = cx.l10n().clone();
        let view = cx.entity().downgrade();
        self.offers
            .iter()
            .filter_map(|o| Some((o.saved.id.clone(), o.address.clone()?)))
            .map(|(id, address)| {
                let view = view.clone();
                let button = Button::new(
                    SharedString::from(format!("server-use-https-{id}")),
                    l10n.server_https_offer_accept(),
                )
                .disabled(self.busy)
                .on_click(Rc::new(move |_, window, cx| {
                    let _ = view.update(cx, |s, cx| s.use_https(&id, window, cx));
                }));
                div()
                    .pt(px(8.))
                    // As the section's rows and its footnote.
                    .px(px(12.))
                    .flex()
                    .items_center()
                    .gap(px(12.))
                    .child(
                        div()
                            .flex_1()
                            .min_w_0()
                            .text_size(px(t.metrics.small))
                            .text_color(t.roles.text_subtle)
                            .child(l10n.server_https_offer_message(&privacy::host(&address, cx))),
                    )
                    .child(button)
                    .into_any_element()
            })
            .collect()
    }
}
