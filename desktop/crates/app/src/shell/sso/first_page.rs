//! Whether a sign-in window reloads its first page when its Tailscale web
//! view rule changes.

use conduit_protocol::TailscaleWebViewProxyDto;

/// What a sign-in window's web view has: the rule attached to it (none:
/// the system routes it), and whether its first page is kept from it, by
/// a rule that refuses it (no credentials, a port nothing listens on) or
/// by a rule that could not be attached.
#[derive(Clone, Default, PartialEq)]
pub(super) struct Shown {
    pub rule: Option<TailscaleWebViewProxyDto>,
    pub kept_off: bool,
}

impl Shown {
    /// A window that opened with `rule`, `attached` to its web view or not.
    /// One that opened with no rule loaded its page directly; one whose rule
    /// could not be attached has no rule and has not loaded its page.
    pub fn opened(rule: Option<TailscaleWebViewProxyDto>, attached: bool) -> Self {
        if !attached {
            return Self {
                rule: None,
                kept_off: true,
            };
        }
        let kept_off = rule.as_ref().is_some_and(|rule| !carries(rule));
        Self { rule, kept_off }
    }

    /// Whether `next`, a rule just fetched, is to be attached: it differs
    /// from the one attached, or the first page is still kept off.
    pub fn takes(&self, next: Option<&TailscaleWebViewProxyDto>) -> bool {
        self.kept_off || self.rule.as_ref() != next
    }

    /// Whether a window still on its first page, `target`, loads it again
    /// once `next` is attached. One kept from it loads it once a proxy
    /// carries it, or no rule refuses it any more: none at all, or one
    /// that refuses only other hosts (a server set to Always). One that
    /// loaded it directly loads it again once a proxy carries it. A window
    /// that went on (to a sign-in provider, say) keeps its page.
    pub fn loads_again(
        &self,
        next: Option<&TailscaleWebViewProxyDto>,
        at_start: bool,
        target: &str,
    ) -> bool {
        at_start
            && if self.kept_off {
                next.is_none_or(|next| carries(next) || !covers(next, target))
            } else {
                self.rule.is_none() && next.is_some_and(carries)
            }
    }

    /// What the window has once `next` was `attached`, or not: a rule that
    /// could not be attached leaves the window as it was.
    pub fn after(&self, next: Option<TailscaleWebViewProxyDto>, attached: bool) -> Self {
        if !attached {
            return self.clone();
        }
        Self::opened(next, true)
    }
}

/// A rule that carries the page through a working proxy.
fn carries(rule: &TailscaleWebViewProxyDto) -> bool {
    rule.enabled && rule.port > 0 && !rule.username.is_empty()
}

/// [`Shown::loads_again`] for a window whose `before` rule was attached.
#[cfg(test)]
fn loads_first_page_again(
    before: Option<&TailscaleWebViewProxyDto>,
    next: Option<&TailscaleWebViewProxyDto>,
    at_start: bool,
    target: &str,
) -> bool {
    Shown::opened(before.cloned(), true).loads_again(next, at_start, target)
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

    /// A window whose rule refused its first page loads it again once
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

    /// Inbuilt Tailscale turned off to use the system app's, say. A page a
    /// refusing rule kept off loads; one a working
    /// proxy carried, or one that never had a rule, is left as it is.
    #[test]
    fn a_first_page_kept_off_by_a_refusing_rule_loads_once_no_rule_is_needed() {
        let refusing = proxy(1, "");
        let working = proxy(54321, "u");
        assert!(loads_first_page_again(Some(&refusing), None, true, T));
        assert!(!loads_first_page_again(Some(&working), None, true, T));
        assert!(!loads_first_page_again(None, None, true, T));
    }

    /// A refusing rule that still names another server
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

    /// A rule that could not be attached is no rule: the page stays kept
    /// off until a rule is attached, the same one included, that lets it
    /// load, a working proxy or none.
    #[test]
    fn a_rule_that_could_not_be_attached_leaves_the_first_page_pending() {
        let working = proxy(54321, "u");
        let refusing = proxy(1, "");
        let failed = Shown::opened(Some(working.clone()), false);
        assert!(failed.rule.is_none() && failed.kept_off);

        assert!(failed.takes(Some(&working)));
        assert!(failed.loads_again(Some(&working), true, T));
        assert!(failed.loads_again(None, true, T));
        assert!(!failed.loads_again(Some(&refusing), true, T));

        // Not attached again: still pending.
        assert!(failed.after(Some(working.clone()), false) == failed);
        // Attached: a working proxy is no longer taken again.
        let shown = failed.after(Some(working.clone()), true);
        assert!(!shown.takes(Some(&working)));
        assert!(!shown.kept_off);
    }
}
