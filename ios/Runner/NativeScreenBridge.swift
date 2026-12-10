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
    /// The native chat page, from Flutter's request until it has gone,
    /// waiting to be presented meanwhile if something is over Flutter.
    private var chatPage: NativeChatPageController?
    private var chatPageLeaving = false
    /// The composer's attach panel as Flutter last listed it, and the panel
    /// the page shows from it, kept up to date.
    private var chatPageAttachActions: [PlatformKeyboardAttachmentActionConfig] = []
    private weak var chatPagePanel: NativeKeyboardAttachmentInputView?
    /// Waits for what is presented over Flutter, or over the page, to go.
    private var chatPageWait: Timer?
    private var chatPageSceneObserver: NSObjectProtocol?
    /// The page's own drag toward the drawer, until the drawer it asked
    /// Flutter for follows it.
    private var pageDrag: PageDrag?
  #endif

  private init() {}

  func attach(to host: ConduitBridgeHost) {
    self.host = host
    NativeScreenHostApiSetup.setUp(binaryMessenger: host.messenger, api: self)
    NativeDrawerHostApiSetup.setUp(binaryMessenger: host.messenger, api: self)
    NativeChatPageHostApiSetup.setUp(binaryMessenger: host.messenger, api: self)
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
    ///
    /// While the native chat page is up the drawer is presented from it, and
    /// pushes the page aside as it pushes Flutter's view.
    fileprivate func showDrawer(_ request: PlatformNativeDrawerRequest, dragging: Bool) -> Bool {
      let page = chatPage.flatMap {
        $0.presentingViewController != nil && !chatPageLeaving ? $0 : nil
      }
      guard drawer == nil,
        let make = drawerContent(request),
        let root = page ?? host?.presentingViewController,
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
        self?.pageDrag = nil
        guard let messenger = self?.host?.messenger else { return }
        NativeDrawerFlutterApi(binaryMessenger: messenger).closed { _ in }
      }
      drawer = controller
      if dragging {
        controller.beginFlutterDrag()
        followPageDrag(controller)
      }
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

/// The native chat page over the live Flutter view (`NativeChatPageHostApi`):
/// a page that owns the screen and shows the app's open chat. Like the
/// drawer, it leaves Flutter's view in the window, drawing (a plain page
/// meanwhile) and in charge of its own lifecycle, so none of a cover's
/// bookkeeping applies.
extension NativeScreenBridge: NativeChatPageHostApi {
  nonisolated func show(state: PlatformNativeChatPageState) throws -> Bool {
    #if CONDUIT_NATIVE_SCREENS
      return MainActor.assumeIsolated {
        chatPageAttach(state.attachActions)
        return showChatPage(ChatPageFacts(state))
      }
    #else
      return false
    #endif
  }

  nonisolated func update(state: PlatformNativeChatPageState) throws {
    #if CONDUIT_NATIVE_SCREENS
      MainActor.assumeIsolated {
        chatPageAttach(state.attachActions)
        if !chatPageLeaving { chatPage?.show(ChatPageFacts(state)) }
      }
    #endif
  }

  nonisolated func dismiss(stepAside: Bool) throws {
    #if CONDUIT_NATIVE_SCREENS
      MainActor.assumeIsolated { leaveChatPage(stepAside: stepAside) }
    #endif
  }

  nonisolated func presentPicker(
    picker: PlatformNativeChatPicker, fileExtensions: [String]?, token: Int64
  ) throws {
    #if CONDUIT_NATIVE_SCREENS
      MainActor.assumeIsolated {
        guard !chatPageLeaving, let chatPage else { return }
        let token = Int(token)
        switch picker {
        case .files: chatPage.presentPicker(.files(extensions: fileExtensions), token: token)
        case .photos: chatPage.presentPicker(.photos, token: token)
        case .camera: chatPage.presentPicker(.camera, token: token)
        case .webPage: chatPage.askWebPage(token: token)
        }
      }
    #endif
  }

  nonisolated func presentToolSettings(targets: [PlatformNativeChatValveTarget]) throws {
    #if CONDUIT_NATIVE_SCREENS
      MainActor.assumeIsolated {
        guard !chatPageLeaving, let chatPage else { return }
        chatPage.presentToolSettings(
          targets.map {
            ToolSettingsTarget(kind: $0.function ? .function : .tool, id: $0.id, label: $0.label)
          })
      }
    #endif
  }

  nonisolated func presentMcpContent() throws {
    #if CONDUIT_NATIVE_SCREENS
      MainActor.assumeIsolated {
        guard !chatPageLeaving, let chatPage else { return }
        chatPage.presentMcpContent()
      }
    #endif
  }

  nonisolated func dictationLevel(level: Int64) throws {
    #if CONDUIT_NATIVE_SCREENS
      MainActor.assumeIsolated {
        if !chatPageLeaving { chatPage?.dictationLevel(Int(level)) }
      }
    #endif
  }
}

#if CONDUIT_NATIVE_SCREENS
  /// The chat page's drag toward the drawer: where it stands, and whether it
  /// ended before the drawer arrived.
  private struct PageDrag {
    var offset = 0.0
    var endVelocity: Double?
    /// The drawer follows it.
    var driving = false
  }

  extension NativeScreenBridge {
    /// Presents the page over Flutter's view controller, or, while something
    /// is presented over Flutter (the Settings sheet the switch was turned on
    /// in), once that has gone. Shown already, it shows `facts`.
    fileprivate func showChatPage(_ facts: ChatPageFacts) -> Bool {
      if let chatPage {
        // Flutter asks again only after it heard the page go.
        guard !chatPageLeaving else { return false }
        chatPage.show(facts)
        return true
      }
      guard let root = host?.presentingViewController, let scene = root.viewIfLoaded?.window?.windowScene
      else { return false }
      // The page reads the app's open chat through the app's client of the
      // host, which starts with the first native screen.
      let connection = ProtocolProbeBridge.shared.connection
      connection?.start()
      let page = NativeChatPageController(facts: facts, client: connection)
      page.onHandOff = { [weak self] in self?.chatPageHandOff($0) }
      page.onPan = { [weak self] in self?.chatPagePan($0) }
      page.panelSource = self
      page.onAttachWebPage = { [weak self] url, token, done in
        guard let messenger = self?.host?.messenger else {
          done(.failure(PigeonError(code: "unavailable", message: nil, details: nil)))
          return
        }
        NativeChatPageFlutterApi(binaryMessenger: messenger).attachWebPage(
          url: url, token: Int64(token)
        ) { result in
          MainActor.assumeIsolated {
            switch result {
            case .success(let refusal):
              done(.success(refusal.map { WebPageRefusal(words: $0.words, retry: $0.retry) }))
            case .failure(let error): done(.failure(error))
            }
          }
        }
      }
      page.onGone = { [weak self, weak page] in
        guard let page else { return }
        self?.finishChatPage(page)
      }
      chatPage = page
      chatPageLeaving = false
      // Gone with its window: Flutter still hears.
      chatPageSceneObserver = NotificationCenter.default.addObserver(
        forName: UIScene.didDisconnectNotification, object: scene, queue: .main
      ) { [weak self, weak page] _ in
        MainActor.assumeIsolated {
          guard let page else { return }
          self?.finishChatPage(page)
        }
      }
      presentChatPage(page)
      return true
    }

    private func presentChatPage(_ page: NativeChatPageController) {
      guard chatPage === page, !chatPageLeaving else { return }
      guard let root = host?.presentingViewController, root.viewIfLoaded?.window != nil else {
        finishChatPage(page)
        return
      }
      guard root.presentedViewController == nil, !root.isBeingPresented, !root.isBeingDismissed
      else {
        waitForNothingOver(root) { [weak self] in self?.presentChatPage(page) }
        return
      }
      // VoiceOver reaches the page alone; the page's keys are its own.
      root.view.accessibilityElementsHidden = true
      page.loadViewIfNeeded()
      page.view.alpha = 0
      root.present(page, animated: false) {
        UIView.animate(withDuration: 0.2) { page.view.alpha = 1 }
      }
    }

    /// Takes the page away: sliding out for a step aside, at once otherwise.
    /// With the drawer, a sheet or a cover over it, the page hides at once
    /// and goes once they have: dismissing it would take them along, and the
    /// drawer would never tell Flutter it has gone, nor a sheet answer.
    fileprivate func leaveChatPage(stepAside: Bool) {
      guard let page = chatPage else {
        // Already gone: Flutter waits to hear it.
        tellChatPageGone()
        return
      }
      guard !chatPageLeaving else { return }
      chatPageLeaving = true
      pageDrag = nil
      guard page.presentingViewController != nil else {
        // Still waiting to be presented.
        finishChatPage(page)
        return
      }
      // What the page opened over itself goes with it.
      page.dismissOwnSheets()
      if page.presentedViewController != nil {
        page.view.isHidden = true
        if let drawer, drawer.presentingViewController === page { drawer.close() }
        waitForNothingOver(page) { [weak self] in self?.dismissChatPage(page) }
      } else if stepAside {
        page.slideAway { [weak self] in self?.dismissChatPage(page) }
      } else {
        dismissChatPage(page)
      }
    }

    private func dismissChatPage(_ page: NativeChatPageController) {
      guard let presenting = page.presentingViewController else {
        finishChatPage(page)
        return
      }
      // Something came up over it while it slid away.
      if page.presentedViewController != nil {
        page.view.isHidden = true
        waitForNothingOver(page) { [weak self] in self?.dismissChatPage(page) }
        return
      }
      presenting.dismiss(animated: false) { [weak self] in self?.finishChatPage(page) }
    }

    /// The page has gone, however it went: once, Flutter hears it and has
    /// its view, its keys and VoiceOver back.
    private func finishChatPage(_ page: NativeChatPageController) {
      guard chatPage === page else { return }
      // Gone with its window, the page hears no disappearance: it stops here.
      page.stop()
      chatPage = nil
      chatPageLeaving = false
      pageDrag = nil
      chatPageWait?.invalidate()
      chatPageWait = nil
      if let observer = chatPageSceneObserver {
        NotificationCenter.default.removeObserver(observer)
        chatPageSceneObserver = nil
      }
      if let root = host?.presentingViewController {
        root.view.accessibilityElementsHidden = false
        root.becomeFirstResponder()
      }
      UIAccessibility.post(notification: .screenChanged, argument: nil)
      tellChatPageGone()
    }

    private func tellChatPageGone() {
      guard let messenger = host?.messenger else { return }
      NativeChatPageFlutterApi(binaryMessenger: messenger).gone { _ in }
    }

    /// Runs `then` once nothing is presented over `controller`. UIKit tells
    /// a presenter nothing when a sheet over it goes, so this looks four
    /// times a second, only while the page waits.
    private func waitForNothingOver(
      _ controller: UIViewController, then: @escaping () -> Void
    ) {
      chatPageWait?.invalidate()
      chatPageWait = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) {
        [weak self, weak controller] timer in
        MainActor.assumeIsolated {
          guard let controller else {
            timer.invalidate()
            return
          }
          guard controller.presentedViewController == nil, !controller.isBeingPresented,
            !controller.isBeingDismissed
          else { return }
          timer.invalidate()
          if self?.chatPageWait === timer { self?.chatPageWait = nil }
          then()
        }
      }
    }

    /// Flutter's attach panel list: kept for the next panel, and shown in
    /// the one up, in place where only a switch's state changed.
    private func chatPageAttach(_ actions: [PlatformKeyboardAttachmentActionConfig]?) {
      // Not listed yet: the last list stays, for plus and its panel.
      guard let actions, actions != chatPageAttachActions else { return }
      chatPageAttachActions = actions
      chatPagePanel?.update(actions: actions.map(NativeKeyboardAttachmentAction.init))
    }

    private func chatPageHandOff(_ request: NativeChatPageController.HandOff) {
      // Picks the app does not take are not left in the staging folder.
      let staged: [String] =
        if case .attachFiles(let paths, _, _, _) = request { paths } else { [] }
      guard let messenger = host?.messenger else {
        if !staged.isEmpty { DispatchQueue.global(qos: .utility).async { StagedPicks.discard(staged) } }
        return
      }
      var platform: PlatformNativeChatPageHandOff =
        switch request {
        case .sidebar: PlatformNativeChatPageHandOff(kind: .sidebar)
        case .pickModel: PlatformNativeChatPageHandOff(kind: .pickModel)
        case .newChat: PlatformNativeChatPageHandOff(kind: .newChat)
        case .openSettings: PlatformNativeChatPageHandOff(kind: .openSettings)
        case .moreItem(let index, let revision):
          PlatformNativeChatPageHandOff(
            kind: .moreItem, index: Int64(index), revision: Int64(revision))
        case .stepAside: PlatformNativeChatPageHandOff(kind: .stepAside)
        case .draft(let text, let chatId, let revision):
          PlatformNativeChatPageHandOff(
            kind: .draft, revision: Int64(revision), text: text, chatId: chatId)
        case .attach: PlatformNativeChatPageHandOff(kind: .attach)
        case .dictate: PlatformNativeChatPageHandOff(kind: .dictate)
        case .stopDictation: PlatformNativeChatPageHandOff(kind: .stopDictation)
        case .cancelDictation: PlatformNativeChatPageHandOff(kind: .cancelDictation)
        case .sendStarted(let number):
          PlatformNativeChatPageHandOff(kind: .sendStarted, revision: Int64(number))
        case .sendSettled(let number, let accepted):
          PlatformNativeChatPageHandOff(
            kind: .sendSettled, revision: Int64(number), accepted: accepted)
        case .attachAction(let id): PlatformNativeChatPageHandOff(kind: .attachAction, text: id)
        case .attachFiles(let paths, let names, let images, let token):
          PlatformNativeChatPageHandOff(
            kind: .attachFiles, revision: Int64(token), paths: paths, names: names, images: images)
        case .removeAttachment(let key): PlatformNativeChatPageHandOff(kind: .removeAttachment, text: key)
        case .readAloud(let messageIds, let version):
          PlatformNativeChatPageHandOff(
            kind: .readAloud, messageIds: messageIds, version: version.map(Int64.init))
        case .stopReadAloud: PlatformNativeChatPageHandOff(kind: .stopReadAloud)
        case .composerNoticeAction(let revision):
          PlatformNativeChatPageHandOff(kind: .composerNoticeAction, revision: Int64(revision))
        }
      // Whatever shows Flutter's page shows it where the person was reading.
      // An attach action may step aside too (one Flutter's page draws).
      switch request {
      case .stepAside, .attach, .moreItem, .attachAction:
        switch chatPage?.readingPlace() {
        case .end:
          platform.anchorAtEnd = true
        case .message(let id, let offset):
          platform.anchorMessageId = id
          platform.anchorOffset = offset
        case .inside(let id, let fraction):
          platform.anchorMessageId = id
          platform.anchorFraction = fraction
        case nil:
          break
        }
      default:
        break
      }
      // Draft edits and hand-offs share this channel, so an edit always
      // reaches Flutter before the step aside that follows it.
      NativeChatPageFlutterApi(binaryMessenger: messenger).handOff(request: platform) { result in
        // Not taken (no chat page, or refused): the copies are the page's
        // to remove. Taken, the app keeps or removes them itself.
        if case .success(true) = result { return }
        guard !staged.isEmpty else { return }
        DispatchQueue.global(qos: .utility).async { StagedPicks.discard(staged) }
      }
    }

    /// The page's own drag: Flutter is asked for the drawer, which it shows
    /// through `dragStarted` as for its own drag; the moves meanwhile are
    /// kept and the drawer picks the drag up where it stands.
    private func chatPagePan(_ pan: NativeChatPageController.Pan) {
      switch pan {
      case .began:
        guard drawer == nil, !chatPageLeaving, let messenger = host?.messenger else { return }
        pageDrag = PageDrag()
        NativeChatPageFlutterApi(binaryMessenger: messenger).handOff(
          request: PlatformNativeChatPageHandOff(kind: .sidebarDrag)
        ) { [weak self] result in
          // Pigeon answers on the platform thread, the main thread.
          MainActor.assumeIsolated {
            guard case .success(true) = result else {
              if self?.pageDrag?.driving == false { self?.pageDrag = nil }
              return
            }
          }
        }
      case .moved(let offset):
        guard pageDrag != nil else { return }
        pageDrag?.offset = offset
        if pageDrag?.driving == true { drawer?.flutterDragMoved(offset, touchMicros: 0) }
      case .ended(let velocity):
        guard let drag = pageDrag else { return }
        if drag.driving {
          pageDrag = nil
          drawer?.flutterDragEnded(velocity: velocity)
        } else {
          pageDrag?.endVelocity = velocity
        }
      }
    }

    /// The drawer Flutter showed for a drag: when the page's own drag asked
    /// for it, it follows that drag from where it stands.
    fileprivate func followPageDrag(_ drawer: NativeDrawerController) {
      guard var drag = pageDrag, !drag.driving else { return }
      drag.driving = true
      pageDrag = drag
      drawer.flutterDragMoved(drag.offset, touchMicros: 0)
      if let velocity = drag.endVelocity {
        pageDrag = nil
        drawer.flutterDragEnded(velocity: velocity)
      }
    }
  }

  extension ChatPageFacts.DraftRead {
    fileprivate init(_ read: PlatformNativeChatDraftRead) {
      switch read {
      case .unknown: self = .unknown
      case .read: self = .read
      case .unread: self = .unread
      }
    }
  }

  extension ChatPageFacts {
    fileprivate init(_ state: PlatformNativeChatPageState) {
      self.init(
        chatId: state.chatId, title: state.title, model: state.model,
        showsModel: state.showsModel, readOnly: state.readOnly, temporary: state.temporary,
        hermes: state.hermes, answering: state.answering,
        moreItems: state.moreItems.map {
          ChatPageFacts.MoreItem(
            label: $0.label, symbol: $0.symbol, destructive: $0.destructive, enabled: $0.enabled)
        },
        moreRevision: Int(state.moreRevision), rightToLeft: state.rightToLeft,
        languageTag: state.languageTag,
        pageColor: UInt32(truncatingIfNeeded: state.pageColor),
        pageTextColor: UInt32(truncatingIfNeeded: state.pageTextColor),
        draft: state.draft, draftChatId: state.draftChatId,
        draftRead: ChatPageFacts.DraftRead(state.draftRead),
        draftRevision: Int(state.draftRevision), sendOnEnter: state.sendOnEnter,
        regenerates: state.regenerates, deletes: state.deletes,
        inlineActions: state.inlineActions, readAloudMessageId: state.readAloudMessageId,
        readAloud: MessageFacts.ReadAloud(state.readAloud),
        readAloudUsable: state.readAloudUsable,
        dictation: ChatPageFacts.Dictation(state.dictation),
        composerNotice: state.composerNotice,
        composerNoticeRevision: Int(state.composerNoticeRevision),
        composerNoticeAction: state.composerNoticeAction,
        attachOffered: state.attachActions.map { !$0.isEmpty },
        tray: state.tray.map(ChatPageFacts.TrayItem.init),
        // The panel's switches that are on show in the pill.
        activeSwitches: (state.attachActions ?? []).filter { $0.kind == .toggle && $0.selected }.map {
          ChatPageFacts.ActiveSwitch(id: $0.id, label: $0.label, symbol: $0.sfSymbol)
        })
    }
  }

  extension ChatPageFacts.TrayItem {
    fileprivate init(_ item: PlatformNativeChatTrayItem) {
      let status: Status =
        switch item.status {
        case .pending: .pending
        case .uploading: .uploading
        case .completed: .completed
        case .failed: .failed
        }
      self.init(
        key: item.key, name: item.name, size: item.size.map { Int($0) }, image: item.image,
        context: item.context, status: status, progress: item.progress.map { Int($0) },
        error: item.error, thumbnailPath: item.thumbnailPath)
    }
  }

  extension NativeScreenBridge: ChatAttachmentPanelSource {
    /// The standard page's panel, a page's own instance: its taps answer
    /// as the standard page's do (a light tap felt, a disabled row nothing).
    func panel(onSelect: @escaping (_ id: String, _ dismisses: Bool) -> Void) -> UIView? {
      let actions = chatPageAttachActions.map(NativeKeyboardAttachmentAction.init)
      guard !actions.isEmpty else { return nil }
      let panel = NativeKeyboardAttachmentInputView { action in
        guard action.enabled else { return }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        onSelect(action.id, action.dismissesKeyboard)
      }
      panel.update(actions: actions)
      panel.updatePreferredHeight(
        NativeKeyboardAttachmentBridge.shared.keyboardHeight, in: chatPage?.view.window)
      chatPagePanel = panel
      return panel
    }
  }

  extension ChatPageFacts.Dictation {
    fileprivate init(_ dictation: PlatformNativeChatDictation) {
      switch dictation {
      case .idle: self = .idle
      case .starting: self = .starting
      case .listening: self = .listening
      case .transcribing: self = .transcribing
      }
    }
  }

  extension MessageFacts.ReadAloud {
    fileprivate init(_ readAloud: PlatformNativeChatReadAloud) {
      switch readAloud {
      case .idle: self = .idle
      case .preparing: self = .preparing
      case .speaking: self = .speaking
      case .failed: self = .failed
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
