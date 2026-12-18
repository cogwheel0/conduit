//! Whether a sign-in window reloads its first page when its Tailscale web
//! view rule changes (#1860).

use conduit_protocol::TailscaleWebViewProxyDto;

/// Whether a window still on its first page, `target`, loads it again once
/// `next` is its proxy rule (none: the system routes it). One that opened
/// without a rule tried that page directly, so it loads it again once a
/// proxy carries it. One whose rule refused it (#1860: no credentials, a
/// port nothing listens on) was kept from it, so it loads it again once a
/// proxy carries it, or no rule refuses it any more: none at all, or one
/// that refuses only other hosts (a server set to Always). A window that
/// went on (to a sign-in provider, say) keeps its page.
pub(super) fn loads_first_page_again(
    before: Option<&TailscaleWebViewProxyDto>,
    next: Option<&TailscaleWebViewProxyDto>,
    at_start: bool,
    target: &str,
) -> bool {
    let carries =
        |cfg: &TailscaleWebViewProxyDto| cfg.enabled && cfg.port > 0 && !cfg.username.is_empty();
    at_start
        && match (before, next) {
            (None, Some(next)) => carries(next),
            (Some(before), next) if !carries(before) => {
                next.is_none_or(|next| carries(next) || !covers(next, target))
            }
            _ => false,
        }
}

/// Whether `rule` applies to `target`'s host, as the web view matches it: a
/// domain names its host and the hosts under it (a leading `.` only those
/// under it), and an excluded domain is left out.
fn covers(rule: &TailscaleWebViewProxyDto, target: &str) -> bool {
    let Some(host) = url::Url::parse(target)
        .ok()
        .and_then(|url| url.host_str().map(str::to_ascii_lowercase))
    else {
        // A page with no host to tell: kept off, as before.
        return true;
    };
    let names = |domain: &String| {
        let domain = domain.trim().to_ascii_lowercase();
        match domain.strip_prefix('.') {
            Some(parent) => host.ends_with(&domain) || host == parent,
            None => host == domain || host.ends_with(&format!(".{domain}")),
        }
    };
    rule.match_domains.iter().any(names) && !rule.excluded_domains.iter().any(names)
}

#[cfg(test)]
mod tests {
    use super::*;

    const T: &str = "https://ai.internal.lan/";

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
        assert!(loads_first_page_again(
            Some(&refusing),
            Some(&working),
            true,
            T
        ));
        assert!(loads_first_page_again(None, Some(&working), true, T));
        assert!(!loads_first_page_again(
            Some(&refusing),
            Some(&working),
            false,
            T
        ));
        assert!(!loads_first_page_again(
            Some(&working),
            Some(&proxy(54322, "u2")),
            true,
            T
        ));
        assert!(!loads_first_page_again(None, Some(&refusing), true, T));
    }

    /// CodeRabbit on #1862: inbuilt Tailscale turned off to use the system
    /// app's, say. A page a refusing rule kept off loads; one a working
    /// proxy carried, or one that never had a rule, is left as it is.
    #[test]
    fn a_first_page_kept_off_by_a_refusing_rule_loads_once_no_rule_is_needed() {
        let refusing = proxy(1, "");
        let working = proxy(54321, "u");
        assert!(loads_first_page_again(Some(&refusing), None, true, T));
        assert!(!loads_first_page_again(Some(&working), None, true, T));
        assert!(!loads_first_page_again(None, None, true, T));
    }

    /// CodeRabbit on #1862: a refusing rule that still names another server
    /// (one set to Always) does not keep a page it does not cover from
    /// loading; one that covers the page does, as do its suffixes.
    #[test]
    fn a_refused_first_page_loads_once_the_rule_no_longer_covers_it() {
        let refusing = proxy(1, "");
        let mut elsewhere = proxy(1, "");
        elsewhere.match_domains = vec!["notes.internal.lan".into(), ".ts.net".into()];
        elsewhere.excluded_domains = vec!["nas.tail1234.ts.net".into()];
        let target = "https://ai.internal.lan/";
        assert!(loads_first_page_again(
            Some(&refusing),
            Some(&elsewhere),
            true,
            target
        ));
        assert!(!loads_first_page_again(
            Some(&refusing),
            Some(&refusing),
            true,
            target
        ));
        assert!(!loads_first_page_again(
            Some(&refusing),
            Some(&elsewhere),
            true,
            "https://lab.tail1234.ts.net/"
        ));
        assert!(loads_first_page_again(
            Some(&refusing),
            Some(&elsewhere),
            true,
            "https://nas.tail1234.ts.net/"
        ));
    }
}
