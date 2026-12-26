import ConduitProtocol
import ConduitStrings

/// What to ask before a turn takes everything said in a temporary chat to the
/// account's server, which has not been sent it: the args of a refused turn
/// (`SendTurn.earlierMessages`), and of a queue refused for it.
public struct EarlierMessages: Equatable, Sendable {
  /// What a yes sends along.
  public var agreement: String
  public var server: String
  public var model: String
  /// Whether documents are in the chat: their text stays on the device.
  public var documents: Bool
  /// Every chat of the account is temporary: it goes without saying.
  public var onlyTemporary: Bool

  public init?(args: [String: String]) {
    guard args["reason"] == "earlierMessagesNotSent", let agreement = args["agreement"] else { return nil }
    self.agreement = agreement
    let name = args["server"] ?? ""
    server = args["serverHost"].map { "\(name) (\($0))" } ?? name
    model = args["model"] ?? ""
    documents = args["documents"] != nil
    onlyTemporary = args["onlyTemporary"] != nil
  }

  public func title(_ strings: ConduitStrings) -> String { strings.earlierMessagesTitle(server: server) }

  /// Which model the turn is on, and that the chat's messages go to its server:
  /// also why a queue waits.
  public func goesTo(_ strings: ConduitStrings) -> String {
    strings.earlierMessagesMessage(model: model, server: server)
  }

  public func message(_ strings: ConduitStrings) -> String {
    var sentences = [goesTo(strings)]
    if !onlyTemporary { sentences.append(strings.earlierMessagesStaysTemporary) }
    if documents { sentences.append(strings.earlierMessagesDocuments) }
    return sentences.joined(separator: " ")
  }
}

#if canImport(UIKit)
  import UIKit

  extension ChatPageContentController {
    /// Asks whether what was said before may go to the account's server; a yes
    /// runs `send` with the agreement. A no changes nothing: the words are
    /// where they were.
    func askEarlier(_ earlier: EarlierMessages, _ send: @escaping (String) -> Void) {
      let alert = UIAlertController(
        title: earlier.title(strings), message: earlier.message(strings), preferredStyle: .alert)
      alert.addAction(UIAlertAction(title: strings.cancel, style: .cancel))
      let yes = UIAlertAction(title: strings.send, style: .default) { _ in send(earlier.agreement) }
      alert.addAction(yes)
      alert.preferredAction = yes
      chatOpened.add(alert)
      presentOnTop(alert)
    }

    /// A send refused for what has to be asked first, or a comparison the core
    /// refused: said while its chat shows. A yes sends `words` again.
    func sendRefused(_ reason: NotSent, _ words: String, typed: String?, _ conversation: Int) {
      if model?.rows.last?.notSent == nil { transcript?.unpinSent() }
      guard case .earlierMessages(let earlier) = reason else { return compareRefused(reason, conversation) }
      askEarlier(earlier) { [weak self] in self?.send(words, typed: typed, agreed: $0) }
    }

    /// Lets the waiting messages go: Send, or Try Again after a refusal. With
    /// `draftId`, Stop & Send of that one goes on.
    func retryQueue(agreed: String? = nil, draftId: String? = nil) {
      guard let queue else { return }
      Task { [weak self] in
        let outcome = await queue.retry(agreed: agreed, draftId: draftId)
        guard let self else { return }
        if case .ask(let earlier) = outcome {
          self.askEarlier(earlier) { [weak self] in self?.retryQueue(agreed: $0, draftId: draftId) }
        } else if outcome.isFailure || outcome == .conflict {
          self.say(
            outcome == .cannotGoOn
              ? self.strings.temporaryChatCannotGoOn
              : outcome.refusal?.words(self.strings) ?? self.strings.errorMessage)
        }
      }
    }
  }
#endif
