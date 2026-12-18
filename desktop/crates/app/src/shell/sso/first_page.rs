//! Whether a sign-in window reloads its first page when its Tailscale web
//! view rule changes (#1860).

use conduit_protocol::TailscaleWebViewProxyDto;

/// Whether a window still on its first page loads it again once `next`
/// is its proxy rule. One that opened without a rule tried that page
/// directly, and one whose rule refused it (#1860: no credentials, a
/// port nothing listens on) was kept from it: either loads it again
/// when the rule changes to a proxy that carries it. A window that went
/// on (to a sign-in provider, say) keeps its page.
pub(super) fn loads_first_page_again(
    before: Option<&TailscaleWebViewProxyDto>,
    next: &TailscaleWebViewProxyDto,
    at_start: bool,
) -> bool {
    let carries =
        |cfg: &TailscaleWebViewProxyDto| cfg.enabled && cfg.port > 0 && !cfg.username.is_empty();
    at_start && carries(next) && before.is_none_or(|cfg| !carries(cfg))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn proxy(port: i64, username: &str) -> TailscaleWebViewProxyDto {
        TailscaleWebViewProxyDto {
            enabled: true,
            host: "127.0.0.1".into(),
            port,
            username: username.into(),
            password: if username.is_empty() {
                String::new()
            } else {
                "p".into()
            },
            match_domains: vec!["ai.internal.lan".into()],
            excluded_domains: vec![],
        }
    }

    /// #1860: a window whose rule refused its first page loads it again once
    /// the rule becomes a working proxy, as one that opened with no rule
    /// does; a window that went on keeps its page.
    #[test]
    fn a_first_page_kept_off_by_a_refusing_rule_loads_once_the_proxy_works() {
        let refusing = proxy(1, "");
        let working = proxy(54321, "u");
        assert!(loads_first_page_again(Some(&refusing), &working, true));
        assert!(loads_first_page_again(None, &working, true));
        assert!(!loads_first_page_again(Some(&refusing), &working, false));
        assert!(!loads_first_page_again(
            Some(&working),
            &proxy(54322, "u2"),
            true
        ));
        assert!(!loads_first_page_again(None, &refusing, true));
    }
}
