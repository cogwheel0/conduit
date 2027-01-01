import Foundation
import WebKit

/// Keeps plain http from a page, as iOS does by itself. The app's bundle lifts that for
/// every web view, for the sign-in to a server without https: one that is not a
/// sign-in's takes these content rules, before its page loads.
enum PlainHttp {
  /// The core's `plainHttpRules`, held to it by `plain_http.json`.
  static let rules: [[String: [String: String]]] = ["http", "ws"].flatMap { scheme in
    [rule("block", "^\(scheme)://")]
      + withoutTheKey.map { rule("ignore-previous-rules", "^\(scheme)://\($0)(:[0-9]+)?/") }
  }

  private static func rule(_ type: String, _ address: String) -> [String: [String: String]] {
    ["trigger": ["url-filter": address], "action": ["type": type]]
  }

  private static let withoutTheKey = [
    #"[^.:/?#@]+"#,
    #"[^:/?#@]+\.local"#,
    #"127\.[0-9]+\.[0-9]+\.[0-9]+"#,
    #"10\.[0-9]+\.[0-9]+\.[0-9]+"#,
    #"172\.1[6-9]\.[0-9]+\.[0-9]+"#,
    #"172\.2[0-9]\.[0-9]+\.[0-9]+"#,
    #"172\.3[01]\.[0-9]+\.[0-9]+"#,
    #"192\.168\.[0-9]+\.[0-9]+"#,
    #"169\.254\.[0-9]+\.[0-9]+"#,
    #"\[::1\]"#,
    #"\[f[cd][0-9a-f][0-9a-f]:[0-9a-f:]*\]"#,
    #"\[fe[89ab][0-9a-f]:[0-9a-f:]*\]"#,
  ]

  /// Puts the rules on a web view's `content`. False where they can't be set: it is to
  /// load no page then.
  @MainActor
  static func shut(_ content: WKUserContentController) async -> Bool {
    guard let json = try? JSONEncoder().encode(rules),
      let store = WKContentRuleListStore.default(),
      let list = try? await store.compileContentRuleList(
        forIdentifier: "conduit-plain-http", encodedContentRuleList: String(decoding: json, as: UTF8.self))
    else { return false }
    content.add(list)
    return true
  }
}
