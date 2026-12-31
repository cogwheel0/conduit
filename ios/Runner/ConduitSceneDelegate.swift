import Flutter
import UIKit
import WebKit

#if CONDUIT_NATIVE_SCREENS
  import ConduitScreens
#endif

// FLUTTER HOST ONLY. Hosts the shared Flutter engine in the app's window
// scene. Other hosts have their own scene delegate and do not copy
// this file.

@objc class ConduitSceneDelegate: FlutterSceneDelegate {
  private weak var registeredFlutterEngine: FlutterEngine?

  override func scene(
    _ scene: UIScene,
    willConnectTo session: UISceneSession,
    options connectionOptions: UIScene.ConnectionOptions
  ) {
    guard
      let windowScene = scene as? UIWindowScene,
      let appDelegate = UIApplication.shared.delegate as? AppDelegate,
      let flutterEngine = appDelegate.ensureSharedFlutterEngine()
    else {
      super.scene(scene, willConnectTo: session, options: connectionOptions)
      handleInitialUrlContexts(connectionOptions.urlContexts)
      return
    }

    guard appDelegate.claimSharedFlutterWindowScene(windowScene) else {
      handleInitialUrlContexts(connectionOptions.urlContexts)
      UIApplication.shared.requestSceneSessionDestruction(
        session,
        options: nil
      ) { error in
        print("ConduitSceneDelegate: failed to discard extra app scene: \(error)")
      }
      return
    }

    let flutterViewController = FlutterViewController(
      engine: flutterEngine,
      nibName: nil,
      bundle: nil
    )
    _ = flutterViewController.loadDefaultSplashScreenView()
    _ = registerSceneLifeCycle(with: flutterEngine)
    registeredFlutterEngine = flutterEngine

    let window = ConduitWindow(windowScene: windowScene)
    #if DEBUG && CONDUIT_NATIVE_SCREENS
      ScreenDump.install()
    #endif
    #if CONDUIT_NATIVE_SCREENS
      window.rootViewController = WindowRootViewController(
        flutterViewController: flutterViewController
      )
    #else
      window.rootViewController = flutterViewController
    #endif
    self.window = window
    window.makeKeyAndVisible()

    // The connection options can't be filtered, so a stray sign-in redirect
    // that launched the app reaches Flutter, which opens no link.
    super.scene(scene, willConnectTo: session, options: connectionOptions)
    handleInitialUrlContexts(connectionOptions.urlContexts)
  }

  override func sceneDidDisconnect(_ scene: UIScene) {
    super.sceneDidDisconnect(scene)

    if let flutterEngine = registeredFlutterEngine {
      _ = unregisterSceneLifeCycle(with: flutterEngine)
      registeredFlutterEngine = nil
    }

    if let windowScene = scene as? UIWindowScene {
      (UIApplication.shared.delegate as? AppDelegate)?
        .releaseSharedFlutterWindowScene(windowScene)
    }
  }

  override func scene(
    _ scene: UIScene,
    openURLContexts URLContexts: Set<UIOpenURLContext>
  ) {
    let unhandledContexts = Set(URLContexts.filter { context in
      // A sign-in redirect only counts inside its browser session; one that
      // arrives here is stale or forged, and must not reach Flutter's router.
      !BrowserAuthBridge.isStrayCallback(context.url)
        && !handleShareUrl(context.url)
        && !ConduitLinkBridge.shared.keep(context.url)
    })

    if !unhandledContexts.isEmpty {
      super.scene(scene, openURLContexts: unhandledContexts)
    }
  }

  private func handleInitialUrlContexts(
    _ urlContexts: Set<UIOpenURLContext>
  ) {
    for context in urlContexts
    where handleShareUrl(context.url) || ConduitLinkBridge.shared.keep(context.url) {
      return
    }
  }

  private func handleShareUrl(_ url: URL) -> Bool {
    guard let bundleIdentifier = Bundle.main.bundleIdentifier,
          url.absoluteString.hasPrefix("SharingMedia-\(bundleIdentifier)")
    else { return false }
    ShareImportBridge.shared.notifyPayloadReady()
    return true
  }
}

/// The app's window. flutter_inappwebview puts a hidden page (its
/// HeadlessInAppWebView) straight into it, behind Flutter's view and nearly
/// transparent but there for VoiceOver, which would read a page, a sign-in
/// form even, that nobody can see. A page that is shown lies in Flutter's
/// view or a controller's instead.
final class ConduitWindow: UIWindow {
  override func didAddSubview(_ subview: UIView) {
    super.didAddSubview(subview)
    if subview.subviews.contains(where: { $0 is WKWebView }) {
      subview.accessibilityElementsHidden = true
    }
  }
}

#if CONDUIT_NATIVE_SCREENS
  /// The window's root in a build with native screens. Flutter's view
  /// controller is its child, always attached, its view filling
  /// `contentView`, and UIKit finds Flutter through it as it did when
  /// Flutter was the root (docs/internals/phone-protocol-host.md). The native
  /// chat page lies over Flutter's view in `contentView`, a pushed native
  /// screen's stack over `contentView`, and the drawer over everything.
  final class WindowRootViewController: UIViewController, NativeScreenRoot {
    let flutterViewController: FlutterViewController
    let contentView = UIView()
    private var stack: UIViewController?
    private var page: UIViewController?
    private var drawer: UIViewController?

    init(flutterViewController: FlutterViewController) {
      self.flutterViewController = flutterViewController
      super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func loadView() {
      let view = WindowRootView(frame: UIScreen.main.bounds)
      view.controller = self
      view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
      self.view = view
    }

    override func viewDidLoad() {
      super.viewDidLoad()
      // Loaded before it has a parent: Flutter takes its launch picture off a
      // view that loads while its controller is moving to one.
      flutterViewController.loadViewIfNeeded()
      contentView.frame = view.bounds
      contentView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
      view.addSubview(contentView)
      addChild(flutterViewController)
      flutterViewController.view.frame = contentView.bounds
      flutterViewController.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
      contentView.addSubview(flutterViewController.view)
      flutterViewController.didMove(toParent: self)
    }

    var slots: RootSlots {
      RootSlots(page: page != nil, stack: stack != nil, drawer: drawer != nil)
    }

    func addStack(_ stack: UIViewController) {
      guard self.stack == nil else { return }
      letGoOfKeys()
      lay(stack, in: view, above: contentView)
      self.stack = stack
      contentView.accessibilityElementsHidden = true
      topChanged()
    }

    func removeStack(_ stack: UIViewController) {
      guard self.stack === stack else { return }
      take(stack)
      self.stack = nil
      contentView.accessibilityElementsHidden = false
      topChanged()
    }

    func addPage(_ page: UIViewController) {
      guard self.page == nil else { return }
      letGoOfKeys()
      lay(page, in: contentView, above: flutterViewController.view)
      self.page = page
      topChanged()
    }

    func removePage(_ page: UIViewController) {
      guard self.page === page else { return }
      take(page)
      self.page = nil
      topChanged()
    }

    func addDrawer(_ drawer: UIViewController) {
      guard self.drawer == nil else { return }
      letGoOfKeys()
      lay(drawer, in: view, above: nil)
      self.drawer = drawer
    }

    func removeDrawer(_ drawer: UIViewController) {
      guard self.drawer === drawer else { return }
      take(drawer)
      self.drawer = nil
    }

    /// The text field under a native screen lets go of the keys, and the
    /// engine tells Flutter, which unfocuses it: with no field focused,
    /// Flutter's text input cannot take the keys back while the screen is up,
    /// nor after.
    private func letGoOfKeys() {
      contentView.endEditing(true)
    }

    /// Adds `child` filling `container`, over `sibling` (on top without one).
    private func lay(_ child: UIViewController, in container: UIView, above sibling: UIView?) {
      addChild(child)
      child.view.frame = container.bounds
      child.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
      if let sibling {
        container.insertSubview(child.view, aboveSubview: sibling)
      } else {
        container.addSubview(child.view)
      }
      child.didMove(toParent: self)
    }

    private func take(_ child: UIViewController) {
      child.willMove(toParent: nil)
      child.view.removeFromSuperview()
      child.removeFromParent()
    }

    private var onTop: UIViewController {
      switch slots.onTop {
      case .stack: stack ?? flutterViewController
      case .page: page ?? flutterViewController
      case .flutter, .drawer: flutterViewController
      }
    }

    private func topChanged() {
      setNeedsStatusBarAppearanceUpdate()
      setNeedsUpdateOfHomeIndicatorAutoHidden()
      setNeedsUpdateOfScreenEdgesDeferringSystemGestures()
    }

    override var childForStatusBarStyle: UIViewController? { onTop }
    override var childForStatusBarHidden: UIViewController? { onTop }
    override var childForHomeIndicatorAutoHidden: UIViewController? { onTop }
    override var childForScreenEdgesDeferringSystemGestures: UIViewController? { onTop }

    override var supportedInterfaceOrientations: UIInterfaceOrientationMask {
      flutterViewController.supportedInterfaceOrientations
    }

    /// UIKit presents from the root whichever controller is asked, so what
    /// falls out of a full-screen presentation (a key press, a touch,
    /// VoiceOver's escape) comes here. With nothing native up it goes on to
    /// Flutter, as it did when Flutter was the presenter; a native screen
    /// passes nothing on to Flutter's page under it. Flutter's own chain, and
    /// the native screens', leave through `WindowRootView`, past this
    /// controller, so nothing reaches Flutter twice.
    override var next: UIResponder? {
      guard viewIfLoaded != nil, slots.fallOutReachesFlutter,
        flutterViewController.viewIfLoaded?.superview === contentView
      else { return super.next }
      return flutterViewController
    }

    fileprivate var nextPastFlutter: UIResponder? { super.next }
  }

  private final class WindowRootView: UIView {
    weak var controller: WindowRootViewController?

    override var next: UIResponder? { controller?.nextPastFlutter ?? super.next }
  }
#endif
