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
      let page = try await client.call(
        Methods.EmbedsArtifact.self,
        ArtifactDocumentQuery(artifact: artifact, theme: dark ? "dark" : "light", locale: locale, saves: true))
      guard asked == moment.conversation else {
        _ = await send(ArtifactPageMessage(pageId: page.pageId, closed: true))
        return .ignored
      }
      return .page(page)
    } catch {
      guard asked == moment.conversation else { return .ignored }
      return .refused(ArtifactRefusal(error))
    }
  }

  /// A message of the open page, or about it. One the core does not take has
  /// nothing to say to the page.
  func send(_ message: ArtifactPageMessage) async -> ArtifactPageAnswer {
    guard let client else { return ArtifactPageAnswer() }
    return (try? await client.call(Methods.EmbedsArtifactMessage.self, message)) ?? ArtifactPageAnswer()
  }
}

/// How many changes of an artifact's page nothing is known of yet: what is to
/// be said where the page goes with its account.
struct UnsettledSaves {
  private var count = 0
  var isEmpty: Bool { count == 0 }

  mutating func sent(_ message: ArtifactPageMessage) {
    if message.payload != nil { count += 1 }
  }

  /// A change whose reply is the question is settled by the reply to the
  /// question's answer.
  mutating func answered(_ message: ArtifactPageMessage, _ answer: ArtifactPageAnswer) {
    guard !answer.closed, message.payload != nil && answer.ask == nil || message.allow != nil else { return }
    count -= 1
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
