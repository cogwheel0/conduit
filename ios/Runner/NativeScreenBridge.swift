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
    /// The screen pushed over Flutter's view, from Flutter's request until
    /// it has gone.
    private weak var shown: PushedScreenStack?
    private var shownSceneObserver: NSObjectProtocol?
    /// The drawer over the live Flutter view, from its request until it has
    /// gone.
    private weak var drawer: NativeDrawerController?
    private var drawerSceneObserver: NSObjectProtocol?
    /// The native chat page, from Flutter's request until it has gone,
    /// waiting meanwhile to be laid if a screen is pushed.
    private var chatPage: NativeChatPageController?
    private var chatPageLife = ChatPageLife()
    /// The composer's attach panel as Flutter last listed it, and the panel
    /// the page shows from it, kept up to date.
    private var chatPageAttachActions: [PlatformKeyboardAttachmentActionConfig] = []
    private weak var chatPagePanel: NativeKeyboardAttachmentInputView?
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
    /// Pushes `screen` onto a navigation stack that the window's root lays
    /// over Flutter's live view: the screen slides in as a pushed one does,
    /// with the system's back button and back swipe, and going back reveals
    /// Flutter's page as it is. Flutter hears how it ended once the stack has
    /// gone.
    ///
    /// Refused while the chat page or the drawer is up, or anything is
    /// presented over the window (a sheet): the stack would lie under it.
    ///
    /// No state is saved for restoration: the app restores none of its own
    /// screens, so after iOS ends it in the background a launch starts
    /// Flutter afresh and no native screen comes back.
    private func show(
      _ screen: PlatformNativeScreen,
      completion: @escaping (Result<PlatformNativeScreenResult, Error>) -> Void
    ) {
      guard let make = Self.maker(of: screen), shown == nil,
        let flutter = host?.presentingViewController,
        let root = flutter.parent as? NativeScreenRoot,
        let scene = root.contentView.window?.windowScene,
        root.slots.mayPush(presented: flutter.presentedViewController != nil)
      else {
        completion(.success(PlatformNativeScreenResult(exit: .unavailable)))
        return
      }
      weak var pushed: PushedScreenStack?
      let content = make { exit in pushed?.handBack(exit) }
      let stack = PushedScreenStack(
        screen: content, root: root, statusBarUnder: flutter
      ) { [weak self] exit in
        self?.shownGone()
        completion(.success(Self.result(of: exit)))
      }
      pushed = stack
      // The app's client of the host starts with the first screen, so a
      // launch builds nothing for screens nobody opens.
      ProtocolProbeBridge.shared.connection?.start()
      shown = stack
      // Gone with its window: Flutter still hears.
      shownSceneObserver = NotificationCenter.default.addObserver(
        forName: UIScene.didDisconnectNotification, object: scene, queue: .main
      ) { [weak stack] _ in
        MainActor.assumeIsolated { stack?.end() }
      }
      stack.show()
    }

    private func shownGone() {
      shown = nil
      if let observer = shownSceneObserver {
        NotificationCenter.default.removeObserver(observer)
        shownSceneObserver = nil
      }
      UIAccessibility.post(notification: .screenChanged, argument: nil)
      // The chat page waits for a pushed screen to go.
      if let chatPage { perform(chatPageLife.stackGone(), chatPage) }
    }

    private static func result(of exit: PushedScreenExit) -> PlatformNativeScreenResult {
      switch exit {
      case .closed: PlatformNativeScreenResult(exit: .closed)
      case .openChat(let chatId): PlatformNativeScreenResult(exit: .openChat, chatId: chatId)
      case .shareChat(let chatId): PlatformNativeScreenResult(exit: .shareChat, chatId: chatId)
      }
    }

    /// Makes `screen`, given what hands a chat back to Flutter (to open or
    /// to share); nil for a screen this build leaves out.
    private static func maker(
      of screen: PlatformNativeScreen
    ) -> ((@escaping (PushedScreenExit) -> Void) -> UIViewController)? {
      switch screen {
      case .placeholder:
        #if DEBUG || CONDUIT_PROFILE
          return { handBack in
            NativePlaceholderScreen.make(openChat: { handBack(.openChat($0)) })
          }
        #else
          return nil
        #endif
      case .archivedChats:
        return { handBack in
          ArchivedChatsScreen.make(client: ProtocolProbeBridge.shared.connection) { exit in
            switch exit {
            case .openChat(let chatId): handBack(.openChat(chatId))
            case .shareChat(let chatId): handBack(.shareChat(chatId))
            }
          }
        }
      }
    }
  #endif
}

/// The drawer over the live Flutter view (`NativeDrawerHostApi`). Pigeon
/// calls these on the main thread; Flutter's drag reaches `dragMoved` once
/// per move of the finger, which only moves a layer.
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
    /// Lays the drawer over the window's root, Flutter's view and the chat
    /// page staying in the window under it. Refused while one is up or
    /// going, while a screen is pushed, or while anything is presented over
    /// the window (a sheet): Flutter's drag and its button are then not
    /// Flutter's to give. It pushes the root's content view aside, the chat
    /// page with Flutter's view.
    fileprivate func showDrawer(_ request: PlatformNativeDrawerRequest, dragging: Bool) -> Bool {
      guard drawer == nil, shown == nil,
        let make = drawerContent(request),
        let flutter = host?.presentingViewController,
        let root = flutter.parent as? NativeScreenRoot,
        root.slots.mayOpenDrawer(presented: flutter.presentedViewController != nil),
        let scene = root.contentView.window?.windowScene
      else { return false }
      let controller = NativeDrawerController(
        root: root,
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
        guard let self else { return }
        // Gone, though a hand-off may still hold it: a new one may open.
        if self.drawer === controller {
          self.drawer = nil
          if let observer = self.drawerSceneObserver {
            NotificationCenter.default.removeObserver(observer)
            self.drawerSceneObserver = nil
          }
        }
        self.pageDrag = nil
        // The keys go back to the page under it, and the status bar's tap
        // stays its transcript's.
        if let chatPage = self.chatPage, !self.chatPageLife.isLeaving {
          chatPage.takeKeys()
          chatPage.quietFlutterScrollers()
        }
        guard let messenger = self.host?.messenger else { return }
        NativeDrawerFlutterApi(binaryMessenger: messenger).closed { _ in }
      }
      drawer = controller
      // Gone with its window: Flutter still hears.
      drawerSceneObserver = NotificationCenter.default.addObserver(
        forName: UIScene.didDisconnectNotification, object: scene, queue: .main
      ) { [weak self] _ in
        MainActor.assumeIsolated { self?.drawer?.end() }
      }
      controller.show(opening: !dragging)
      if dragging {
        controller.beginFlutterDrag()
        followPageDrag(controller)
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
/// drawer, it is a child of the window's root and leaves Flutter's view in
/// the window, drawing (a plain page meanwhile) and in charge of its own
/// lifecycle.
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
        if !chatPageLife.isLeaving { chatPage?.show(ChatPageFacts(state)) }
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
        guard !chatPageLife.isLeaving, let chatPage else { return }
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
        guard !chatPageLife.isLeaving, let chatPage else { return }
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
        guard !chatPageLife.isLeaving, let chatPage else { return }
        chatPage.presentMcpContent()
      }
    #endif
  }

  nonisolated func sendDictation(text: String) throws {
    #if CONDUIT_NATIVE_SCREENS
      MainActor.assumeIsolated {
        if !chatPageLife.isLeaving { chatPage?.sendDictation(text) }
      }
    #endif
  }

  nonisolated func dictationLevel(level: Int64) throws {
    #if CONDUIT_NATIVE_SCREENS
      MainActor.assumeIsolated {
        if !chatPageLife.isLeaving { chatPage?.dictationLevel(Int(level)) }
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
    /// Lays the page over Flutter's view, at once even under a sheet over
    /// the window, or once a pushed screen has gone. Shown already, it shows
    /// `facts`.
    fileprivate func showChatPage(_ facts: ChatPageFacts) -> Bool {
      if let chatPage {
        // Flutter asks again only after it heard the page go.
        guard !chatPageLife.isLeaving else { return false }
        chatPage.show(facts)
        return true
      }
      guard let flutter = host?.presentingViewController,
        let root = flutter.parent as? NativeScreenRoot,
        let scene = root.contentView.window?.windowScene
      else { return false }
      // The page reads the app's open chat through the app's client of the
      // host, which starts with the first native screen.
      let connection = ProtocolProbeBridge.shared.connection
      connection?.start()
      let page = NativeChatPageController(facts: facts, client: connection)
      page.flutterView = flutter.view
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
      chatPage = page
      chatPageLife = ChatPageLife()
      // Gone with its window: Flutter still hears.
      chatPageSceneObserver = NotificationCenter.default.addObserver(
        forName: UIScene.didDisconnectNotification, object: scene, queue: .main
      ) { [weak self] _ in
        MainActor.assumeIsolated {
          guard let self, let page = self.chatPage else { return }
          self.perform(self.chatPageLife.ended(), page)
        }
      }
      perform(chatPageLife.start(stackUp: root.slots.stack), page)
      return true
    }

    /// Takes the page away: sliding out for a step aside, at once otherwise.
    /// Nothing over it holds it back: what it opened goes with it, and the
    /// app's own sheets stay up over Flutter's page.
    fileprivate func leaveChatPage(stepAside: Bool) {
      guard let page = chatPage else {
        // Already gone: Flutter waits to hear it.
        tellChatPageGone()
        return
      }
      if !chatPageLife.isLeaving { pageDrag = nil }
      perform(chatPageLife.leave(stepAside: stepAside), page)
    }

    private func perform(_ action: ChatPageLife.Action, _ page: NativeChatPageController) {
      guard chatPage === page else { return }
      switch action {
      case .nothing:
        break
      case .add:
        guard let flutter = host?.presentingViewController,
          let root = flutter.parent as? NativeScreenRoot
        else { return }
        // VoiceOver reaches the page alone (it is modal too).
        flutter.view.accessibilityElementsHidden = true
        page.loadViewIfNeeded()
        page.view.alpha = 0
        root.addPage(page)
        UIView.animate(withDuration: 0.2) { page.view.alpha = 1 }
      case .slide:
        page.slideAway { [weak self, weak page] in
          guard let self, let page else { return }
          self.perform(self.chatPageLife.slid(), page)
        }
      case .remove:
        finishChatPage(page)
      }
    }

    /// The page has gone, however it went: once, Flutter hears it and has
    /// its view and VoiceOver back.
    private func finishChatPage(_ page: NativeChatPageController) {
      page.closeOpened()
      page.stop()
      let flutter = host?.presentingViewController
      (flutter?.parent as? NativeScreenRoot)?.removePage(page)
      chatPage = nil
      pageDrag = nil
      if let observer = chatPageSceneObserver {
        NotificationCenter.default.removeObserver(observer)
        chatPageSceneObserver = nil
      }
      flutter?.view.accessibilityElementsHidden = false
      UIAccessibility.post(notification: .screenChanged, argument: nil)
      tellChatPageGone()
    }

    private func tellChatPageGone() {
      guard let messenger = host?.messenger else { return }
      NativeChatPageFlutterApi(binaryMessenger: messenger).gone { _ in }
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
      // A branch's Hermes session opens as the drawer's Hermes list opens
      // one: the chat page's own hand-off opens only the sidebar's chats.
      if case .openHermesSession(let id) = request {
        let page = chatPage
        let asked = page?.conversation
        Task { [weak self, weak page] in
          // Cancelled (something newer took over) says nothing.
          guard await self?.handOff(.openHermesSession(id)) == .failed, let page, self?.chatPage === page else { return }
          page.sayCannotOpen(asked: asked)
        }
        return
      }
      // Picks the app does not take are not left in the staging folder.
      let staged: [String] =
        switch request {
        case .attachFiles(let paths, _, _, _), .pasteImages(let paths, _, _): paths
        default: []
        }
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
        case .openComputer: PlatformNativeChatPageHandOff(kind: .openComputer)
        case .openChat(let chatId): PlatformNativeChatPageHandOff(kind: .openChat, chatId: chatId)
        case .openHermesSession: preconditionFailure("handed to the drawer above")
        case .stepAside: PlatformNativeChatPageHandOff(kind: .stepAside)
        case .draft(let text, let chatId, let revision):
          PlatformNativeChatPageHandOff(
            kind: .draft, revision: Int64(revision), text: text, chatId: chatId)
        case .attach: PlatformNativeChatPageHandOff(kind: .attach)
        case .dictate: PlatformNativeChatPageHandOff(kind: .dictate)
        case .stopDictation: PlatformNativeChatPageHandOff(kind: .stopDictation)
        case .cancelDictation: PlatformNativeChatPageHandOff(kind: .cancelDictation)
        case .sendStarted(let number, let chatId, let queued):
          PlatformNativeChatPageHandOff(
            kind: .sendStarted, revision: Int64(number), chatId: chatId, queued: queued)
        case .sendSettled(let number, let accepted):
          PlatformNativeChatPageHandOff(
            kind: .sendSettled, revision: Int64(number), accepted: accepted)
        case .attachAction(let id): PlatformNativeChatPageHandOff(kind: .attachAction, text: id)
        case .attachFiles(let paths, let names, let images, let token):
          PlatformNativeChatPageHandOff(
            kind: .attachFiles, revision: Int64(token), paths: paths, names: names, images: images)
        case .pasteImages(let paths, let names, let owner):
          PlatformNativeChatPageHandOff(
            kind: .pasteImages, revision: Int64(owner), paths: paths, names: names, images: true)
        case .removeAttachment(let key): PlatformNativeChatPageHandOff(kind: .removeAttachment, text: key)
        case .readAloud(let messageIds, let version):
          PlatformNativeChatPageHandOff(
            kind: .readAloud, messageIds: messageIds, version: version.map(Int64.init))
        case .stopReadAloud: PlatformNativeChatPageHandOff(kind: .stopReadAloud)
        case .composerNoticeAction(let revision):
          PlatformNativeChatPageHandOff(kind: .composerNoticeAction, revision: Int64(revision))
        case .voiceCall: PlatformNativeChatPageHandOff(kind: .voiceCall)
        }
      // Whatever shows Flutter's page shows it where the person was reading.
      // An attach action may step aside too (one Flutter's page draws), and
      // a call does once it is up.
      switch request {
      case .stepAside, .attach, .attachAction, .voiceCall:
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
        guard drawer == nil, !chatPageLife.isLeaving, let messenger = host?.messenger
        else { return }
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

  extension ChatPageFacts.TemporaryAction {
    fileprivate init(_ action: PlatformNativeChatTemporaryAction) {
      switch action {
      case .none: self = .none
      case .toggle: self = .toggle
      case .save: self = .save
      }
    }
  }

  extension ChatPageFacts {
    fileprivate init(_ state: PlatformNativeChatPageState) {
      self.init(
        chatId: state.chatId, title: state.title, model: state.model,
        showsModel: state.showsModel, readOnly: state.readOnly, temporary: state.temporary,
        hermes: state.hermes, answering: state.answering, responding: state.responding,
        temporaryAction: ChatPageFacts.TemporaryAction(state.temporaryAction),
        temporaryActionEnabled: state.temporaryActionEnabled, computer: state.computer,
        showsNewChat: state.showsNewChat, rightToLeft: state.rightToLeft,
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
        },
        pasteOwner: state.pasteOwner.map { Int($0) })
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
#endif
