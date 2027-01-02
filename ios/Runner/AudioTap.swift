import AVFoundation

extension AVAudioNode {
  /// Taps the node's first output. Throws from iOS 27 on where no tap can be installed.
  /// Before that, `installTap` raises an exception then, which Swift can't catch and which
  /// ends the app.
  func tap(
    format: AVAudioFormat?,
    onBuffer: @escaping AVAudioNodeTapBlock
  ) throws {
    // Xcode 26 doesn't have the call that throws.
    #if compiler(>=6.4)
      if #available(iOS 27.0, macOS 27.0, *) {
        // Swift gets it under this name only: `try installTap` means the one below.
        return try __installTap(
          onBus: 0, bufferSize: 1024, format: format, error: (), block: onBuffer)
      }
    #endif
    installTap(onBus: 0, bufferSize: 1024, format: format, block: onBuffer)
  }
}
