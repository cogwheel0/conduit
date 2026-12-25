import Foundation

/// The core's navigation rules for a web embed's page
/// (`web_embed_policy.dart`, with `parseAllowedExternalLink`), copied for the
/// sheet's web view, whose decisions cannot wait for a round trip. The
/// core's cases (`packages/conduit_core/test/fixtures/web_embed/navigation.json`)
/// hold both to the same answers. The page is a tool's or a model's: this is
/// a trust boundary.
public enum EmbedPolicy {
  /// `webEmbedHasUserActivationEvidence`: iOS reports no gesture (nil), so
  /// a link tap is the evidence.
  public static func hasUserActivation(hasGesture: Bool?, linkActivated: Bool) -> Bool {
    hasGesture == true || (hasGesture == nil && linkActivated)
  }

  /// `webEmbedShouldAllowAutomaticNavigation`: web redirects and the inline
  /// document's own schemes load in the frame, and around it only the core's
  /// page; nothing else does.
  public static func allowsAutomaticNavigation(_ targetUrl: String, isForMainFrame: Bool = false) -> Bool {
    let target = targetUrl.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let parts = Parts(target) else { return false }
    guard parts.scheme == "http" || parts.scheme == "https" else { return parts.isInlineDocument }
    return !isForMainFrame || ["https://embed.conduit.local/", "http://embed.conduit.local/"].contains(target)
  }

  /// `webEmbedShouldAllowInlineFragmentNavigation`.
  public static func allowsInlineFragmentNavigation(_ targetUrl: String) -> Bool {
    guard let parts = Parts(targetUrl.trimmingCharacters(in: .whitespacesAndNewlines)) else { return false }
    return parts.hasFragment && parts.isInlineDocument
  }

  /// `webEmbedShouldOpenNavigationExternally`: a tapped link to another
  /// document, of a scheme the app may hand on.
  public static func opensExternally(targetUrl: String, currentUrl: String?, userActivated: Bool) -> Bool {
    guard userActivated, allowedExternalLink(targetUrl) != nil else { return false }
    guard let target = withoutFragment(targetUrl), let current = currentUrl.flatMap(withoutFragment) else {
      return true
    }
    return target != current
  }

  /// `webEmbedShouldHandleCreateWindow`: a popup opens outside the app.
  public static func opensWindowOutside(requestIsCurrent: Bool, targetUrl: String?) -> Bool {
    guard requestIsCurrent, let targetUrl, !targetUrl.isEmpty else { return false }
    return allowedExternalLink(targetUrl) != nil
  }

  /// `webEmbedShouldSurfaceLoadFailure`: the page's own document, or a web
  /// page embed's, never a subresource.
  public static func surfacesLoadFailure(isForMainFrame: Bool, remoteEmbedUrls: [String], requestUrl: String) -> Bool {
    if isForMainFrame { return true }
    guard let request = documentKey(requestUrl) else { return false }
    return remoteEmbedUrls.contains { documentKey($0) == request }
  }

  public enum Navigation: Equatable, Sendable {
    case allow
    case cancel
    /// Cancelled here, and opened outside the app.
    case openOutside
  }

  /// What the sheet does with a navigation, as Flutter's page decides it
  /// (`_handleNavigationAction`). `frameUrl` is the document of the frame
  /// that navigates: a fragment of it is the same page, which stays.
  public static func navigation(
    _ target: String, frameUrl: String?, linkActivated: Bool, isForMainFrame: Bool = false
  ) -> Navigation {
    guard !target.isEmpty else { return .cancel }
    guard hasUserActivation(hasGesture: nil, linkActivated: linkActivated) else {
      return allowsAutomaticNavigation(target, isForMainFrame: isForMainFrame) ? .allow : .cancel
    }
    if allowsInlineFragmentNavigation(target) { return .allow }
    guard allowedExternalLink(target) != nil else { return .cancel }
    return opensExternally(targetUrl: target, currentUrl: frameUrl, userActivated: true) ? .openOutside : .allow
  }

  /// `parseAllowedExternalLink`: http, https and mailto only.
  public static func allowedExternalLink(_ url: String) -> URL? {
    let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let parts = Parts(trimmed), ["http", "https", "mailto"].contains(parts.scheme) else { return nil }
    return URL(string: trimmed)
  }

  /// A URL's scheme, and what follows it, read without resolving anything.
  private struct Parts {
    var scheme: String
    var rest: Substring

    init?(_ url: String) {
      guard let colon = url.firstIndex(of: ":") else { return nil }
      let scheme = url[..<colon]
      guard let first = scheme.first, first.isASCII, first.isLetter,
        scheme.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "+-.".contains($0)) })
      else { return nil }
      self.scheme = scheme.lowercased()
      rest = url[url.index(after: colon)...]
    }

    var hasFragment: Bool { rest.contains("#") }

    /// `about:blank` and `about:srcdoc`, whatever follows them.
    var isInlineDocument: Bool {
      guard scheme == "about" else { return false }
      let path = rest.prefix { $0 != "?" && $0 != "#" }
      return ["blank", "srcdoc"].contains(path.lowercased())
    }
  }

  /// `url` without its fragment, its scheme and host in lower case and a
  /// default port left out, as two Dart `Uri`s compare.
  private static func withoutFragment(_ url: String) -> String? {
    guard var components = URLComponents(string: url) else { return nil }
    components.fragment = nil
    components.scheme = components.scheme?.lowercased()
    if let host = components.percentEncodedHost { components.percentEncodedHost = host.lowercased() }
    if components.port == defaultPort(components.scheme) { components.port = nil }
    return components.string
  }

  /// What names one web document: scheme, user, host, port (the default
  /// when none is written), path (`/` when empty) and query.
  private static func documentKey(_ url: String) -> String? {
    guard let components = URLComponents(string: url.trimmingCharacters(in: .whitespacesAndNewlines)),
      let scheme = components.scheme?.lowercased(), scheme == "http" || scheme == "https",
      let host = components.percentEncodedHost, !host.isEmpty
    else { return nil }
    let user = [components.percentEncodedUser, components.percentEncodedPassword].compactMap { $0 }
      .joined(separator: ":")
    let port = components.port ?? defaultPort(scheme) ?? 0
    let path = components.percentEncodedPath.isEmpty ? "/" : components.percentEncodedPath
    return [scheme, user, host.lowercased(), String(port), path, components.percentEncodedQuery ?? ""]
      .joined(separator: "|")
  }

  private static func defaultPort(_ scheme: String?) -> Int? {
    switch scheme {
    case "http": 80
    case "https": 443
    default: nil
    }
  }
}
