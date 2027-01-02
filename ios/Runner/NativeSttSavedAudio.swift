import AVFoundation

/// The recording of one input.
protocol NativeSttSavedInput: AnyObject {
  func append(_ source: AVAudioPCMBuffer)

  /// All of it is out once this returns.
  func close()
}

/// A dictation's recording over the inputs that it went through. The time between two of
/// them is missing in it, as it is in the text.
final class NativeSttSavedAudio {
  private let makeInput: (AVAudioFormat) throws -> NativeSttSavedInput
  private let onWait: () -> Void

  /// Signalled as an input has been closed.
  private let condition = NSCondition()
  private var input: NativeSttSavedInput?
  private var closing = 0
  private var closed = false

  /// [onWait] hears that somebody begins to wait for an input closed elsewhere, for tests.
  init(
    makeInput: @escaping (AVAudioFormat) throws -> NativeSttSavedInput,
    onWait: @escaping () -> Void = {}
  ) {
    self.makeInput = makeInput
    self.onWait = onWait
  }

  /// Null once it is closed.
  func beginInput(_ format: AVAudioFormat) throws -> NativeSttSavedInput? {
    let next = try makeInput(format)
    condition.lock()
    defer { condition.unlock() }
    guard !closed else { return nil }
    input = next
    return next
  }

  /// All of the inputs before is out once this returns, also of one that is being closed
  /// elsewhere: what ends the listen must not go out before it.
  func endInput() {
    condition.lock()
    let last = input
    input = nil
    if last != nil { closing += 1 }
    condition.unlock()
    last?.close()
    condition.lock()
    if last != nil {
      closing -= 1
      condition.broadcast()
    }
    if closing > 0 { onWait() }
    while closing > 0 { condition.wait() }
    condition.unlock()
  }

  func close() {
    condition.lock()
    closed = true
    condition.unlock()
    endInput()
  }
}
