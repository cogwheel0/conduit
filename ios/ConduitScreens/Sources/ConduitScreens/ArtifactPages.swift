import ConduitProtocol
import Foundation

/// What the embed sheet shows.
enum SheetEmbed: Equatable, Sendable {
  /// An HTML or web page embed, an answer's or a tool call's.
  case embed(EmbedDto, tool: Bool)
  /// A page the model made and the server keeps.
  case artifact(MadeArtifactDto)

  /// The web address the embed is of.
  var address: String? {
    guard case .embed(let embed, _) = self, embed.kind == .url else { return nil }
    return embed.source ?? ""
  }
}

/// Why an artifact did not open (`args.reason`), and where it can be opened
/// instead.
struct ArtifactRefusal: Equatable, Sendable {
  enum Reason: String, Sendable {
    case offline, signedOut, notAllowed, gone, tooLarge, failed
  }

  var reason: Reason
  var webAddress: String?

  init(reason: Reason, webAddress: String? = nil) {
    self.reason = reason
    self.webAddress = webAddress
  }

  init(_ error: Error) {
    let args = (error as? RpcError)?.args ?? [:]
    self.init(reason: args["reason"].flatMap(Reason.init) ?? .failed, webAddress: args["webAddress"])
  }

  /// Whether asking again can end differently.
  var canRetry: Bool { [.offline, .signedOut, .failed].contains(reason) }
}

/// An artifact's page, from the core (`embeds.artifact`): asked for at each tap
/// and shown only for the chat it was asked for. The core gives it to the account
/// that asked alone, and says when that is gone (`ArtifactPageAnswer.closed`).
extension EmbedDocuments {
  enum ArtifactOutcome: Equatable, Sendable {
    case page(ArtifactDocument)
    case refused(ArtifactRefusal)
    case ignored
  }

  func artifact(_ artifact: MadeArtifactDto, dark: Bool, locale: String) async -> ArtifactOutcome {
    guard let client else { return .refused(ArtifactRefusal(reason: .failed)) }
    let asked = moment.conversation
    do {
      // In a task of its own: cancelled, the call would drop a page that comes
      // later, and nobody could give that back.
      let page = try await Task {
        try await client.call(
          Methods.EmbedsArtifact.self,
          ArtifactDocumentQuery(artifact: artifact, theme: dark ? "dark" : "light", locale: locale, saves: true))
      }.value
      guard asked == moment.conversation, !Task.isCancelled else {
        await giveBack(page).value
        return .ignored
      }
      return .page(page)
    } catch {
      guard asked == moment.conversation else { return .ignored }
      return .refused(ArtifactRefusal(error))
    }
  }

  /// Tells the core that `page` is not needed any more, also from a task that
  /// was cancelled, whose own calls don't go out.
  @discardableResult
  func giveBack(_ page: ArtifactDocument) -> Task<Void, Never> {
    Task { _ = await send(ArtifactPageMessage(pageId: page.pageId, closed: true)) }
  }

  /// A message of the open page, or about it. Nil where the call failed: what
  /// became of the message is not known then.
  func send(_ message: ArtifactPageMessage) async -> ArtifactPageAnswer? {
    try? await client?.call(Methods.EmbedsArtifactMessage.self, message)
  }
}

/// How many changes of an artifact's page nothing is known of yet: what is to
/// be said where the page goes with its account.
struct UnsettledSaves {
  private var count = 0
  /// The change the question is about.
  private var asked: String?
  var isEmpty: Bool { count == 0 }

  mutating func sent(_ message: ArtifactPageMessage) {
    if message.payload != nil { count += 1 }
  }

  /// A change whose reply is the question is settled by the reply to the
  /// question's answer.
  mutating func answered(_ message: ArtifactPageMessage, _ answer: ArtifactPageAnswer) {
    if answer.ask != nil { asked = message.payload }
    guard !answer.closed, message.payload != nil && answer.ask == nil || message.allow != nil else { return }
    count -= 1
  }

  /// The call with `message` failed. A change stays unsettled, and the page
  /// hears what the core says of one it doesn't know of either
  /// (`ArtifactSaving._notKnown`): it keeps the value, with `words` under it.
  func failed(_ message: ArtifactPageMessage, words: String) -> ArtifactPageAnswer {
    let change = message.payload ?? (message.allow == nil ? nil : asked)
    guard let read = change.flatMap({ try? JSONSerialization.jsonObject(with: Data($0.utf8)) }) as? [String: Any],
      let id = read["id"]
    else { return ArtifactPageAnswer() }
    let told: [[String: Any]] = [
      ["type": "result", "id": id, "error": words, "kept": true], ["type": "saving", "note": words],
    ]
    return ArtifactPageAnswer(
      deliver: told.compactMap { try? JSONSerialization.data(withJSONObject: $0, options: .sortedKeys) }
        .map { String(decoding: $0, as: UTF8.self) })
  }
}

extension ArtifactPageAnswer {
  /// Hands `deliver` to the page's `conduitDeliver`, by `run`, which runs a
  /// script there. In one script: another answer's messages must not come
  /// between, or a value that was refused could stay on the page.
  @MainActor
  func handOver(run: (String) async -> Void) async {
    let calls = deliver.compactMap { message in
      (try? JSONEncoder().encode(message)).map { "conduitDeliver(\(String(decoding: $0, as: UTF8.self)));" }
    }
    if !calls.isEmpty { await run((calls + ["null"]).joined(separator: "\n")) }
  }
}
