import CarPlay
import UIKit

@MainActor
final class ConduitCarPlaySceneDelegate: UIResponder,
  CPTemplateApplicationSceneDelegate,
  CPInterfaceControllerDelegate {
  private enum VoiceState {
    static let ready = "ready"
    static let listening = "listening"
    static let working = "working"
    static let paused = "paused"
    static let unavailable = "unavailable"
  }

  private weak var interfaceController: CPInterfaceController?
  private var voiceTemplate: CPVoiceControlTemplate?
  private var voiceState = VoiceState.ready
  private var showsCallNotAllowed = false
  private var hasRequestedLaunchStart = false
  private var didNotifyBridgeConnected = false

  func templateApplicationScene(
    _ templateApplicationScene: CPTemplateApplicationScene,
    didConnect interfaceController: CPInterfaceController
  ) {
    self.interfaceController = interfaceController
    interfaceController.delegate = self
    ConduitCarPlayBridge.shared.onSnapshotChanged = { [weak self] snapshot in
      Task { @MainActor in
        self?.apply(snapshot)
      }
    }

    if #available(iOS 26.4, *) {
      let didStartHost = UIApplication.shared.conduitBridgeHostProvider?
        .ensureBridgeHost() != nil
      if !didStartHost {
        print("ConduitCarPlaySceneDelegate: CarPlay bridge host is not ready")
      }

      didNotifyBridgeConnected = true
      ConduitCarPlayBridge.shared.carPlaySceneDidConnect()
      setVoiceRootTemplate(on: interfaceController)
    } else {
      setUnsupportedRootTemplate(on: interfaceController)
    }
  }

  @available(iOS 26.4, *)
  private func setVoiceRootTemplate(on interfaceController: CPInterfaceController) {
    let template = makeVoiceTemplate(unavailable: unavailableTitles)
    voiceTemplate = template
    interfaceController.setRootTemplate(template, animated: false) { success, error in
      if let error {
        print("ConduitCarPlaySceneDelegate: failed to set root template: \(error)")
      } else if !success {
        print("ConduitCarPlaySceneDelegate: root template was not accepted")
      } else {
        Task { @MainActor in
          guard self.interfaceController === interfaceController else { return }
          self.startLaunchVoiceConversationIfNeeded()
        }
      }
    }
  }

  func templateApplicationScene(
    _ templateApplicationScene: CPTemplateApplicationScene,
    didDisconnectInterfaceController interfaceController: CPInterfaceController
  ) {
    interfaceController.delegate = nil
    guard self.interfaceController === interfaceController else { return }

    ConduitCarPlayBridge.shared.onSnapshotChanged = nil
    if didNotifyBridgeConnected {
      ConduitCarPlayBridge.shared.carPlaySceneDidDisconnect()
      didNotifyBridgeConnected = false
    }
    self.interfaceController = nil
    voiceTemplate = nil
    showsCallNotAllowed = false
    hasRequestedLaunchStart = false
  }

  private func setUnsupportedRootTemplate(on interfaceController: CPInterfaceController) {
    let template = CPVoiceControlTemplate(voiceControlStates: [
      CPVoiceControlState(
        identifier: VoiceState.unavailable,
        titleVariants: [appLocalized("carplay.updateIOS", "Update iOS to use Conduit CarPlay"), appLocalized("carplay.requiresIOS", "CarPlay requires iOS 26.4")],
        image: UIImage(systemName: "iphone"),
        repeats: false
      ),
    ])
    voiceTemplate = template
    interfaceController.setRootTemplate(template, animated: false) { success, error in
      if let error {
        print("ConduitCarPlaySceneDelegate: failed to set unsupported root template: \(error)")
      } else if !success {
        print("ConduitCarPlaySceneDelegate: unsupported root template was not accepted")
      }
    }
  }

  private var unavailableTitles: [String] {
    [
      appLocalized("carplay.openOnPhone", "Open Conduit on iPhone"),
      appLocalized("carplay.unavailable", "Conduit unavailable"),
    ]
  }

  @available(iOS 26.4, *)
  private func makeVoiceTemplate(unavailable: [String]) -> CPVoiceControlTemplate {
    let template = CPVoiceControlTemplate(voiceControlStates: [
      makeState(
        identifier: VoiceState.working,
        titleVariants: [appLocalized("carplay.starting", "Conduit is starting"), appLocalized("carplay.startingShort", "Starting")],
        systemImageName: "ellipsis",
        repeats: true,
        actionButtons: [makeEndButton()]
      ),
      makeState(
        identifier: VoiceState.listening,
        titleVariants: [appLocalized("carplay.listening", "Conduit is listening"), appLocalized("carplay.listeningShort", "Listening")],
        systemImageName: "mic.fill",
        repeats: true,
        actionButtons: [makePauseButton(), makeEndButton()]
      ),
      makeState(
        identifier: VoiceState.paused,
        titleVariants: [appLocalized("carplay.paused", "Conversation paused"), appLocalized("carplay.pausedShort", "Paused")],
        systemImageName: "pause.circle.fill",
        repeats: true,
        actionButtons: [makeResumeButton(), makeEndButton()]
      ),
      makeState(
        identifier: VoiceState.unavailable,
        titleVariants: unavailable,
        systemImageName: "iphone",
        repeats: false,
        actionButtons: [makeStartButton()]
      ),
      makeState(
        identifier: VoiceState.ready,
        titleVariants: [appLocalized("Ask Conduit", "Ask Conduit"), "Conduit"],
        systemImageName: "waveform",
        repeats: true,
        actionButtons: [makeStartButton()]
      ),
    ])

    template.backButton = CPBarButton(title: appLocalized("native.close", "Close")) { [weak self] _ in
      Task { @MainActor in
        self?.interfaceController?.popToRootTemplate(animated: true, completion: nil)
      }
    }

    return template
  }

  @available(iOS 26.4, *)
  private func makeState(
    identifier: String,
    titleVariants: [String],
    systemImageName: String,
    repeats: Bool,
    actionButtons: [CPButton]
  ) -> CPVoiceControlState {
    let state = CPVoiceControlState(
      identifier: identifier,
      titleVariants: titleVariants,
      image: UIImage(systemName: systemImageName),
      repeats: repeats
    )
    state.actionButtons = Array(actionButtons.prefix(CPVoiceControlState.maximumActionButtonCount))
    return state
  }

  /// The server has calls switched off for the account
  /// (`VoiceCallRefusal.notAllowed`). A template keeps its states' titles, so
  /// one that says so takes its place.
  @available(iOS 26.4, *)
  private func showCallNotAllowed() {
    showsCallNotAllowed = true
    voiceState = VoiceState.unavailable
    replaceVoiceTemplate(unavailable: [
      appLocalized("carplay.callNotAllowed", "Your account can't make voice calls on this server.")
    ])
  }

  /// The next call may fail for another reason.
  private func forgetCallNotAllowed() {
    guard #available(iOS 26.4, *), showsCallNotAllowed else { return }
    showsCallNotAllowed = false
    replaceVoiceTemplate(unavailable: unavailableTitles)
  }

  /// The template in place stays the one in use when CarPlay does not take
  /// the new one.
  @available(iOS 26.4, *)
  private func replaceVoiceTemplate(unavailable: [String]) {
    guard let interfaceController else { return }
    let template = makeVoiceTemplate(unavailable: unavailable)
    interfaceController.setRootTemplate(template, animated: false) { [weak self] success, _ in
      Task { @MainActor in
        guard let self, self.interfaceController === interfaceController else { return }
        if success { self.voiceTemplate = template }
        self.activate(self.voiceState)
      }
    }
  }

  private func startLaunchVoiceConversationIfNeeded() {
    guard !hasRequestedLaunchStart else { return }

    let snapshot = ConduitCarPlayBridge.shared.latestSnapshot
    if snapshot.isActive {
      apply(snapshot)
      return
    }

    hasRequestedLaunchStart = true
    startVoiceConversation()
  }

  private func makeStartButton() -> CPButton {
    let button = CPButton(image: UIImage(systemName: "phone.arrow.up.right") ?? UIImage()) {
      [weak self] _ in
      Task { @MainActor in
        self?.startVoiceConversation()
      }
    }
    button.title = appLocalized("carplay.start", "Start")
    return button
  }

  private func makePauseButton() -> CPButton {
    let button = CPButton(image: UIImage(systemName: "pause.fill") ?? UIImage()) {
      [weak self] _ in
      Task { @MainActor in
        self?.pauseVoiceConversation()
      }
    }
    button.title = appLocalized("carplay.pause", "Pause")
    return button
  }

  private func makeResumeButton() -> CPButton {
    let button = CPButton(image: UIImage(systemName: "play.fill") ?? UIImage()) {
      [weak self] _ in
      Task { @MainActor in
        self?.resumeVoiceConversation()
      }
    }
    button.title = appLocalized("carplay.resume", "Resume")
    return button
  }

  private func makeEndButton() -> CPButton {
    let button = CPButton(image: UIImage(systemName: "phone.down.fill") ?? UIImage()) {
      [weak self] _ in
      Task { @MainActor in
        self?.endVoiceConversation()
      }
    }
    button.title = appLocalized("carplay.end", "End")
    return button
  }

  private func startVoiceConversation() {
    forgetCallNotAllowed()
    activate(VoiceState.working)
    ConduitCarPlayBridge.shared.startVoiceConversation { [weak self] result in
      Task { @MainActor in
        guard let self else { return }
        if !result.success {
          print("ConduitCarPlaySceneDelegate: unable to start voice conversation: \(result.error ?? "unknown error")")
          if #available(iOS 26.4, *), result.error == "notAllowed" {
            self.showCallNotAllowed()
          } else {
            self.activate(VoiceState.unavailable)
          }
        } else if let snapshot = result.snapshot {
          self.apply(snapshot)
        } else {
          self.activate(VoiceState.working)
        }
      }
    }
  }

  private func endVoiceConversation() {
    activate(VoiceState.working)
    ConduitCarPlayBridge.shared.endVoiceConversation { [weak self] result in
      Task { @MainActor in
        guard let self else { return }
        if !result.success {
          print("ConduitCarPlaySceneDelegate: unable to end voice conversation: \(result.error ?? "unknown error")")
          self.activate(VoiceState.unavailable)
        } else if let snapshot = result.snapshot {
          self.apply(snapshot)
        } else {
          self.activate(VoiceState.ready)
        }
      }
    }
  }

  private func pauseVoiceConversation() {
    ConduitCarPlayBridge.shared.pauseVoiceConversation { [weak self] result in
      Task { @MainActor in
        guard let self else { return }
        if !result.success {
          print("ConduitCarPlaySceneDelegate: unable to pause voice conversation: \(result.error ?? "unknown error")")
          if let snapshot = result.snapshot {
            self.apply(snapshot)
          } else {
            self.activate(VoiceState.unavailable)
          }
        } else if let snapshot = result.snapshot {
          self.apply(snapshot)
        } else {
          self.activate(VoiceState.paused)
        }
      }
    }
  }

  private func resumeVoiceConversation() {
    activate(VoiceState.working)
    ConduitCarPlayBridge.shared.resumeVoiceConversation { [weak self] result in
      Task { @MainActor in
        guard let self else { return }
        if !result.success {
          print("ConduitCarPlaySceneDelegate: unable to resume voice conversation: \(result.error ?? "unknown error")")
          if let snapshot = result.snapshot {
            self.apply(snapshot)
          } else {
            self.activate(VoiceState.unavailable)
          }
        } else if let snapshot = result.snapshot {
          self.apply(snapshot)
        } else {
          self.activate(VoiceState.listening)
        }
      }
    }
  }

  private func apply(_ snapshot: ConduitCarPlayVoiceSnapshot) {
    if snapshot.isActive { forgetCallNotAllowed() }
    switch snapshot.phase {
    case "listening":
      activate(VoiceState.listening)
    case "paused", "muted":
      activate(VoiceState.paused)
    case "starting", "connecting", "thinking", "speaking", "ending":
      activate(VoiceState.working)
    case "failed":
      activate(VoiceState.unavailable)
    default:
      activate(snapshot.isActive ? VoiceState.working : VoiceState.ready)
    }
  }

  private func activate(_ identifier: String) {
    voiceState = identifier
    voiceTemplate?.activateVoiceControlState(withIdentifier: identifier)
  }
}
