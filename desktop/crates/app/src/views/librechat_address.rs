//! The address a LibreChat server is saved under.

/// The address a LibreChat server typed as `typed` is saved under; None for
/// what is no address. The core's rule (`LibreChatServer.normalizeBaseUrl`),
/// here to show a saved server's setting while its address is typed.
pub fn libre_chat_base_url(typed: &str) -> Option<String> {
    let typed = typed.trim();
    if typed.is_empty() {
        return None;
    }
    let url = if typed.contains("://") {
        url::Url::parse(typed)
    } else {
        url::Url::parse(&format!("https://{typed}"))
    }
    .ok()?;
    let host = url.host_str().filter(|h| !h.is_empty())?;
    if !matches!(url.scheme(), "http" | "https")
        || !url.username().is_empty()
        || url.password().is_some()
    {
        return None;
    }
    // A page of the web app or its API, at the end of a pasted address.
    let page = |rest: &str| {
        rest.starts_with("c/")
            || rest.starts_with("api/")
            || matches!(
                rest.strip_suffix('/').unwrap_or(rest),
                "login" | "register" | "forgot-password" | "search" | "agents" | "api"
            )
    };
    let path = url.path();
    let end = path.match_indices('/').find(|(i, _)| page(&path[i + 1..]));
    let path = path[..end.map_or(path.len(), |(i, _)| i)].trim_end_matches('/');
    let port = url.port().map(|p| format!(":{p}")).unwrap_or_default();
    Some(format!("{}://{host}{port}{path}", url.scheme()))
}

/// Which of the `saved` addresses' settings a sign-in at `base_url` goes by:
/// that address's own, else, for an http one on the default port, the one's at
/// https on the same host, where it is sent on to. The core's rule
/// (`LibreChatRegistry.savedRoutingAt`), here for the same reason.
pub fn goes_by<'a>(
    base_url: &str,
    saved: impl Iterator<Item = &'a str> + Clone,
) -> Option<&'a str> {
    let at = |address: &str| saved.clone().find(|s| *s == address);
    at(base_url).or_else(|| {
        let url = url::Url::parse(base_url).ok()?;
        let rest = base_url.strip_prefix("http://")?;
        (url.port().is_none()).then(|| at(&format!("https://{rest}")))?
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The core's shared cases (`librechat_server_addresses.json`, the
    /// core's `LibreChatServer.normalizeBaseUrl`).
    #[test]
    fn the_core_shared_server_address_cases() {
        use crate::shared_cases::{cases, cases_at, same, str_at, strings_at, verdict};
        let file = "librechat_server_addresses.json";
        let results = cases(file)
            .iter()
            .map(|case| {
                let f = case.take(&["typed", "baseUrl"]);
                let got = libre_chat_base_url(str_at(f, "typed").unwrap());
                (
                    case.name.clone(),
                    same(got.as_deref(), str_at(f, "baseUrl")),
                )
            })
            .collect();
        verdict(file, results, &[]);
        let results = cases_at(file, "savedCases")
            .iter()
            .map(|case| {
                let f = case.take(&["typed", "saved", "goesBy"]);
                let saved = strings_at(f, "saved");
                let typed = libre_chat_base_url(str_at(f, "typed").unwrap()).unwrap();
                let got = goes_by(&typed, saved.iter().map(String::as_str));
                (case.name.clone(), same(got, str_at(f, "goesBy")))
            })
            .collect();
        verdict(file, results, &[]);
    }
}
