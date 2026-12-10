import Flutter
import UIKit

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
      handleInitialShareUrlContexts(connectionOptions.urlContexts)
      return
    }

    guard appDelegate.claimSharedFlutterWindowScene(windowScene) else {
      handleInitialShareUrlContexts(connectionOptions.urlContexts)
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

    let window = UIWindow(windowScene: windowScene)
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
    // that launched the app reaches the router, which drops it.
    super.scene(scene, willConnectTo: session, options: connectionOptions)
    handleInitialShareUrlContexts(connectionOptions.urlContexts)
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
    })

    if !unhandledContexts.isEmpty {
      super.scene(scene, openURLContexts: unhandledContexts)
    }
  }

  private func handleInitialShareUrlContexts(
    _ urlContexts: Set<UIOpenURLContext>
  ) {
    for context in urlContexts where handleShareUrl(context.url) {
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

#if CONDUIT_NATIVE_SCREENS
  /// The window's root in a build with native screens. Flutter's view
  /// controller is its one child, always attached and filling it, and UIKit
  /// finds Flutter through it as it did when Flutter was the root
  /// (docs/internals/phone-protocol-host.md).
  final class WindowRootViewController: UIViewController {
    let flutterViewController: FlutterViewController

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
      addChild(flutterViewController)
      flutterViewController.view.frame = view.bounds
      flutterViewController.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
      view.addSubview(flutterViewController.view)
      flutterViewController.didMove(toParent: self)
    }

    override var childForStatusBarStyle: UIViewController? { flutterViewController }
    override var childForStatusBarHidden: UIViewController? { flutterViewController }
    override var childForHomeIndicatorAutoHidden: UIViewController? { flutterViewController }
    override var childForScreenEdgesDeferringSystemGestures: UIViewController? {
      flutterViewController
    }

    override var supportedInterfaceOrientations: UIInterfaceOrientationMask {
      flutterViewController.supportedInterfaceOrientations
    }

    /// UIKit presents from the root whichever controller is asked, so what
    /// falls out of a full-screen presentation (a key press, a touch,
    /// VoiceOver's escape) comes here and goes on to Flutter, as it did when
    /// Flutter was the presenter. Flutter's own chain leaves through
    /// `WindowRootView`, past this controller, so nothing reaches Flutter
    /// twice.
    override var next: UIResponder? {
      guard let view = viewIfLoaded,
        flutterViewController.viewIfLoaded?.superview === view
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
