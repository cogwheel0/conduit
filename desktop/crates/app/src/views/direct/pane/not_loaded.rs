//! Attachments, the context limits and Web Search when they couldn't be read.

use conduit_daemon::RpcError;
use conduit_protocol::{DirectOptions, NoParams, WebSearchSettings, methods};
use gpui_kit::{AnyElement, Context};

use super::DirectPane;
use crate::l10n::L10n;
use crate::views::not_loaded;

impl DirectPane {
    pub(super) fn take_search(&mut self, search: Result<WebSearchSettings, RpcError>) {
        self.search_failed = search.is_err();
        match search {
            Ok(w) => self.search = Some(w),
            Err(e) => log::warn!("webSearch.get: {e}"),
        }
    }

    pub(super) fn take_options(&mut self, options: Result<DirectOptions, RpcError>) {
        self.options_failed = options.is_err();
        match options {
            Ok(o) => self.options = Some(o),
            Err(e) => log::warn!("direct.options: {e}"),
        }
    }

    /// The options again; those shown stay where they can't be read.
    pub(super) fn refresh_options(&mut self, cx: &mut Context<Self>) {
        let options = self.rpc(cx).call::<methods::DirectOptions>(&NoParams);
        cx.spawn(async move |this, cx| {
            let options = options.await;
            let _ = this.update(cx, |s, cx| {
                s.take_options(options);
                cx.notify();
            });
        })
        .detach();
    }

    /// In place of the sections `direct.options` fills; none while an older
    /// answer shows them.
    pub(super) fn options_not_loaded(
        &self,
        l10n: &L10n,
        cx: &mut Context<Self>,
    ) -> Option<AnyElement> {
        let failed = self.options_failed && self.options.is_none();
        let retry = self.listener(cx, |s, window, cx| {
            let options = s.rpc(cx).call::<methods::DirectOptions>(&NoParams);
            s.land(options, window, cx, |s, options, _| s.take_options(options));
        });
        failed.then(|| {
            not_loaded::section(
                "direct-options-retry",
                l10n.attachments(),
                l10n.desktop_settings_not_loaded(),
                retry,
                cx,
            )
        })
    }

    pub(super) fn search_not_loaded(
        &self,
        l10n: &L10n,
        cx: &mut Context<Self>,
    ) -> Option<AnyElement> {
        let failed = self.search_failed && self.search.is_none();
        let retry = self.listener(cx, |s, window, cx| {
            let search = s.rpc(cx).call::<methods::WebSearchGet>(&NoParams);
            s.land(search, window, cx, |s, search, _| s.take_search(search));
        });
        failed.then(|| {
            not_loaded::section(
                "direct-search-retry",
                l10n.web_search(),
                l10n.desktop_settings_not_loaded(),
                retry,
                cx,
            )
        })
    }
}
