//! Whether a sign-in window reloads its first page when its Tailscale web
//! view rule changes.

use conduit_protocol::TailscaleWebViewProxyDto;

/// What a sign-in window's web view has: the rule attached to it (none:
/// the system routes it), whether its first page is kept from it (by a
/// rule that refuses it, or by one that could not be attached), and
/// whether it has loaded a page at all: until it has, it has no URL to
/// read.
#[derive(Clone, Default, PartialEq)]
pub(super) struct Shown {
    pub rule: Option<TailscaleWebViewProxyDto>,
    pub kept_off: bool,
    pub loaded: bool,
}

impl Shown {
    /// A window opening `target` with `rule`, `attached` to its web view or
    /// not. One with no rule loads its page directly; one with a rule loads
    /// it under it, kept off only when the rule refuses that page; one
    /// whose rule could not be attached has no rule and loads nothing.
    pub fn opened(rule: Option<TailscaleWebViewProxyDto>, attached: bool, target: &str) -> Self {
        if !attached {
            return Self {
                rule: None,
                kept_off: true,
                loaded: false,
            };
        }
        let kept_off = rule.as_ref().is_some_and(|rule| refuses(rule, target));
        Self {
            rule,
            kept_off,
            loaded: true,
        }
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
                next.is_none_or(|next| !refuses(next, target))
            } else {
                self.rule.is_none() && next.is_some_and(carries)
            }
    }

    /// What the window has once `next` was `attached`, or not, and its
    /// first page loaded again or not: a rule that could not be attached
    /// leaves the window as it was.
    pub fn after(
        &self,
        next: Option<TailscaleWebViewProxyDto>,
        attached: bool,
        reloaded: bool,
        target: &str,
    ) -> Self {
        if !attached {
            return self.clone();
        }
        let kept_off = if reloaded || self.loaded {
            next.as_ref().is_some_and(|next| refuses(next, target))
        } else {
            true
        };
        Self {
            rule: next,
            kept_off,
            loaded: self.loaded || reloaded,
        }
    }
}

/// A rule that keeps `target` off: it covers the page and does not carry
/// it through a working proxy.
fn refuses(rule: &TailscaleWebViewProxyDto, target: &str) -> bool {
    !carries(rule) && covers(rule, target)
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
    Shown::opened(before.cloned(), true, target).loads_again(next, at_start, target)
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
        let mut tailnet = proxy(1, "");
        tailnet.match_domains = vec![".ts.net".into()];
        assert!(loads_first_page_again(
            Some(&tailnet),
            Some(&elsewhere),
            true,
            "https://nas.tail1234.ts.net/"
        ));
    }

    /// A rule that could not be attached is no rule, and nothing has loaded:
    /// the page stays kept off until a rule is attached, the same one
    /// included, that lets it load, a working proxy or none.
    #[test]
    fn a_rule_that_could_not_be_attached_leaves_the_first_page_pending() {
        let working = proxy(54321, "u");
        let refusing = proxy(1, "");
        let failed = Shown::opened(Some(working.clone()), false, T);
        assert!(failed.rule.is_none() && failed.kept_off && !failed.loaded);

        assert!(failed.takes(Some(&working)));
        assert!(failed.loads_again(Some(&working), true, T));
        assert!(failed.loads_again(None, true, T));
        assert!(!failed.loads_again(Some(&refusing), true, T));

        // Not attached again: still pending, still nothing loaded.
        assert!(failed.after(Some(working.clone()), false, false, T) == failed);
        // A refusing rule attached: nothing loads, the page stays pending.
        let refused = failed.after(Some(refusing.clone()), true, false, T);
        assert!(refused.kept_off && !refused.loaded);
        // A working proxy attached and the page loaded: taken no more.
        let shown = failed.after(Some(working.clone()), true, true, T);
        assert!(!shown.takes(Some(&working)));
        assert!(!shown.kept_off && shown.loaded);
    }

    /// A rule that refuses only other hosts leaves a page it does not cover
    /// loaded: the same rule again is not taken, so the page is not loaded
    /// again over what the user typed.
    #[test]
    fn a_rule_that_does_not_cover_the_page_does_not_keep_it_off() {
        let mut elsewhere = proxy(1, "");
        elsewhere.match_domains = vec!["notes.internal.lan".into()];
        let public = "https://sign-in.example.com/";
        let shown = Shown::opened(Some(elsewhere.clone()), true, public);
        assert!(!shown.kept_off && shown.loaded);
        assert!(!shown.takes(Some(&elsewhere)));
        let after = shown.after(Some(elsewhere.clone()), true, false, public);
        assert!(!after.kept_off);
        // One that covers the page keeps it off.
        let covering = Shown::opened(Some(proxy(1, "")), true, T);
        assert!(covering.kept_off);
    }
}
