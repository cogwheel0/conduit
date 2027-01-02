import Flutter
import Speech

/// The bridge's answer to a start or to whether one can be made.
enum NativeSttAvailability {
  static func available(_ engine: String) -> [String: Any] {
    ["available": true, "engine": engine]
  }

  static func unavailable(_ reason: String, code: String? = nil) -> [String: Any] {
    var answer: [String: Any] = ["available": false, "reason": reason]
    answer["code"] = code
    return answer
  }
}

/// iOS has a recognizer for the language and cannot offer it at the moment.
struct NativeSttRecognizerUnavailable: LocalizedError {
  /// What the core knows this refusal by.
  let code = "IOS_SPEECH_UNAVAILABLE"
  var errorDescription: String? { "SFSpeechRecognizer is unavailable" }
}

/// The recognizer of this iPhone, or the microphone under it, does not work.
enum NativeSttRecognitionFailed {
  /// What the core knows this by.
  static let code = "IOS_SPEECH_FAILED"

  /// Speech recognition is not allowed (2, 8), or the microphone (5, 7).
  private static let refusals: Set<Int> = [2, 5, 7, 8]

  /// The code of a start that failed with [error]: none where a permission is missing.
  static func code(of error: Error) -> String? {
    if let error = error as? NativeSttRecognizerUnavailable { return error.code }
    let error = error as NSError
    return error.domain == "NativeSttBridge" && refusals.contains(error.code) ? nil : code
  }
}

/// [error]'s words, and what to look it up by: iOS's own say little.
func nativeSttDescription(of error: Error) -> String {
  let known = error as NSError
  return "\(known.domain) \(known.code): \(known.localizedDescription)"
}

/// A saved recording turned into text on this iPhone, for the native STT
/// channel: whether that can run here, the transcription, and its cancel.
///
/// Only SpeechAnalyzer runs it (iOS 26 and later), with no `SFSpeechRecognizer`
/// and so no server mode: a recording's audio never leaves the phone. The
/// first use of a language may download Apple's language asset, which
/// carries no audio.
final class NativeSttRecordingTranscription {
  private var task: Task<Void, Never>?
  private var id: String?

  /// Answers `method` when it is one of these; false otherwise.
  func handle(
    _ method: String,
    arguments: [String: Any]?,
    localeId: String?,
    result: @escaping FlutterResult
  ) -> Bool {
    switch method {
    case "recordingTranscriptionAvailability":
      Task { @MainActor in result(await Self.availability(localeId: localeId)) }
    case "transcribeRecording":
      transcribe(arguments: arguments, localeId: localeId, result: result)
    case "cancelRecordingTranscription":
      if let requestId = arguments?["requestId"] as? String, id == requestId {
        task?.cancel()
      }
      result(nil)
    default:
      return false
    }
    return true
  }

  /// `available`, or the reason it is not, as the protocol names it
  /// (`LocalTranscriptionUnavailable`). Asks nothing of the person: a
  /// permission not yet asked for is asked when a transcription starts.
  static func availability(localeId: String?) async -> [String: Any] {
    guard #available(iOS 26.0, *) else { return unavailable("needsNewerSystem") }
    guard await NativeSttSpeechAnalyzer.isAvailable(localeId: localeId) else {
      return unavailable("languageNotSupported")
    }
    switch SFSpeechRecognizer.authorizationStatus() {
    case .denied, .restricted:
      return unavailable("permissionDenied")
    default:
      return ["available": true]
    }
  }

  private static func unavailable(_ reason: String) -> [String: Any] {
    ["available": false, "reason": reason]
  }

  private func transcribe(arguments: [String: Any]?, localeId: String?, result: @escaping FlutterResult) {
    guard let pcm = arguments?["pcm"] as? FlutterStandardTypedData,
          let requestId = arguments?["requestId"] as? String, UUID(uuidString: requestId) != nil,
          !pcm.data.isEmpty, pcm.data.count.isMultiple(of: 2),
          pcm.data.count <= 16000 * 2 * 600 else {
      result(FlutterError(code: "INVALID_AUDIO", message: "Invalid recording audio", details: nil))
      return
    }
    guard id == nil else {
      result(FlutterError(code: "BUSY", message: "A transcription is already in progress", details: nil))
      return
    }
    id = requestId
    task = Task { @MainActor [weak self] in
      defer {
        if self?.id == requestId {
          self?.id = nil
          self?.task = nil
        }
      }
      do {
        guard #available(iOS 26.0, *) else {
          throw NSError(domain: "NativeSttBridge", code: 13, userInfo: [NSLocalizedDescriptionKey: "On-device recording transcription requires iOS 26 or later"])
        }
        let text = try await NativeSttSpeechAnalyzer.transcribeRecording(pcm.data, localeId: localeId)
        try Task.checkCancellation()
        result(text)
      } catch {
        result(FlutterError(code: "TRANSCRIPTION_FAILED", message: error.localizedDescription, details: nil))
      }
    }
  }
}
