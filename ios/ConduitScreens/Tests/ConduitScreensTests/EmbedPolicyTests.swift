import XCTest

@testable import ConduitScreens

/// The page's copy of the core's web embed navigation rules, held to the
/// core's cases (`packages/conduit_core/test/fixtures/web_embed/navigation.json`),
/// and what the embed sheet does with what WebKit and the network tell it.
/// Every address is invented.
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

  /// A tapped fragment of a web page stays in its frame: "the same page" is
  /// the frame's document, not the core's page around it.
  func testAFragmentOfTheFramesPageStays() {
    let page = "https://tides.example/harbour"
    XCTAssertEqual(
      EmbedPolicy.navigation("\(page)#pier", frameUrl: page, linkActivated: true), .allowAndRemember)
    XCTAssertEqual(
      EmbedPolicy.navigation("https://tides.example/quay", frameUrl: page, linkActivated: true), .openOutside)
    XCTAssertEqual(EmbedPolicy.navigation("about:srcdoc#pier", frameUrl: "about:srcdoc", linkActivated: true), .allow)
    XCTAssertEqual(EmbedPolicy.navigation(page, frameUrl: nil, linkActivated: false), .allowAndRemember)
    XCTAssertEqual(EmbedPolicy.navigation("tidesapp://open", frameUrl: page, linkActivated: true), .cancel)
    XCTAssertEqual(EmbedPolicy.navigation("", frameUrl: page, linkActivated: false), .cancel)
  }

  // MARK: Loading

  /// A web page is not started before the first word on the network: it
  /// could not say it was offline afterwards. Inline HTML does not wait.
  func testAWebPageWaitsForTheFirstPath() {
    var page = EmbedLoad(webPage: true)
    XCTAssertFalse(page.documentArrived(), "the path is not known yet")
    XCTAssertTrue(page.pathChanged(online: true))
    XCTAssertFalse(page.pathChanged(online: true), "started once")

    var offline = EmbedLoad(webPage: true)
    XCTAssertFalse(offline.documentArrived())
    XCTAssertFalse(offline.pathChanged(online: false))
    XCTAssertEqual(offline.shown, .failed(.offline))

    var html = EmbedLoad(webPage: false)
    XCTAssertTrue(html.documentArrived())
  }

  /// Offline while a web page loads fails it; once shown, it stays.
  func testGoingOfflineFailsAWebPageStillLoading() {
    var page = started()
    _ = page.pathChanged(online: false)
    XCTAssertEqual(page.shown, .failed(.offline))

    var shown = started()
    shown.pageAnswered(status: 200)
    shown.wrapperFinished()
    _ = shown.pathChanged(online: false)
    XCTAssertEqual(shown.shown, .page)
  }

  /// WebKit finishes the core's page only once its frame has finished, and
  /// says nothing of a frame that failed (a name, a connection, TLS, an
  /// address it blocks): a web page that never answered by then failed.
  func testAWebPageIsShownOnlyOnceItsDocumentAnswered() {
    var answered = started()
    answered.pageAnswered(status: 200)
    XCTAssertEqual(answered.shown, .loading, "the core's page has not finished")
    answered.wrapperFinished()
    XCTAssertEqual(answered.shown, .page)

    var silent = started()
    silent.wrapperFinished()
    XCTAssertEqual(silent.shown, .failed(.notAnswered))

    var missing = started()
    missing.pageAnswered(status: 404)
    XCTAssertEqual(missing.shown, .failed(.status(404)))
    missing.wrapperFinished()
    XCTAssertEqual(missing.shown, .failed(.status(404)))

    var html = EmbedLoad(webPage: false)
    _ = html.documentArrived()
    html.wrapperFinished()
    XCTAssertEqual(html.shown, .page)
  }

  /// Retry starts the page again, or asks the core again when it refused.
  func testRetryStartsAgain() {
    var page = started()
    page.wrapperFinished()
    XCTAssertTrue(page.retry())
    XCTAssertEqual(page.shown, .loading)
    page.wrapperFinished()
    XCTAssertEqual(page.shown, .failed(.notAnswered), "what the last start heard is forgotten")

    var refused = EmbedLoad(webPage: true)
    _ = refused.pathChanged(online: true)
    refused.documentRefused()
    XCTAssertEqual(refused.shown, .failed(.refused))
    XCTAssertFalse(refused.retry())
    XCTAssertFalse(refused.hasDocument, "the core is asked again")
    XCTAssertTrue(refused.documentArrived())
  }

  private func started() -> EmbedLoad {
    var load = EmbedLoad(webPage: true)
    _ = load.pathChanged(online: true)
    XCTAssertTrue(load.documentArrived())
    return load
  }
}
