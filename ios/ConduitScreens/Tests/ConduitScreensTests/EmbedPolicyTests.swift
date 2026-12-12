import XCTest

@testable import ConduitScreens

/// The page's copy of the core's web embed navigation rules, held to the
/// core's cases (`packages/conduit_core/test/fixtures/web_embed/navigation.json`).
final class EmbedPolicyTests: XCTestCase {
  func testTheNavigationRulesSharedCases() throws {
    let url = TranscriptGroupingTests.fixture.deletingLastPathComponent().deletingLastPathComponent()
      .appendingPathComponent("web_embed/navigation.json")
    let file = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    let cases = try XCTUnwrap(file["cases"] as? [[String: Any]])
    XCTAssertGreaterThan(cases.count, 30, "only \(cases.count) cases")
    for testCase in cases {
      let name = "\(testCase["rule"] ?? "?"): \(testCase["name"] ?? "?")"
      let input = try XCTUnwrap(testCase["input"] as? [String: Any], name)
      let decided: Bool
      switch testCase["rule"] as? String {
      case "userActivation":
        decided = EmbedPolicy.hasUserActivation(
          hasGesture: input["hasGesture"] as? Bool, linkActivated: input["linkActivated"] as! Bool)
      case "automatic":
        decided = EmbedPolicy.allowsAutomaticNavigation(input["targetUrl"] as! String)
      case "inlineFragment":
        decided = EmbedPolicy.allowsInlineFragmentNavigation(input["targetUrl"] as! String)
      case "openExternally":
        decided = EmbedPolicy.opensExternally(
          targetUrl: input["targetUrl"] as! String, currentUrl: input["currentUrl"] as? String,
          userActivated: input["userActivated"] as! Bool)
      case "createWindow":
        decided = EmbedPolicy.opensWindowOutside(
          requestIsCurrent: input["requestIsCurrent"] as! Bool, targetUrl: input["targetUrl"] as? String)
      case "surfaceLoadFailure":
        decided = EmbedPolicy.surfacesLoadFailure(
          isForMainFrame: input["isForMainFrame"] as! Bool,
          remoteEmbedUrls: input["remoteEmbedUrls"] as! [String], requestUrl: input["requestUrl"] as! String)
      default:
        XCTFail("unknown rule in \(name)")
        continue
      }
      XCTAssertEqual(decided, testCase["expected"] as? Bool, name)
    }
  }
}
