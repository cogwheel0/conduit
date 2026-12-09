import Flutter
import UIKit

#if CONDUIT_NATIVE_SCREENS
  import ConduitScreens
#endif

/// Opens native screens over the Flutter view (`NativeScreenHostApi`).
///
/// Only in a build with native screens: any other answers every request
/// `unavailable`, and nothing below the answer is compiled into it
/// (docs/internals/phone-protocol-host.md). So is a screen the build leaves
/// out, such as the debug placeholder in a TestFlight build.
@MainActor
final class NativeScreenBridge: ConduitBridge, NativeScreenHostApi {
  static let shared = NativeScreenBridge()

  private var host: ConduitBridgeHost?
  #if CONDUIT_NATIVE_SCREENS
    private weak var shown: NativeScreenNavigationController?
    private var sceneObservers: [NSObjectProtocol] = []
    /// The drawer over the live Flutter view, from its request until it has
    /// gone.
    private weak var drawer: NativeDrawerController?
  #endif

  private init() {}

  func attach(to host: ConduitBridgeHost) {
    self.host = host
    NativeScreenHostApiSetup.setUp(binaryMessenger: host.messenger, api: self)
    NativeDrawerHostApiSetup.setUp(binaryMessenger: host.messenger, api: self)
  }

  nonisolated func present(
    request: PlatformNativeScreenRequest,
    completion: @escaping (Result<PlatformNativeScreenResult, Error>) -> Void
  ) {
    #if CONDUIT_NATIVE_SCREENS
      // Pigeon calls host APIs on the platform thread, the main thread.
      MainActor.assumeIsolated { show(request.screen, completion: completion) }
    #else
      completion(.success(PlatformNativeScreenResult(exit: .unavailable)))
    #endif
  }

  nonisolated func dismiss() throws {
    #if CONDUIT_NATIVE_SCREENS
      MainActor.assumeIsolated { shown?.close() }
    #endif
  }

  #if CONDUIT_NATIVE_SCREENS
    /// Pushes `screen` onto a cover whose root is a still picture of the
    /// window: the screen slides in as a pushed one does, with the system's
    /// back button and back swipe, and going back uncovers Flutter as it was.
    /// Flutter hears how it ended once the cover is gone.
    ///
    /// No state is saved for restoration: the app restores none of its own
    /// screens, so after iOS ends it in the background a launch starts
    /// Flutter afresh and no native screen comes back.
    private func show(
      _ screen: PlatformNativeScreen,
      completion: @escaping (Result<PlatformNativeScreenResult, Error>) -> Void
    ) {
      let unavailable = PlatformNativeScreenResult(exit: .unavailable)
      guard let make = Self.maker(of: screen),
        shown?.presentingViewController == nil,
        let presenter = topViewController(from: host?.presentingViewController),
        let window = presenter.viewIfLoaded?.window,
        !presenter.isBeingPresented, !presenter.isBeingDismissed
      else {
        completion(.success(unavailable))
        return
      }
      let navigation = NativeScreenNavigationController(
        picture: window.snapshotView(afterScreenUpdates: false),
        statusBarStyle: presenter.preferredStatusBarStyle
      ) { [weak self] exit, chatId in
        self?.stopReportingScene()
        completion(.success(PlatformNativeScreenResult(exit: exit, chatId: chatId)))
      }
      let content = make { [weak navigation] exit, chatId in
        navigation?.leave(exit, chatId: chatId)
      }
      // The app's client of the host starts with the first screen, so a
      // launch builds nothing for screens nobody opens.
      ProtocolProbeBridge.shared.connection?.start()
      shown = navigation
      reportScene(window.windowScene)
      presenter.present(navigation, animated: false) {
        // Flutter went somewhere else before the screen could slide in.
        if navigation.closeRequested {
          navigation.abandon()
        } else {
          // A screen may have learnt the app's light or dark choice before
          // it had a bar to give it to.
          navigation.overrideUserInterfaceStyle = content.overrideUserInterfaceStyle
          navigation.pushViewController(content, animated: true)
        }
      }
    }

    /// Makes `screen`, given what hands a chat back to Flutter (to open or
    /// to share); nil for a screen this build leaves out.
    private static func maker(
      of screen: PlatformNativeScreen
    ) -> ((@escaping (PlatformNativeScreenExit, String) -> Void) -> UIViewController)? {
      switch screen {
      case .placeholder:
        #if DEBUG || CONDUIT_PROFILE
          return { handBack in
            NativePlaceholderScreen.make(openChat: { handBack(.openChat, $0) })
          }
        #else
          return nil
        #endif
      case .archivedChats:
        return { handBack in
          ArchivedChatsScreen.make(client: ProtocolProbeBridge.shared.connection) { exit in
            switch exit {
            case .openChat(let chatId): handBack(.openChat, chatId)
            case .shareChat(let chatId): handBack(.shareChat, chatId)
            }
          }
        }
      }
    }

    /// Tells Flutter how the window stands while the cover is up. Flutter
    /// follows its view, which the cover takes out of the window: it hears
    /// nothing of the window going to the background and back meanwhile.
    private func reportScene(_ scene: UIWindowScene?) {
      stopReportingScene()
      guard let scene else { return }
      let changes: [(Notification.Name, PlatformSceneActivation)] = [
        (UIScene.willDeactivateNotification, .foregroundInactive),
        (UIScene.didEnterBackgroundNotification, .background),
        (UIScene.willEnterForegroundNotification, .foregroundInactive),
        (UIScene.didActivateNotification, .foregroundActive),
      ]
      sceneObservers = changes.map { name, activation in
        NotificationCenter.default.addObserver(
          forName: name,
          object: scene,
          queue: .main
        ) { [weak self] _ in
          MainActor.assumeIsolated { self?.send(activation) }
        }
      }
      // Flutter stopped following its own lifecycle when it asked for the
      // screen: a change since then came before these observers.
      switch scene.activationState {
      case .foregroundActive: send(.foregroundActive)
      case .foregroundInactive: send(.foregroundInactive)
      default: send(.background)
      }
    }

    private func send(_ activation: PlatformSceneActivation) {
      guard let messenger = host?.messenger else { return }
      NativeScreenFlutterApi(binaryMessenger: messenger)
        .sceneActivationChanged(activation: activation) { _ in }
    }

    private func stopReportingScene() {
      sceneObservers.forEach(NotificationCenter.default.removeObserver)
      sceneObservers = []
    }

    private func topViewController(from root: UIViewController?) -> UIViewController? {
      if let navigation = root as? UINavigationController {
        return topViewController(from: navigation.visibleViewController)
      }
      if let tab = root as? UITabBarController {
        return topViewController(from: tab.selectedViewController)
      }
      if let presented = root?.presentedViewController {
        return topViewController(from: presented)
      }
      return root
    }
  #endif
}

/// The drawer over the live Flutter view (`NativeDrawerHostApi`). Unlike a
/// cover, it leaves Flutter's view in the window, drawing and in front, so
/// none of the cover's bookkeeping (the still picture, the scene reports)
/// applies. Pigeon calls these on the main thread; Flutter's drag reaches
/// `dragMoved` once per move of the finger, which only moves a layer.
extension NativeScreenBridge: NativeDrawerHostApi {
  nonisolated func open(request: PlatformNativeDrawerRequest) throws -> Bool {
    #if CONDUIT_NATIVE_SCREENS
      return MainActor.assumeIsolated { showDrawer(request, dragging: false) }
    #else
      return false
    #endif
  }

  nonisolated func dragStarted(request: PlatformNativeDrawerRequest) throws -> Bool {
    #if CONDUIT_NATIVE_SCREENS
      return MainActor.assumeIsolated { showDrawer(request, dragging: true) }
    #else
      return false
    #endif
  }

  nonisolated func dragMoved(offset: Double, touchMicros: Int64) throws {
    #if CONDUIT_NATIVE_SCREENS
      MainActor.assumeIsolated { drawer?.flutterDragMoved(offset, touchMicros: touchMicros) }
    #endif
  }

  nonisolated func dragEnded(velocity: Double) throws {
    #if CONDUIT_NATIVE_SCREENS
      MainActor.assumeIsolated { drawer?.flutterDragEnded(velocity: velocity) }
    #endif
  }

  nonisolated func close() throws {
    #if CONDUIT_NATIVE_SCREENS
      MainActor.assumeIsolated { drawer?.close() }
    #endif
  }

  nonisolated func update(shown: PlatformNativeDrawerShown) throws {
    #if CONDUIT_NATIVE_SCREENS
      MainActor.assumeIsolated { drawer?.shown = DrawerShown(shown) }
    #endif
  }
}

#if CONDUIT_NATIVE_SCREENS
  extension NativeScreenBridge {
    /// Presents the drawer over Flutter's view controller, which stays in
    /// the window. Refused while one is up or going, or while anything else
    /// is presented over Flutter (a sheet, a cover): Flutter's drag and its
    /// button are then not Flutter's to give.
    fileprivate func showDrawer(_ request: PlatformNativeDrawerRequest, dragging: Bool) -> Bool {
      guard drawer == nil,
        let make = drawerContent(request),
        let root = host?.presentingViewController,
        root.presentedViewController == nil,
        !root.isBeingPresented, !root.isBeingDismissed,
        let window = root.viewIfLoaded?.window
      else { return false }
      let controller = NativeDrawerController(
        windowWidth: window.bounds.width,
        rightToLeft: request.rightToLeft,
        shown: DrawerShown(request.shown),
        makeContent: make
      )
      controller.handOff = { [weak self] request in
        await self?.handOff(request) ?? .failed
      }
      controller.onArchivedShown = { [weak self] shown in
        guard let messenger = self?.host?.messenger else { return }
        NativeDrawerFlutterApi(binaryMessenger: messenger).archivedShown(shown: shown) { _ in }
      }
      controller.onHistoryChosen = { [weak self] history in
        guard let messenger = self?.host?.messenger else { return }
        NativeDrawerFlutterApi(binaryMessenger: messenger).historySelected(history: history) { _ in }
      }
      controller.onGone = { [weak self, weak controller] in
        // Gone, though a hand-off may still hold it: a new one may open.
        if self?.drawer === controller { self?.drawer = nil }
        guard let messenger = self?.host?.messenger else { return }
        NativeDrawerFlutterApi(binaryMessenger: messenger).closed { _ in }
      }
      drawer = controller
      if dragging { controller.beginFlutterDrag() }
      root.present(controller, animated: false) {
        controller.didPresent(opening: !dragging)
      }
      return true
    }

    /// Makes the drawer's content.
    private func drawerContent(
      _ request: PlatformNativeDrawerRequest
    ) -> ((NativeDrawerController) -> UIViewController)? {
      switch request.content {
      case .chatList:
        return { drawer in
          // The app's client of the host starts with the first native
          // screen.
          ProtocolProbeBridge.shared.connection?.start()
          // The switcher draws the sliding sidebar's own tab marks.
          return ChatListScreen.make(
            client: ProtocolProbeBridge.shared.connection,
            drawer: drawer,
            signposter: ProtocolProbeBridge.signposter,
            historyIcons: (
              chats: loadFlutterAssetImage("assets/icons/open_webui_tab.png"),
              hermes: loadFlutterAssetImage("assets/icons/hermes_agent.png")
            ))
        }
      }
    }

    /// Asks Flutter to do what the drawer hands off, and answers how it went.
    private func handOff(_ request: DrawerHandOff) async -> DrawerHandOffOutcome {
      guard let messenger = host?.messenger else { return .failed }
      let platform: PlatformNativeDrawerHandOff =
        switch request {
        case .openChat(let id): PlatformNativeDrawerHandOff(kind: .openChat, id: id)
        case .newChat: PlatformNativeDrawerHandOff(kind: .newChat)
        case .openSettings: PlatformNativeDrawerHandOff(kind: .openSettings)
        case .openFolder(let id): PlatformNativeDrawerHandOff(kind: .openFolder, id: id)
        case .openDestination(let id): PlatformNativeDrawerHandOff(kind: .openDestination, id: id)
        case .shareChat(let id): PlatformNativeDrawerHandOff(kind: .shareChat, id: id)
        case .openHermesSession(let id): PlatformNativeDrawerHandOff(kind: .openHermesSession, id: id)
        case .newHermesChat: PlatformNativeDrawerHandOff(kind: .newHermesChat)
        case .openScheduledAgents: PlatformNativeDrawerHandOff(kind: .openScheduledAgents)
        case .openHermesBot(let name): PlatformNativeDrawerHandOff(kind: .openHermesBot, id: name)
        case .openHermesRoom(let id): PlatformNativeDrawerHandOff(kind: .openHermesRoom, id: id)
        case .newHermesRoom: PlatformNativeDrawerHandOff(kind: .newHermesRoom)
        }
      return await withCheckedContinuation { continuation in
        NativeDrawerFlutterApi(binaryMessenger: messenger).handOff(request: platform) { result in
          let outcome: DrawerHandOffOutcome =
            switch result {
            case .success(.committed): .committed
            case .success(.cancelled): .cancelled
            case .success(.unsupported): .unsupported
            case .success(.failed), .failure: .failed
            }
          continuation.resume(returning: outcome)
        }
      }
    }
  }
#endif

#if CONDUIT_NATIVE_SCREENS
  extension DrawerShown {
    fileprivate init(_ shown: PlatformNativeDrawerShown) {
      self.init(
        chatId: shown.chatId, folderId: shown.folderId, destination: shown.destination,
        destinations: shown.destinations, histories: shown.histories, roomId: shown.roomId,
        history: shown.history,
        profileImage: shown.profileImage?.data,
        pageCornerRadius: shown.pageCornerRadius,
        pageColor: UInt32(truncatingIfNeeded: shown.pageColor),
        pageTextColor: UInt32(truncatingIfNeeded: shown.pageTextColor))
    }
  }

  /// The full-screen cover a native screen is pushed onto. Its root shows the
  /// window as it was when the screen opened; showing that root again, by
  /// the back button, the back swipe or `leave(openingChat:)`, takes the cover
  /// away.
  private final class NativeScreenNavigationController: UINavigationController,
    UINavigationControllerDelegate
  {
    private let backdrop: NativeScreenBackdrop
    private var report: ((PlatformNativeScreenExit, String?) -> Void)?
    private var outcome: PlatformNativeScreenExit = .closed
    private var chatId: String?
    private var contentShown = false
    /// Flutter asked for the cover to go before the screen was pushed.
    private(set) var closeRequested = false

    init(
      picture: UIView?,
      statusBarStyle: UIStatusBarStyle,
      report: @escaping (PlatformNativeScreenExit, String?) -> Void
    ) {
      backdrop = NativeScreenBackdrop(picture: picture, statusBarStyle: statusBarStyle)
      self.report = report
      super.init(nibName: nil, bundle: nil)
      viewControllers = [backdrop]
      modalPresentationStyle = .fullScreen
      isNavigationBarHidden = true
      delegate = self
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override var childForStatusBarStyle: UIViewController? { topViewController }

    /// Goes back, then tells Flutter what to do with `chatId`: open it or
    /// share it.
    func leave(_ exit: PlatformNativeScreenExit, chatId: String) {
      guard report != nil, outcome == .closed, topViewController !== backdrop else { return }
      outcome = exit
      self.chatId = chatId
      popToRootViewController(animated: true)
    }

    /// Takes the cover away at once, without the slide: Flutter has gone
    /// somewhere else underneath, so the picture of it is stale. A chat
    /// already handed back still goes to Flutter.
    func close() {
      guard report != nil else { return }
      if contentShown, topViewController !== backdrop {
        popToRootViewController(animated: false)
      } else {
        // Not pushed yet, still sliding in, or already on its way back:
        // it goes once it can.
        closeRequested = true
      }
    }

    /// Goes before the screen was ever pushed.
    func abandon() {
      presentingViewController?.dismiss(animated: false) { [weak self] in self?.finish() }
    }

    func navigationController(
      _ navigationController: UINavigationController,
      didShow viewController: UIViewController,
      animated: Bool
    ) {
      guard viewController === backdrop else {
        contentShown = true
        if closeRequested { popToRootViewController(animated: false) }
        return
      }
      // The root shows once before the screen is pushed.
      guard contentShown else { return }
      presentingViewController?.dismiss(animated: false) { [weak self] in self?.finish() }
    }

    override func viewDidDisappear(_ animated: Bool) {
      super.viewDidDisappear(animated)
      // Gone some other way, such as with its window: Flutter still hears.
      if isBeingDismissed || presentingViewController == nil { finish() }
    }

    private func finish() {
      guard let report else { return }
      self.report = nil
      report(outcome, chatId)
    }
  }

  /// The picture of the window under a native screen. It hides the bar while
  /// it shows, so the bar comes and goes with the screen, an interrupted back
  /// swipe included.
  private final class NativeScreenBackdrop: UIViewController {
    private let picture: UIView?
    private let statusBarStyle: UIStatusBarStyle

    init(picture: UIView?, statusBarStyle: UIStatusBarStyle) {
      self.picture = picture
      self.statusBarStyle = statusBarStyle
      super.init(nibName: nil, bundle: nil)
      navigationItem.backButtonDisplayMode = .minimal
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override var preferredStatusBarStyle: UIStatusBarStyle { statusBarStyle }

    override func loadView() {
      let view = UIView()
      view.backgroundColor = .systemBackground
      view.accessibilityElementsHidden = true
      if let picture {
        picture.frame = CGRect(origin: .zero, size: picture.bounds.size)
        view.addSubview(picture)
      }
      self.view = view
    }

    override func viewWillAppear(_ animated: Bool) {
      super.viewWillAppear(animated)
      navigationController?.setNavigationBarHidden(true, animated: animated)
    }

    override func viewWillDisappear(_ animated: Bool) {
      super.viewWillDisappear(animated)
      navigationController?.setNavigationBarHidden(false, animated: animated)
    }

    override func viewWillTransition(
      to size: CGSize,
      with coordinator: UIViewControllerTransitionCoordinator
    ) {
      super.viewWillTransition(to: size, with: coordinator)
      // The picture no longer matches the window; a plain background does.
      picture?.removeFromSuperview()
    }
  }
#endif
