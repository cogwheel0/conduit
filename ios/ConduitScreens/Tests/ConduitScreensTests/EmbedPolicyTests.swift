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
    var blocked = 0
    for testCase in cases {
      let name = "\(testCase["rule"] ?? "?"): \(testCase["name"] ?? "?")"
      let input = try XCTUnwrap(testCase["input"] as? [String: Any], name)
      let decided: Bool
      switch testCase["rule"] as? String {
      case "userActivation":
        decided = EmbedPolicy.hasUserActivation(
          hasGesture: input["hasGesture"] as? Bool, linkActivated: input["linkActivated"] as! Bool)
      // This page has no embed with the network blocked yet: what it owes for
      // an HTML file is in `docs/parity/iphone.md`. These cases run once it has.
      case "automatic" where input["network"] as? String == "blocked":
        blocked += 1
        continue
      case "automatic":
        decided = EmbedPolicy.allowsAutomaticNavigation(
          input["targetUrl"] as! String, isForMainFrame: input["isForMainFrame"] as? Bool ?? false)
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
    XCTAssertEqual(blocked, 8, "the cases left out")
  }

  /// A tapped fragment of a web page stays in its frame: "the same page" is
  /// the frame's document, not the core's page around it.
  func testAFragmentOfTheFramesPageStays() {
    let page = "https://tides.example/harbour"
    XCTAssertEqual(
      EmbedPolicy.navigation("\(page)#pier", frameUrl: page, linkActivated: true), .allow)
    XCTAssertEqual(
      EmbedPolicy.navigation("https://tides.example/quay", frameUrl: page, linkActivated: true), .openOutside)
    XCTAssertEqual(EmbedPolicy.navigation("about:srcdoc#pier", frameUrl: "about:srcdoc", linkActivated: true), .allow)
    XCTAssertEqual(EmbedPolicy.navigation(page, frameUrl: nil, linkActivated: false), .allow)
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
    shown.frameAnswered(url: "https://tides.example/harbour", status: 200, canShow: true)
    shown.wrapperFinished()
    _ = shown.pathChanged(online: false)
    XCTAssertEqual(shown.shown, .page)
  }

  /// WebKit finishes the core's page only once its frame has finished, and
  /// says nothing of a frame that failed (a name, a connection, TLS, an
  /// address it blocks): a web page that never answered by then failed.
  func testAWebPageIsShownOnlyOnceItsDocumentAnswered() {
    var answered = started()
    answered.frameAnswered(url: "https://tides.example/harbour", status: 200, canShow: true)
    XCTAssertEqual(answered.shown, .loading, "the core's page has not finished")
    answered.wrapperFinished()
    XCTAssertEqual(answered.shown, .page)

    var silent = started()
    silent.wrapperFinished()
    XCTAssertEqual(silent.shown, .failed(.notAnswered))

    var missing = started()
    missing.frameAnswered(url: "https://tides.example/harbour", status: 404, canShow: true)
    XCTAssertEqual(missing.shown, .failed(.status(404)))
    missing.wrapperFinished()
    XCTAssertEqual(missing.shown, .failed(.status(404)))

    // No content and reset content send no document to show.
    for status in [204, 205] {
      var empty = started()
      empty.frameAnswered(url: "https://tides.example/harbour", status: status, canShow: true)
      XCTAssertEqual(empty.shown, .failed(.cannotShow), "\(status)")
    }

    var html = EmbedLoad(webPage: false)
    _ = html.documentArrived()
    html.wrapperFinished()
    XCTAssertEqual(html.shown, .page)
  }

  /// WebKit names no frame for a response, and follows a frame's redirects
  /// without asking. The first web response from a frame is the web page's
  /// own, whatever address its redirects ended at: the page's own frames
  /// load only after it. Nothing later fails the preview: a frame inside
  /// the page, at whatever address, is the page's own affair.
  func testThePagesOwnAnswerIsTheFirstWhereverItsRedirectsWent() {
    var redirected = started()
    redirected.frameAnswered(url: "https://tides.example/harbour/", status: 200, canShow: true)
    redirected.wrapperFinished()
    XCTAssertEqual(redirected.shown, .page, "a page that redirected and loaded is shown")

    var nested = started()
    nested.frameAnswered(url: "https://tides.example/harbour/", status: 200, canShow: true)
    nested.frameAnswered(url: "https://ads.example/slot", status: 404, canShow: true)
    nested.frameAnswered(url: "https://tides.example/harbour", status: 500, canShow: true)
    nested.frameAnswered(url: "https://tides.example/chart.pdf", status: 200, canShow: false)
    nested.wrapperFinished()
    XCTAssertEqual(nested.shown, .page, "a frame inside the page failing is the page's own affair")

    var movedAway = started()
    movedAway.frameAnswered(url: "https://tides.example/gone", status: 404, canShow: true)
    XCTAssertEqual(movedAway.shown, .failed(.status(404)), "redirected to an error")

    var later = started()
    later.frameAnswered(url: "https://tides.example/harbour", status: 200, canShow: true)
    later.wrapperFinished()
    later.frameAnswered(url: "https://tides.example/harbour?day=2", status: 500, canShow: true)
    XCTAssertEqual(later.shown, .page, "a later document's error page shows in its frame")

    var unshowable = started()
    unshowable.frameAnswered(url: "https://tides.example/harbour.zip", status: 200, canShow: false)
    XCTAssertEqual(unshowable.shown, .failed(.cannotShow), "a page the web view cannot show is not saved either")

    var blank = started()
    blank.frameAnswered(url: "about:blank", status: 200, canShow: true)
    blank.wrapperFinished()
    XCTAssertEqual(blank.shown, .failed(.notAnswered), "an empty frame is not the page")

    var html = EmbedLoad(webPage: false)
    _ = html.documentArrived()
    html.frameAnswered(url: "https://tides.example/widget", status: 404, canShow: true)
    html.wrapperFinished()
    XCTAssertEqual(html.shown, .page, "a frame the HTML loads is the HTML's own affair")
  }

  /// The events the sheet's web view delegate hears, in order, through the
  /// two decisions it makes of them (`EmbedPolicy.navigation` for each
  /// navigation, `EmbedLoad` for each frame's answer and the page around
  /// it finishing): a frame inside the web page, navigating on its own and
  /// failing, leaves the loaded page shown.
  func testAFrameInsideTheLoadedPageFailingLeavesItShown() {
    var load = started()
    let page = "https://tides.example/harbour"
    // The core's page loads, then its one frame, the web page.
    XCTAssertEqual(EmbedPolicy.navigation("https://embed.conduit.local/", frameUrl: nil, linkActivated: false), .allow)
    XCTAssertEqual(EmbedPolicy.navigation(page, frameUrl: "about:blank", linkActivated: false), .allow)
    load.frameAnswered(url: page, status: 200, canShow: true)
    // A frame the page holds navigates by itself, to the page's own
    // address even, and fails.
    XCTAssertEqual(EmbedPolicy.navigation(page, frameUrl: "about:blank", linkActivated: false), .allow)
    load.frameAnswered(url: page, status: 404, canShow: true)
    XCTAssertEqual(
      EmbedPolicy.navigation("https://ads.example/slot", frameUrl: "about:blank", linkActivated: false), .allow)
    load.frameAnswered(url: "https://ads.example/slot", status: 500, canShow: true)
    load.wrapperFinished()
    XCTAssertEqual(load.shown, .page)
  }

  /// Retry asks the core again, whether it refused or gave a page before.
  func testRetryStartsAgain() {
    var page = started()
    page.wrapperFinished()
    page.retry()
    XCTAssertEqual(page.shown, .loading)
    XCTAssertFalse(page.hasDocument, "a server can be set to Always meanwhile")
    XCTAssertTrue(page.documentArrived())
    page.wrapperFinished()
    XCTAssertEqual(page.shown, .failed(.notAnswered), "what the last start heard is forgotten")

    var refused = EmbedLoad(webPage: true)
    _ = refused.pathChanged(online: true)
    refused.documentRefused()
    XCTAssertEqual(refused.shown, .failed(.refused))
    refused.retry()
    XCTAssertTrue(refused.documentArrived())
  }

  private func started() -> EmbedLoad {
    var load = EmbedLoad(webPage: true)
    _ = load.pathChanged(online: true)
    XCTAssertTrue(load.documentArrived())
    return load
  }
}
