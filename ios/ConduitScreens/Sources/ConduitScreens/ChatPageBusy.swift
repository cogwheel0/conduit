import ConduitProtocol
import Foundation

/// What the open chat's answer allows, before anything is typed (the core's
/// `ComposerBusyFacts`, carried by `QueueState`).
public struct BusyFacts: Equatable, Sendable {
  /// A reply is being written: one streaming, or a Hermes Desktop turn the
  /// gateway runs.
  public var answering: Bool
  /// That reply is this account's to stop, and is being written.
  public var stop: Bool
  /// A message typed now is queued behind it.
  public var queue: Bool
  public var hermes: QueueHermes

  public init(answering: Bool = false, stop: Bool = false, queue: Bool = false, hermes: QueueHermes = .none) {
    self.answering = answering
    self.stop = stop
    self.queue = queue
    self.hermes = hermes
  }

  /// The core's facts for the chat shown (nil until read), with a reply the
  /// page knows of first (`pageAnswering`: the app says one runs, or the
  /// services refused a send for one). Such a reply is the page's to stop
  /// until the core says whose it is. None is where the page knows that
  /// nothing is being written (`pageStops` false): an answer waiting in the
  /// outbox, though the core's facts may still be the ones from before.
  public init(_ state: QueueState?, pageAnswering: Bool, pageStops: Bool = true) {
    let core = state?.answering ?? false
    let waiting = pageAnswering && !pageStops
    self.init(
      answering: core || pageAnswering,
      stop: !waiting && (core ? state?.stop ?? false : pageAnswering),
      queue: state?.offer ?? false,
      hermes: state?.hermes ?? .none)
  }
}

/// What Return does with the message box (the core's `ComposerBusyReturn`).
public enum BusyReturn: String, Equatable, Sendable {
  case send
  case queue
  case sendNext
  case nothing
}

/// What the message box offers now (the core's `ComposerBusyActions`).
public struct BusyActions: Equatable, Sendable {
  public var stop: Bool
  /// A Queue control.
  public var queue: Bool
  /// Steer (and Send Next) for a Hermes Desktop turn.
  public var steer: Bool
  public var returnKey: BusyReturn
  /// The round button starts a voice call.
  public var voiceCall: Bool

  public init(stop: Bool, queue: Bool, steer: Bool, returnKey: BusyReturn, voiceCall: Bool = false) {
    self.stop = stop
    self.queue = queue
    self.steer = steer
    self.returnKey = returnKey
    self.voiceCall = voiceCall
  }
}

/// The composer as the busy rule draws it: the round button does what
/// Return does, Stop stands in the microphone's place while it does
/// something else, and Steer in plus's.
public struct ComposerFace: Equatable, Sendable {
  public enum Disc: Equatable, Sendable {
    case send(enabled: Bool)
    case stop
    case queue(enabled: Bool)
    case sendNext(enabled: Bool)
    /// A waveform that starts a voice call.
    case voiceCall
  }

  public var disc: Disc
  public var stopAside: Bool
  public var steer: Bool
  /// Steer waits while a call for the words is out.
  public var steerEnabled: Bool
  /// Steer's menu also offers Redirect (`ComposerOptions.redirect`).
  public var redirect: Bool

  public init(
    disc: Disc, stopAside: Bool = false, steer: Bool = false, steerEnabled: Bool = true, redirect: Bool = false
  ) {
    self.disc = disc
    self.stopAside = stopAside
    self.steer = steer
    self.steerEnabled = steer && steerEnabled
    self.redirect = steer && redirect
  }
}

extension ComposerRules {
  /// What a press on the round button, Return, or Steer does.
  public enum Tap: Equatable, Sendable {
    case none
    /// The text as it goes out: trimmed.
    case send(String)
    case stop
    case queue(String)
    case sendNext(String)
    case steer(String)
    case redirect(String)
    case voiceCall
  }

  /// The core's `composerBusyActions`, held to its shared cases
  /// (`busy_composer.json`): `typed` words, `files` in the tray, one of them
  /// `uploading` (or failed), `sendingDraft`, the words on screen being
  /// sent themselves, `voiceCall`, the chat offers a call from the box, and
  /// `ownModels`, the message has models picked for it alone (never here).
  public static func busyActions(
    _ facts: BusyFacts, typed: Bool, files: Bool = false, uploading: Bool = false, sendingDraft: Bool = false,
    voiceCall: Bool = false, ownModels: Bool = false
  ) -> BusyActions {
    let draft = typed || files
    let waits = ownModels && (facts.answering || facts.queue || facts.hermes != .none)
    let returnKey: BusyReturn =
      if waits {
        .nothing
      } else if facts.queue && draft {
        .queue
      } else if !draft || uploading {
        .nothing
      } else if facts.hermes != .none {
        typed ? .sendNext : .nothing
      } else if facts.answering {
        .nothing
      } else {
        .send
      }
    return BusyActions(
      stop: facts.answering && facts.stop,
      queue: draft && facts.answering && !sendingDraft && facts.queue && !waits,
      steer: typed && facts.hermes == .steer && !waits,
      returnKey: returnKey,
      voiceCall: voiceCall && !draft && !facts.answering)
  }

  /// `busyActions` for the field's `text` and the app composer's `tray`:
  /// context alone is no message.
  public static func busyActions(
    _ facts: BusyFacts, text: String, tray: [ChatPageFacts.TrayItem], voiceCall: Bool = false
  ) -> BusyActions {
    let files = tray.filter { !$0.context }
    return busyActions(
      facts, typed: !trimmed(text).isEmpty, files: !files.isEmpty,
      uploading: files.contains { $0.status != .completed }, voiceCall: voiceCall)
  }

  /// `busyActions` for the open page: the core's `queue` state for its chat
  /// (nil until read), what the app says of the page, `refused` when the
  /// services refused a send for a reply the app does not show, and the
  /// field's `text`. A call is offered wherever the composer shows, as
  /// Flutter's chat page offers it: where one cannot run, the app says why.
  public static func busyActions(
    _ queue: QueueState?, page: ChatPageFacts, refused: Bool, text: String
  ) -> BusyActions {
    busyActions(
      BusyFacts(queue, pageAnswering: page.answering || refused, pageStops: page.responding || refused),
      text: text, tray: page.tray, voiceCall: true)
  }

  /// The composer for `actions`. `callOut`: a queue or steer call for the
  /// last words is out, so nothing that takes words goes until it answers.
  /// `redirect`: the gateway offers Redirect, in Steer's menu.
  public static func face(_ actions: BusyActions, callOut: Bool = false, redirect: Bool = false) -> ComposerFace {
    let disc: ComposerFace.Disc =
      switch actions.returnKey {
      case .send: .send(enabled: !callOut)
      case .queue: .queue(enabled: !callOut)
      case .sendNext: .sendNext(enabled: !callOut)
      case .nothing: actions.stop ? .stop : actions.voiceCall ? .voiceCall : .send(enabled: false)
      }
    let aside = actions.stop && disc != .stop
    return ComposerFace(
      disc: disc, stopAside: aside, steer: actions.steer, steerEnabled: !callOut, redirect: redirect)
  }

  /// What the round button does.
  public static func tap(_ actions: BusyActions, text: String, callOut: Bool = false) -> Tap {
    switch face(actions, callOut: callOut).disc {
    case .stop: .stop
    case .voiceCall: .voiceCall
    case .send(false), .queue(false), .sendNext(false): .none
    case .send(true): .send(trimmed(text))
    case .queue(true): .queue(trimmed(text))
    case .sendNext(true): .sendNext(trimmed(text))
    }
  }

  /// What a Return that sends does: what the round button does, but never
  /// Stop or a call.
  public static func returnTap(_ actions: BusyActions, text: String, callOut: Bool = false) -> Tap {
    let tap = tap(actions, text: text, callOut: callOut)
    return tap == .stop || tap == .voiceCall ? .none : tap
  }

  /// What Steer does: only where the gateway takes it.
  public static func steerTap(_ actions: BusyActions, text: String, callOut: Bool = false) -> Tap {
    actions.steer && !callOut ? .steer(trimmed(text)) : .none
  }

  /// What a tap on Steer does: it steers, or, where the gateway offers
  /// Redirect, it opens the menu holding Steer and Redirect and sends
  /// nothing by itself ("Menu on Steer", as Flutter's page).
  public enum SteerButton: Equatable, Sendable {
    case hidden
    case steers
    case opensMenu
  }

  public static func steerButton(_ face: ComposerFace) -> SteerButton {
    !face.steer ? .hidden : face.redirect ? .opensMenu : .steers
  }

  /// What Redirect in Steer's menu does: only where Steer is, and where the
  /// gateway `offered` it.
  public static func redirectTap(_ actions: BusyActions, text: String, callOut: Bool = false, offered: Bool) -> Tap {
    offered && actions.steer && !callOut ? .redirect(trimmed(text)) : .none
  }
}

#if os(iOS)
  import UIKit

  /// The page's composer while an answer runs, and its queue: what the busy
  /// rule offers is done here, and the queue's line and sheet are shown.
  extension NativeChatPageController {
    /// The app's dictation ended, and `text`, all that the draft holds, is to
    /// be sent.
    public func sendDictation(_ text: String) {
      guard isViewLoaded else { return }
      page.dictatedWords = text
      page.sendDictated()
    }
  }

  extension ChatPageContentController {
    /// What the busy rule offers for the field and the tray now.
    var busyActions: BusyActions {
      ComposerRules.busyActions(queue?.state, page: facts, refused: refusedAsRunning, text: composer.text)
    }

    /// Words queued or handed to Hermes are on their way, or a saved
    /// recording's words are (Flutter's composer sends nothing while one
    /// is transcribed: a send would discard it).
    var wordsOut: Bool { (queue?.isBusy("words") ?? false) || recordings?.transcribing != nil }

    /// The composer as the busy rule draws it, Steer's menu with Redirect
    /// where the gateway offers it.
    var busyFace: ComposerFace {
      ComposerRules.face(busyActions, callOut: wordsOut, redirect: hermesQueue?.redirect ?? false)
    }

    func wireQueue() {
      queueRow.isHidden = true
      queueRow.addAction(UIAction { [weak self] _ in self?.openQueue() }, for: .touchUpInside)
      queueRow.onRetry = { [weak self] in self?.retryQueue() }
      queue?.onChange = { [weak self] in
        self?.hermesQueue?.steerShown(self?.queue?.state?.hermes == .steer)
        self?.showButton()
        self?.showQueue()
      }
      hermesQueue?.onChange = { [weak self] in
        self?.showButton()
        self?.showQueue()
        self?.transcript?.workingDirectoryChanged()
      }
      // Another gateway's queue: what the sheet shows of the last one goes.
      hermesQueue?.onConnectionChange = { [weak self] in self?.queueSheet?.close() }
      composer.onRedirect = { [weak self] in self?.redirectTapped() }
      // The queue and the prompt are read once the page's subscription names
      // the chat, so no change told after the read is missed.
      model?.onSubscribed = { [weak self] in
        if let queue = self?.queue { Task { await queue.refresh() } }
        if let hermesQueue = self?.hermesQueue { Task { await hermesQueue.refresh() } }
        if let prompt = self?.prompt { Task { await prompt.refresh() } }
      }
    }

    func act(_ tap: ComposerRules.Tap) {
      switch tap {
      case .none:
        break
      case .stop:
        Task { [weak self, model] in
          try? await model?.stopAnswering()
          self?.refusedAsRunning = false
          self?.showButton()
        }
      case .send(let words):
        send(words, typed: composer.text)
      case .queue, .sendNext, .steer, .redirect:
        handOver(tap)
      case .voiceCall:
        // The app starts it; its screen is Flutter's page's, which the page
        // steps aside to once the call is up.
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        handOff?(.voiceCall)
      }
    }

    /// Sends what a dictation left to be sent, as Return would, once the app
    /// says that it is over.
    func sendDictated() {
      guard let words = dictatedWords,
        let sends = ComposerRules.sendsDictated(
          words, dictation: facts.dictation, field: composer.text, editing: editingQuestion != nil)
      else { return }
      dictatedWords = nil
      if sends, !composer.isHidden { primary(returnKey: true) }
    }

    func steerTapped() {
      guard ComposerRules.sends(dictation: facts.dictation), editingQuestion == nil else { return }
      act(ComposerRules.steerTap(busyActions, text: composer.text, callOut: wordsOut))
    }

    private func redirectTapped() {
      guard ComposerRules.sends(dictation: facts.dictation), editingQuestion == nil else { return }
      act(
        ComposerRules.redirectTap(
          busyActions, text: composer.text, callOut: wordsOut, offered: hermesQueue?.redirect ?? false))
    }

    /// Sends of the draft, counted for the app to note each one's saved
    /// recordings: across every page, as the app's composer outlives one.
    private static var sends = 0

    /// Empties the field for a send of the draft, whose number this is. The
    /// app is told first: emptied by hand, a draft under what the field had
    /// comes back.
    func emptyForSend(queued: Bool = false) -> Int {
      Self.sends += 1
      let number = Self.sends
      handOff?(.sendStarted(number, chatId: draft.chatId, queued: queued))
      composer.text = ""
      edited("")
      return number
    }

    /// Queues the words, or hands them to the Hermes turn. The field clears
    /// at once and the keyboard stays, as the standard page's; refused, the
    /// words come back into the field of the conversation they were typed
    /// in, with why when there is something to say. Queued after the answer
    /// ended, they come back and nothing is said: the button is Send again.
    private func handOver(_ tap: ComposerRules.Tap) {
      guard let queue, let model else { return }
      let typed = composer.text
      let tray = facts.tray.map(\.key)
      let conversation = model.conversation
      let shown = (chatId: model.chatId, conversation: conversation)
      let number = emptyForSend(queued: true)
      let report = appHandOff
      Task { [weak self] in
        var taken = false
        defer { report?(.sendSettled(number, accepted: taken)) }
        var back: String?
        var notice: String?
        switch tap {
        case .queue(let words):
          switch await queue.add(words, tray: tray, shown: shown) {
          case .queued(let first):
            taken = true
            if first { notice = self?.strings.queuedDraftsSessionNote }
          case .refused(let reason):
            back = SendRecovery.textBack(reason, typed: typed, words: words, sameConversation: true)
            // The files changed under the press: they are to be looked at
            // before the words go again.
            if case .trayChanged = reason { notice = self?.strings.nativeChatPageTrayChanged }
          case .ignored: break
          }
        case .steer(let words), .sendNext(let words), .redirect(let words):
          let redirects = if case .redirect = tap { true } else { false }
          let steers = if case .sendNext = tap { false } else { true }
          switch await queue.steer(words, steer: steers, redirect: redirects, shown: shown) {
          case .done: taken = true
          case .ignored: break
          case .uncertain:
            back = typed
            notice = self?.strings.hermesSteerUncertain
          case .refused:
            back = typed
            notice = self?.strings.errorMessage
          }
        default:
          return
        }
        guard let self else { return }
        if let back, model.conversation == conversation, self.composer.text.isEmpty {
          self.putBack(back, chatId: model.chatId)
        }
        if let notice { self.say(notice) }
        self.showButton()
      }
    }

    /// The queue's line above the composer, while anything is queued: the
    /// core's, or else a Hermes Desktop Gateway's (a chat has one or the
    /// other). The sheet follows the queue too.
    func showQueue() {
      let state = queue?.state
      let turns = hermesQueue?.turns ?? []
      queueSheet?.show()
      let drafts = !(state?.drafts.isEmpty ?? true)
      let shown = drafts || !turns.isEmpty
      if let state, drafts {
        queueRow.show(state, strings: strings)
        queueRow.waiting(queue?.isBusy("retry") ?? false)
      } else if shown {
        queueRow.show(hermes: turns, strings: strings)
      }
      guard queueRow.isHidden == shown else { return }
      let change = {
        self.queueRow.isHidden = !shown
        self.queueRow.alpha = shown ? 1 : 0
        self.view.layoutIfNeeded()
      }
      if UIAccessibility.isReduceMotionEnabled || view.window == nil {
        change()
      } else {
        UIView.animate(
          withDuration: 0.25, delay: 0, options: [.curveEaseInOut, .beginFromCurrentState], animations: change)
      }
      view.setNeedsLayout()
    }

    private func openQueue() {
      guard presentedViewController == nil else { return }
      let say: (String) -> Void = { [weak self] in self?.say($0) }
      let sheet: ChatQueueSheet
      if let queue, queue.state?.drafts.isEmpty == false {
        sheet = ChatQueueSheet(queue: queue, strings: strings, say: say)
      } else if let hermesQueue, !hermesQueue.turns.isEmpty, let model {
        let from = (chatId: model.chatId, conversation: model.conversation)
        sheet = ChatQueueSheet(hermes: hermesQueue, strings: strings, say: say) { [weak self] words in
          self?.giveBack(words, from: from) ?? false
        }
      } else {
        return
      }
      dress(sheet)
      // It is the chat's: it closes when another chat shows.
      chatOpened.add(sheet)
      queueSheet = sheet
      present(sheet, animated: true)
    }

    /// An edit's words the gateway did not use go back to the message box
    /// of the chat they came `from`, and only into an empty one.
    private func giveBack(_ words: String, from: (chatId: String?, conversation: Int)) -> Bool {
      guard let model, model.chatId == from.chatId, model.conversation == from.conversation,
        composer.text.isEmpty, editingQuestion == nil
      else { return false }
      putBack(words, chatId: model.chatId)
      return true
    }

    private func retryQueue() {
      guard let queue else { return }
      Task { [weak self] in
        let outcome = await queue.retry()
        guard outcome.isFailure, let self else { return }
        self.say(outcome.refusal?.words(self.strings) ?? self.strings.errorMessage)
      }
    }
  }
#endif
