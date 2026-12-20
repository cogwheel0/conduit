import ConduitProtocol
import Foundation

/// What an answer waiting in the offline outbox offers (`ChatMessageDto.queued`).
public enum QueuedAnswerAction: Equatable, Sendable {
  case retry
  case retryWithoutReasoningEffort
  case cancel

  /// In order: Retry, Retry Without Reasoning Effort when the core says the
  /// provider refused the effort, then Cancel. Only Cancel when the message
  /// it follows is gone: sent again, it would be refused again.
  public static func offered(_ queued: QueuedCompletionDto) -> [QueuedAnswerAction] {
    if queued.parentGone { return [.cancel] }
    return queued.reasoningEffortRejected ? [.retry, .retryWithoutReasoningEffort, .cancel] : [.retry, .cancel]
  }
}

/// Retry and Cancel on an answer waiting in the offline outbox, for the chat
/// the page shows (`turns.retryQueued`, `turns.removeQueued`). One call per
/// answer at a time; a reply once the page shows another chat or account
/// says nothing. The answer itself is read again on `chats.changed`.
@MainActor
public final class QueuedAnswerActions {
  public enum Outcome: Equatable, Sendable {
    case done
    /// Not sent, or answered for a chat or account the page no longer shows.
    case ignored
    /// Sent again without an effort, but the picker or the chat may still
    /// send one with later messages.
    case effortNotCleared
    case failed
    /// The server is set to Always use Tailscale, which isn't on.
    case refused(AlwaysRefusal)
  }

  private let client: ScreenHostClient
  /// The chat the page shows now, and its counter (`TranscriptModel`'s
  /// `chatId` and `conversation`).
  private let current: () -> (chatId: String?, conversation: Int)
  private let accounts: AccountChanges
  /// The answers with a call out, by message id.
  private var busy: Set<String> = []
  /// An answer's call went out or ended: whatever shows it now is drawn
  /// again, whichever view started the call.
  public var onBusy: ((String) -> Void)?

  public init(client: ScreenHostClient, current: @escaping () -> (chatId: String?, conversation: Int)) {
    self.client = client
    self.current = current
    accounts = AccountChanges(client)
  }

  public func isBusy(_ messageId: String) -> Bool { busy.contains(messageId) }

  public func run(_ action: QueuedAnswerAction, _ messageId: String) async -> Outcome {
    let shown = current()
    guard let chatId = shown.chatId, !busy.contains(messageId) else { return .ignored }
    let account = accounts.count
    busy.insert(messageId)
    onBusy?(messageId)
    defer {
      busy.remove(messageId)
      onBusy?(messageId)
    }
    let ref = QueuedTurnRef(
      chatId: chatId, messageId: messageId, withoutReasoningEffort: action == .retryWithoutReasoningEffort)
    let outcome: Outcome
    do {
      if action == .cancel {
        _ = try await client.call(Methods.TurnsRemoveQueued.self, ref)
        outcome = .done
      } else {
        outcome = try await client.call(Methods.TurnsRetryQueued.self, ref).effortCleared ? .done : .effortNotCleared
      }
    } catch {
      // Not waiting any more (it went, or was removed elsewhere), or signed
      // out: nothing to say.
      let code = (error as? RpcError)?.code
      outcome =
        code == .sessionExpired || code == .notFound ? .ignored : AlwaysRefusal(error).map { .refused($0) } ?? .failed
    }
    let now = current()
    guard now.chatId == chatId, now.conversation == shown.conversation, accounts.count == account else {
      return .ignored
    }
    return outcome
  }
}

#if os(iOS)
  import ConduitStrings
  import UIKit

  /// An answer waiting in the offline outbox, in the answer's place: a
  /// symbol and a title, a footnote line, then plain buttons. No card: the
  /// page's look is T3 Code's.
  final class QueuedAnswerView: UIStackView {
    private let symbol = UIImageView()
    private let title = PageItemCell.label(.subheadline, .label)
    private let message = PageItemCell.label(.footnote, .secondaryLabel)
    private let buttons = UIStackView()
    /// What the buttons offer now, and what a tap does: set on each show, so
    /// a reused view acts for the answer it shows.
    private var offered: [QueuedAnswerAction] = []
    private var act: ((QueuedAnswerAction) -> Void)?

    override init(frame: CGRect) {
      super.init(frame: frame)
      axis = .vertical
      alignment = .leading
      spacing = 2
      symbol.preferredSymbolConfiguration = UIImage.SymbolConfiguration(textStyle: .subheadline)
      symbol.setContentHuggingPriority(.required, for: .horizontal)
      let heading = UIStackView(arrangedSubviews: [symbol, title])
      heading.spacing = 6
      heading.alignment = .firstBaseline
      heading.isAccessibilityElement = true
      heading.accessibilityTraits = .header
      buttons.axis = .horizontal
      buttons.spacing = 4
      for view in [heading, message, buttons] { addArrangedSubview(view) }
      setCustomSpacing(2, after: message)
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError("init(coder:) is not used") }

    /// `busy`: a call for this answer is out, so its buttons wait.
    func show(
      _ queued: QueuedCompletionDto, busy: Bool, strings: ConduitStrings,
      act: @escaping (QueuedAnswerAction) -> Void
    ) {
      let failed = queued.failed || queued.parentGone
      symbol.image = UIImage(
        systemName: failed ? "exclamationmark.triangle" : queued.offline ? "wifi.slash" : "clock")
      symbol.tintColor = failed ? .systemRed : .secondaryLabel
      let words = TranscriptWords(strings).queued(queued)
      // A derived bold font does not follow the text size by itself: made
      // again on each show, as the page redraws every row when it changes.
      title.font = .preferredFont(forTextStyle: .subheadline).withTraits(.traitBold)
      title.text = words.title
      message.text = words.line
      message.isHidden = words.line == nil
      (symbol.superview as? UIStackView)?.accessibilityLabel = title.text
      self.act = act
      // The buttons wrap under each other at the largest text sizes.
      buttons.axis = traitCollection.preferredContentSizeCategory.isAccessibilityCategory ? .vertical : .horizontal
      buttons.alignment = .leading
      // Drawn again when a call goes out or ends, often from a tap on one of
      // these buttons: the same buttons stay, and only wait or come back. A
      // new language or text size redraws them too: their titles are set
      // again, which also makes their font again.
      let now = QueuedAnswerAction.offered(queued)
      if now == offered {
        for (action, view) in zip(now, buttons.arrangedSubviews) {
          guard let button = view as? UIButton else { continue }
          button.configuration?.title = Self.title(action, strings)
          button.isEnabled = !busy
        }
        return
      }
      offered = now
      for view in buttons.arrangedSubviews { view.removeFromSuperview() }
      for action in now {
        var configuration = UIButton.Configuration.plain()
        configuration.title = Self.title(action, strings)
        configuration.contentInsets = NSDirectionalEdgeInsets(top: 10, leading: 0, bottom: 10, trailing: 12)
        configuration.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer {
          var attributes = $0
          attributes.font = .preferredFont(forTextStyle: .subheadline)
          return attributes
        }
        let button = UIButton(configuration: configuration)
        button.isEnabled = !busy
        button.addAction(UIAction { [weak self] _ in self?.act?(action) }, for: .primaryActionTriggered)
        buttons.addArrangedSubview(button)
      }
    }

    static func title(_ action: QueuedAnswerAction, _ strings: ConduitStrings) -> String {
      switch action {
      case .retry: strings.retry
      case .retryWithoutReasoningEffort: strings.retryWithoutReasoningEffort
      case .cancel: strings.cancel
      }
    }
  }

  extension UIFont {
    fileprivate func withTraits(_ traits: UIFontDescriptor.SymbolicTraits) -> UIFont {
      fontDescriptor.withSymbolicTraits(traits).map { UIFont(descriptor: $0, size: 0) } ?? self
    }
  }
#endif
