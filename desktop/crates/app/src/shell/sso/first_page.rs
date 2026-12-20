//! Whether a sign-in window reloads its first page when its Tailscale web
//! view rule changes.

use conduit_protocol::TailscaleWebViewProxyDto;

/// What a sign-in window's web view has: the rule attached to it (none:
/// the system routes it), whether its first page is kept from it (by a
/// rule that refuses it, or by one that could not be attached), and
/// whether a page was loaded at all. A window that loaded none is at its
/// start without asking the web view, and its first page is pending.
#[derive(Clone, Default, PartialEq)]
pub(super) struct Shown {
    pub rule: Option<TailscaleWebViewProxyDto>,
    pub kept_off: bool,
    pub loaded: bool,
}

impl Shown {
    /// A window opening `target` with `rule`, `attached` to its web view or
    /// not. One with no rule loads its page directly, and one with a rule
    /// under it ([`Self::loaded`] says whether to). A rule that refuses the
    /// page keeps it off and nothing is loaded: the navigation would only
    /// fail. One whose rule could not be attached has no rule and loads
    /// nothing.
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
            loaded: !kept_off,
        }
    }

    /// Whether the window is still at its first page, `target`. One that
    /// loaded nothing is, without `read`ing its URL; one that did reads it,
    /// and no URL (a first navigation that failed) means it is too.
    pub fn at_start(&self, read: impl FnOnce() -> Option<String>, target: &str) -> bool {
        if !self.loaded {
            return true;
        }
        read().is_none_or(|url| url.is_empty() || url == "about:blank" || url == target)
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
    /// loaded it directly loads it again once a working proxy carries it
    /// (covers it): one for other hosts changes nothing for it. A window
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
                self.rule.is_none()
                    && next.is_some_and(|next| carries(next) && covers(next, target))
            }
    }

    /// What the window has once `next` was `attached`, or not, and its
    /// first page loaded again or not: a rule that could not be attached
    /// leaves the window as it was. A page `showing` (the web view has its
    /// URL) is never kept off: a refusing rule after it applies to the next
    /// navigation, and the page is not loaded again over what was typed in
    /// it. A first navigation that failed shows nothing, has nothing typed
    /// to lose, and stays pending.
    pub fn after(
        &self,
        next: Option<TailscaleWebViewProxyDto>,
        attached: bool,
        reloaded: bool,
        showing: bool,
    ) -> Self {
        if !attached {
            return self.clone();
        }
        let kept_off = !(reloaded || (self.loaded && showing));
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
    let Some(host) = host_key(target) else {
        // A page with no host to tell: kept off, as before.
        return true;
    };
    let names = |domain: &String| {
        let domain = domain.trim().trim_end_matches('.').to_ascii_lowercase();
        match domain.strip_prefix('.') {
            Some(parent) => host.ends_with(&domain) || host == parent,
            None => host == domain || host.ends_with(&format!(".{domain}")),
        }
    };
    rule.match_domains.iter().any(names) && !rule.excluded_domains.iter().any(names)
}

/// `target`'s host as the daemon names hosts in a rule (`tailscaleHostKey`
/// in the core): no brackets or trailing dot, lowercase, an international
/// name as its A-label (the `url` crate's), IPv6 compressed (RFC 5952, as
/// `Ipv6Addr` writes it), an IPv4-mapped address as its IPv4 address, and
/// IPv4 in the URL Standard's reading (`10.1` is `10.0.0.1`), as the
/// daemon's key reads it too.
fn host_key(target: &str) -> Option<String> {
    let url = url::Url::parse(target).ok()?;
    Some(match url.host()? {
        url::Host::Domain(name) => name.trim_end_matches('.').to_ascii_lowercase(),
        url::Host::Ipv4(address) => address.to_string(),
        url::Host::Ipv6(address) => match address.to_ipv4_mapped() {
            Some(mapped) => mapped.to_string(),
            None => address.to_string(),
        },
    })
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

    /// A page that loaded is never kept off by a refusing rule that comes
    /// after it: that rule applies to the next navigation. A working proxy
    /// after that loads nothing over what was typed, and a rule that
    /// changes nothing is not attached again.
    #[test]
    fn a_loaded_page_is_not_loaded_again_over_what_was_typed() {
        let refusing = proxy(1, "");
        let working = proxy(54321, "u");
        let refused = Shown::opened(None, true, T).after(Some(refusing.clone()), true, false, true);
        assert!(!refused.kept_off);
        assert!(!refused.takes(Some(&refusing)));
        assert!(refused.takes(Some(&working)));
        assert!(!refused.loads_again(Some(&working), true, T));
    }

    /// A first navigation that failed shows nothing: a refusing rule after
    /// it keeps the page pending, and a working proxy after that loads it.
    #[test]
    fn a_failed_first_navigation_loads_once_a_working_proxy_follows_a_refusing_rule() {
        let refusing = proxy(1, "");
        let working = proxy(54321, "u");
        let refused =
            Shown::opened(None, true, T).after(Some(refusing.clone()), true, false, false);
        assert!(refused.kept_off);
        assert!(refused.takes(Some(&working)));
        assert!(refused.loads_again(Some(&working), true, T));
    }

    /// A page loaded with no rule is loaded again through a working proxy
    /// only when that proxy carries it: one that names only other hosts
    /// would load the page again for nothing, over what was typed.
    #[test]
    fn a_page_loaded_directly_is_not_loaded_again_for_a_proxy_that_does_not_carry_it() {
        let mut elsewhere = proxy(54321, "u");
        elsewhere.match_domains = vec!["notes.internal.lan".into()];
        let public = "https://sign-in.example.com/";
        let shown = Shown::opened(None, true, public);
        assert!(!shown.loads_again(Some(&elsewhere), true, public));
        assert!(Shown::opened(None, true, T).loads_again(Some(&proxy(54321, "u")), true, T));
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
        assert!(failed.after(Some(working.clone()), false, false, false) == failed);
        // A refusing rule attached: nothing loads, the page stays pending.
        let refused = failed.after(Some(refusing.clone()), true, false, false);
        assert!(refused.kept_off && !refused.loaded);
        // A working proxy attached and the page loaded: taken no more.
        let shown = failed.after(Some(working.clone()), true, true, true);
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
        let after = shown.after(Some(elsewhere.clone()), true, false, true);
        assert!(!after.kept_off);
        // One that covers the page keeps it off.
        let covering = Shown::opened(Some(proxy(1, "")), true, T);
        assert!(covering.kept_off);
    }

    /// A refusing rule is attached and the first page is not loaded under
    /// it: nothing has loaded, so whether the window is at its start needs
    /// no URL read (the reader here would panic). Once a working proxy is
    /// attached, the first page loads.
    #[test]
    fn a_refused_first_page_loads_once_a_working_proxy_is_attached_without_reading_a_url() {
        let refusing = proxy(1, "");
        let working = proxy(54321, "u");
        let shown = Shown::opened(Some(refusing.clone()), true, T);
        assert!(shown.kept_off && !shown.loaded);
        let no_read = || -> Option<String> { panic!("no URL is read before a page loads") };
        assert!(shown.at_start(no_read, T));
        assert!(shown.takes(Some(&working)));
        assert!(shown.loads_again(Some(&working), shown.at_start(no_read, T), T));
        let after = shown.after(Some(working.clone()), true, true, true);
        assert!(after.loaded && !after.kept_off);
    }

    /// A page whose first navigation failed for any other reason (the
    /// server down, say) has no URL: the window is at its start.
    #[test]
    fn a_failed_first_navigation_is_at_its_start() {
        let shown = Shown::opened(None, true, T);
        assert!(shown.loaded);
        assert!(shown.at_start(|| None, T));
        assert!(shown.at_start(|| Some(T.into()), T));
        assert!(!shown.at_start(|| Some("https://id.example.com/login".into()), T));
    }

    /// The host a sign-in page is compared by is the daemon's key
    /// (`tailscaleHostKey` in the core): these rows mirror its table, so a
    /// rule naming the key covers the page however its address is written.
    #[test]
    fn a_page_is_compared_by_the_daemons_host_key() {
        for (target, key) in [
            ("http://[fd7a:115c:a1e0:0:0:0:0:20]/", "fd7a:115c:a1e0::20"),
            ("http://[FD7A:115C:A1E0::20]/", "fd7a:115c:a1e0::20"),
            (
                "http://[2001:0db8:0000:0000:0001:0000:0000:0001]/",
                "2001:db8::1:0:0:1",
            ),
            ("http://[2001:db8:0:1:1:1:1:1]/", "2001:db8:0:1:1:1:1:1"),
            ("http://[0:0:0:0:0:0:0:1]/", "::1"),
            ("http://[::ffff:100.64.1.5]/", "100.64.1.5"),
            ("http://[::FFFF:6440:105]/", "100.64.1.5"),
            ("http://100.64.1.5/", "100.64.1.5"),
            ("http://10.1/", "10.0.0.1"),
            ("http://10.1./", "10.0.0.1"),
            ("http://10.1../", "10.1"),
            ("http://1.2.3../", "1.2.3"),
            ("http://0x7f.1/", "127.0.0.1"),
            ("http://010.0.0.1/", "8.0.0.1"),
            ("http://100.064.1.5/", "100.52.1.5"),
            ("http://1681916161/", "100.64.1.1"),
            ("https://AI.Internal.LAN./", "ai.internal.lan"),
            ("https://b\u{fc}cher.example/", "xn--bcher-kva.example"),
            ("https://m\u{fc}nchen.de/", "xn--mnchen-3ya.de"),
            ("https://xn--bcher-kva.example/", "xn--bcher-kva.example"),
        ] {
            assert_eq!(host_key(target).as_deref(), Some(key), "{target}");
            let mut rule = proxy(1, "");
            rule.match_domains = vec![key.into()];
            assert!(covers(&rule, target), "{target}");
        }
    }
}
