import ConduitProtocol
import ConduitStrings

/// Why a chat's backend took no turn (the core's `ChatBackendNotReady`), as
/// the args of a refused turn (`RpcError.args`) and of a refused queue
/// (`QueueState.refusalArgs`) name it, and the app's words for it
/// (`chatBackendNotReadyMessage`).
public enum BackendRefusal: String, CaseIterable, Sendable {
  case openWebUiSignedOut
  case libreChatSignedOut
  case hermesAwaitsSignIn
  case hermesNotConfigured
  case hermesTurnedOff
  case directChatOtherModel
  /// The model is another service's than the chat's.
  case modelCannotAnswer
  /// The chat's models could not be read: trying again may do.
  case modelsUnread
  /// The chat's model is gone: the core's `modelUnavailable`. The args name the
  /// `model` and no reason; the reason of that name is a comparison's
  /// (`ComparisonRefusal`), so this case is not called by it.
  case modelGone

  public init?(args: [String: String]) {
    if let reason = args["reason"] {
      self.init(rawValue: reason)
    } else if args["model"] != nil {
      self = .modelGone
    } else {
      return nil
    }
  }

  public func words(_ strings: ConduitStrings) -> String {
    switch self {
    case .openWebUiSignedOut: strings.chatBackendSignInRequired(backend: "Open WebUI")
    case .libreChatSignedOut: strings.chatBackendSignInRequired(backend: strings.libreChatTitle)
    case .hermesAwaitsSignIn: strings.chatBackendSignInRequired(backend: "Hermes")
    case .hermesNotConfigured: strings.chatBackendHermesNotSetUp
    case .hermesTurnedOff: strings.chatBackendHermesTurnedOff
    case .directChatOtherModel: strings.chatStaysOnDeviceNeedsDirectModel
    case .modelCannotAnswer: strings.chatModelCannotAnswer
    case .modelsUnread: strings.unableToLoadModels
    case .modelGone: strings.chatBackendModelUnavailable
    }
  }

  /// Flutter's page can do more about it than the native one: it signs in.
  /// Another model is picked, and a send tried again, on both.
  var opensStandardPage: Bool {
    switch self {
    case .openWebUiSignedOut, .libreChatSignedOut, .hermesAwaitsSignIn, .hermesNotConfigured, .hermesTurnedOff: true
    case .directChatOtherModel, .modelCannotAnswer, .modelsUnread, .modelGone: false
    }
  }
}
