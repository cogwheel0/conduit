//! Whether a sign-in window reloads its first page when its Tailscale web
//! view rule changes.

use conduit_protocol::TailscaleWebViewProxyDto;

/// Where a sign-in window's first page is. Only a committed navigation
/// says a page shows: WebKit's URL can name a request still in flight, and
/// a first navigation that failed commits nothing.
#[derive(Clone, Copy, Debug, PartialEq)]
pub(super) enum Page {
    /// Not asked for: a rule refuses it, or one it needed could not be
    /// attached.
    KeptOff,
    /// Asked for, and nothing has committed since: still loading, or failed
    /// (WebKit tells the web view's owner no failure). Nothing is typed in
    /// it, so loading it again loses nothing.
    Pending,
    /// A navigation committed: a page shows, with what was typed in it.
    Shown,
}

/// What a sign-in window's web view has: the rule attached to it (none:
/// the system routes it), where its first page is, and whether a rule that
/// covers the page has been attached since the page was asked for, the one
/// it was asked under included. That holds until the page is asked for
/// again: a rule for other hosts after it does not take it back.
#[derive(Clone, PartialEq)]
pub(super) struct Shown {
    pub rule: Option<TailscaleWebViewProxyDto>,
    pub page: Page,
    pub covered: bool,
}

impl Shown {
    /// A window opening `target` with `rule`, `attached` to its web view or
    /// not. One with no rule loads its page directly, and one with a rule
    /// under it. A rule that refuses the page keeps it off, as one that
    /// could not be attached does: nothing is loaded.
    pub fn opened(rule: Option<TailscaleWebViewProxyDto>, attached: bool, target: &str) -> Self {
        if !attached {
            return Self {
                rule: None,
                page: Page::KeptOff,
                covered: false,
            };
        }
        let page = if rule.as_ref().is_some_and(|rule| refuses(rule, target)) {
            Page::KeptOff
        } else {
            Page::Pending
        };
        let covered = rule.as_ref().is_some_and(|rule| covers(rule, target));
        Self {
            rule,
            page,
            covered,
        }
    }

    /// The window once a navigation `committed` (or not) since its page was
    /// last asked for.
    pub fn seen(&self, committed: bool) -> Self {
        let page = if committed { Page::Shown } else { self.page };
        Self {
            page,
            ..self.clone()
        }
    }

    /// Whether the window is still at its first page, `target`. One that
    /// shows none is, without `read`ing its URL; one that shows a page reads
    /// it.
    pub fn at_start(&self, read: impl FnOnce() -> Option<String>, target: &str) -> bool {
        if self.page != Page::Shown {
            return true;
        }
        read().is_none_or(|url| url.is_empty() || url == "about:blank" || url == target)
    }

    /// Whether `next`, a rule just fetched, is to be attached: it differs
    /// from the one attached, or the first page is still kept off.
    pub fn takes(&self, next: Option<&TailscaleWebViewProxyDto>) -> bool {
        self.page == Page::KeptOff || self.rule.as_ref() != next
    }

    /// Whether a window still on its first page, `target`, loads it again
    /// once `next` is attached. One that shows none loads it once nothing
    /// refuses it: no rule, a working proxy, or a rule for other hosts
    /// only. One that shows a page loads it again only to send it through a
    /// working proxy that covers it, while no rule has covered it yet: once
    /// one has, the page's navigations go under such rules, and what was
    /// typed in it stays. A window that went on (to a sign-in provider,
    /// say) keeps its page.
    pub fn loads_again(
        &self,
        next: Option<&TailscaleWebViewProxyDto>,
        at_start: bool,
        target: &str,
    ) -> bool {
        at_start
            && match self.page {
                Page::KeptOff | Page::Pending => next.is_none_or(|next| !refuses(next, target)),
                Page::Shown => {
                    !self.covered && next.is_some_and(|next| carries(next) && covers(next, target))
                }
            }
    }

    /// What the window has once `next` was `attached`, or not, and its
    /// first page, `target`, loaded again or not. A rule that could not be
    /// attached leaves the window as it was. A first page that shows none
    /// loaded again is pending. One that shows a page still shows it until
    /// the new one commits, and keeps it if that fails.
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
        let page = match self.page {
            Page::Shown => Page::Shown,
            _ if reloaded => Page::Pending,
            page => page,
        };
        let covers_now = next.as_ref().is_some_and(|next| covers(next, target));
        let covered = covers_now || (!reloaded && self.covered);
        Self {
            rule: next,
            page,
            covered,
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
/// under it), an enabled rule that names none names every host, and an
/// excluded domain is left out.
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
    let every_host = rule.enabled && rule.port > 0 && rule.match_domains.is_empty();
    (every_host || rule.match_domains.iter().any(names)) && !rule.excluded_domains.iter().any(names)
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

    /// #1864: while a saved-server list that may hold a server set to
    /// Always is unread, the daemon's rule names no match domain, which
    /// WebKit applies to every host. A page shown through it was covered,
    /// so the rule that follows once the list loads does not load it again
    /// over what was typed; while it refuses, the first page is kept off;
    /// and a page shown directly is loaded again through it.
    #[test]
    fn a_rule_naming_no_domain_covers_every_host() {
        let held = |port: i64, username: &str| TailscaleWebViewProxyDto {
            match_domains: vec![],
            ..proxy(port, username)
        };
        let shown = Shown::opened(Some(held(54321, "u")), true, T).seen(true);
        assert!(shown.covered);
        assert!(!shown.loads_again(Some(&proxy(54321, "u")), true, T));
        assert_eq!(
            Shown::opened(Some(held(1, "")), true, T).page,
            Page::KeptOff
        );
        let direct = Shown::opened(None, true, T).seen(true);
        assert!(direct.loads_again(Some(&held(54321, "u")), true, T));
        let off = TailscaleWebViewProxyDto {
            enabled: false,
            port: 0,
            ..held(0, "")
        };
        assert!(!covers(&off, T));
    }

    /// A window whose rule refused its first page loads it again once
    /// the rule becomes a working proxy, as one that opened with no rule
    /// does; a window that went on keeps its page, and a page shown through
    /// a working proxy is not loaded again for another one.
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
        let carried = Shown::opened(Some(working.clone()), true, T).seen(true);
        assert!(!carried.loads_again(Some(&proxy(54322, "u2")), true, T));
        assert!(!loads_first_page_again(None, Some(&refusing), true, T));
    }

    /// A page that shows is never kept off by a refusing rule that comes
    /// after it: that rule applies to the next navigation. A working proxy
    /// after that loads nothing over what was typed, and a rule that
    /// changes nothing is not attached again.
    #[test]
    fn a_loaded_page_is_not_loaded_again_over_what_was_typed() {
        let refusing = proxy(1, "");
        let working = proxy(54321, "u");
        let refused =
            Shown::opened(None, true, T)
                .seen(true)
                .after(Some(refusing.clone()), true, false, T);
        assert_eq!(refused.page, Page::Shown);
        assert!(!refused.takes(Some(&refusing)));
        assert!(refused.takes(Some(&working)));
        assert!(!refused.loads_again(Some(&working), true, T));
    }

    /// A slow first page: a refusing rule comes while it loads, and it
    /// commits after. What was typed in it stays when a working proxy
    /// follows.
    #[test]
    fn a_page_that_commits_after_a_refusing_rule_is_not_loaded_again() {
        let refusing = proxy(1, "");
        let working = proxy(54321, "u");
        let refused = Shown::opened(None, true, T).after(Some(refusing), true, false, T);
        assert_eq!(refused.page, Page::Pending);
        let typed = refused.seen(true);
        assert!(typed.takes(Some(&working)));
        assert!(!typed.loads_again(Some(&working), typed.at_start(|| Some(T.into()), T), T));
    }

    /// A first navigation that commits nothing shows nothing, whatever URL
    /// the web view names (the reader here would panic): a refusing rule
    /// after it keeps the page pending, and a working proxy after that
    /// loads it.
    #[test]
    fn a_failed_first_navigation_loads_once_a_working_proxy_follows_a_refusing_rule() {
        let refusing = proxy(1, "");
        let working = proxy(54321, "u");
        let refused = Shown::opened(None, true, T)
            .after(Some(refusing.clone()), true, false, T)
            .seen(false);
        assert_eq!(refused.page, Page::Pending);
        let no_read = || -> Option<String> { panic!("no URL is read before a page commits") };
        assert!(refused.takes(Some(&working)));
        assert!(refused.loads_again(Some(&working), refused.at_start(no_read, T), T));
    }

    /// A first navigation that commits nothing has nothing typed to lose:
    /// any rule that lets the page load loads it again, one that covers
    /// it or not, while one that refuses it does not, and the rule it has
    /// already is not taken again.
    #[test]
    fn a_failed_first_navigation_loads_again_for_any_rule_that_lets_it_load() {
        let mut elsewhere = proxy(54321, "u");
        elsewhere.match_domains = vec!["notes.internal.lan".into()];
        let public = "https://sign-in.example.com/";
        let pending = Shown::opened(None, true, public);
        assert!(pending.takes(Some(&elsewhere)));
        assert!(pending.loads_again(Some(&elsewhere), true, public));
        assert!(pending.loads_again(Some(&proxy(1, "")), true, public));
        assert!(!pending.takes(None));
        assert!(!Shown::opened(None, true, T).loads_again(Some(&proxy(1, "")), true, T));
    }

    /// A page shown with no rule is loaded again through a working proxy
    /// only when that proxy carries it: one that names only other hosts
    /// would load the page again for nothing, over what was typed.
    #[test]
    fn a_page_loaded_directly_is_not_loaded_again_for_a_proxy_that_does_not_carry_it() {
        let mut elsewhere = proxy(54321, "u");
        elsewhere.match_domains = vec!["notes.internal.lan".into()];
        let public = "https://sign-in.example.com/";
        let shown = Shown::opened(None, true, public).seen(true);
        assert!(!shown.loads_again(Some(&elsewhere), true, public));
        let direct = Shown::opened(None, true, T).seen(true);
        assert!(direct.loads_again(Some(&proxy(54321, "u")), true, T));
    }

    /// A page shown under a rule for other hosts went directly, as one
    /// with no rule did: a working proxy that covers it loads it through
    /// the proxy. One shown through a covering proxy already is not loaded
    /// again for another.
    #[test]
    fn a_page_shown_under_a_rule_for_other_hosts_loads_through_a_proxy_that_covers_it() {
        let mut elsewhere = proxy(1, "");
        elsewhere.match_domains = vec!["notes.internal.lan".into()];
        let shown = Shown::opened(Some(elsewhere), true, T).seen(true);
        assert!(shown.loads_again(Some(&proxy(54321, "u")), true, T));
        let carried = Shown::opened(Some(proxy(54321, "u")), true, T).seen(true);
        assert!(!carried.loads_again(Some(&proxy(54322, "u2")), true, T));
    }

    /// Inbuilt Tailscale turned off to use the system app's, say. A page a
    /// refusing rule kept off loads; one shown through a working proxy, or
    /// one that never had a rule, is left as it is.
    #[test]
    fn a_first_page_kept_off_by_a_refusing_rule_loads_once_no_rule_is_needed() {
        let refusing = proxy(1, "");
        let working = proxy(54321, "u");
        assert!(loads_first_page_again(Some(&refusing), None, true, T));
        let carried = Shown::opened(Some(working), true, T).seen(true);
        assert!(!carried.loads_again(None, true, T));
        assert!(!Shown::opened(None, true, T).takes(None));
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
        assert!(failed.rule.is_none() && failed.page == Page::KeptOff);

        assert!(failed.takes(Some(&working)));
        assert!(failed.loads_again(Some(&working), true, T));
        assert!(failed.loads_again(None, true, T));
        assert!(!failed.loads_again(Some(&refusing), true, T));

        // Not attached again: still kept off.
        assert!(failed.after(Some(working.clone()), false, false, T) == failed);
        // A refusing rule attached: nothing loads, the page stays kept off.
        let refused = failed.after(Some(refusing.clone()), true, false, T);
        assert_eq!(refused.page, Page::KeptOff);
        // A working proxy attached and the page asked for: taken no more.
        let loading = failed.after(Some(working.clone()), true, true, T);
        assert_eq!(loading.page, Page::Pending);
        assert!(!loading.takes(Some(&working)));
    }

    /// A rule that refuses only other hosts does not keep a page it does
    /// not cover off, and the same rule again is not taken; one that
    /// covers the page keeps it off.
    #[test]
    fn a_rule_that_does_not_cover_the_page_does_not_keep_it_off() {
        let mut elsewhere = proxy(1, "");
        elsewhere.match_domains = vec!["notes.internal.lan".into()];
        let public = "https://sign-in.example.com/";
        let shown = Shown::opened(Some(elsewhere.clone()), true, public);
        assert_eq!(shown.page, Page::Pending);
        assert!(!shown.takes(Some(&elsewhere)));
        let covering = Shown::opened(Some(proxy(1, "")), true, T);
        assert_eq!(covering.page, Page::KeptOff);
    }

    /// A refusing rule is attached and the first page is not loaded under
    /// it: nothing shows, so whether the window is at its start needs no
    /// URL read (the reader here would panic). Once a working proxy is
    /// attached, the first page loads.
    #[test]
    fn a_refused_first_page_loads_once_a_working_proxy_is_attached_without_reading_a_url() {
        let refusing = proxy(1, "");
        let working = proxy(54321, "u");
        let shown = Shown::opened(Some(refusing.clone()), true, T);
        assert_eq!(shown.page, Page::KeptOff);
        let no_read = || -> Option<String> { panic!("no URL is read before a page commits") };
        assert!(shown.at_start(no_read, T));
        assert!(shown.takes(Some(&working)));
        assert!(shown.loads_again(Some(&working), shown.at_start(no_read, T), T));
        let after = shown.after(Some(working.clone()), true, true, T);
        assert_eq!(after.page, Page::Pending);
    }

    /// A page that shows is at its start only while the web view is on the
    /// first page; a navigation that has not committed changes nothing.
    #[test]
    fn a_shown_page_is_at_its_start_only_on_the_first_page() {
        assert_eq!(Shown::opened(None, true, T).seen(false).page, Page::Pending);
        let shown = Shown::opened(None, true, T).seen(true);
        assert!(shown.at_start(|| Some(T.into()), T));
        assert!(!shown.at_start(|| Some("https://id.example.com/login".into()), T));
    }

    /// How the page went is the page's own: one shown through a working
    /// proxy that covers it keeps that, though a rule for other hosts was
    /// attached after it (its server set from Always to Automatic, say).
    /// The covering proxy again (Always again) loads nothing over what was
    /// typed.
    #[test]
    fn a_page_shown_through_a_proxy_is_not_loaded_again_when_the_proxy_comes_back() {
        let working = proxy(54321, "u");
        let mut elsewhere = proxy(54321, "u");
        elsewhere.match_domains = vec!["notes.internal.lan".into()];
        let shown = Shown::opened(Some(working.clone()), true, T).seen(true);
        let moved = shown.after(Some(elsewhere), true, false, T);
        assert!(moved.covered);
        assert!(moved.takes(Some(&working)));
        assert!(!moved.loads_again(Some(&working), true, T));
    }

    /// A page that shows is loaded again through a covering proxy, and
    /// still shows until the new one commits: if that load fails, the page
    /// kept is not loaded again over what was typed for a later rule.
    #[test]
    fn a_page_loaded_again_through_a_proxy_still_shows_until_the_new_one_commits() {
        let working = proxy(54321, "u");
        let shown = Shown::opened(None, true, T).seen(true);
        assert!(shown.loads_again(Some(&working), true, T));
        let reloading = shown.after(Some(working), true, true, T);
        assert_eq!(reloading.page, Page::Shown);
        let failed = reloading.seen(false);
        assert!(!failed.loads_again(Some(&proxy(54322, "u2")), true, T));
        assert!(!failed.loads_again(None, true, T));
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
