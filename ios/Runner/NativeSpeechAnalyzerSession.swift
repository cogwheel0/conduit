import AVFoundation
import Speech

/// SpeechAnalyzer's saved-recording transcription, for
/// `NativeSttRecordingTranscription`.
@available(iOS 26.0, *)
enum NativeSttSpeechAnalyzer {
  static func isAvailable(localeId: String?) async -> Bool {
    await SpeechAnalyzerSttSession.isAvailable(localeId: localeId)
  }

  static func transcribeRecording(_ pcm: Foundation.Data, localeId: String?) async throws -> String {
    try await SpeechAnalyzerSttSession.transcribeRecording(pcm, localeId: localeId)
  }
}

@available(iOS 26.0, *)
final class SpeechAnalyzerSttSession: NativeSttRecognizerSession {
  struct Preparation {
    let transcriber: DictationTranscriber
    let analyzer: SpeechAnalyzer
  }

  private let localeId: String?
  private let preserveAudioSession: Bool
  private let emitPartialResults: Bool
  private let accumulateResults: Bool
  private let emitAudio: Bool
  private var audioCapture: NativeDictationAudioEmitter?
  private let emit: ([String: Any]) -> Void
  private let isCurrent: () -> Bool
  private let onFinished: (SpeechAnalyzerSttSession) -> Void
  private let audioEngine = AVAudioEngine()
  private var analyzer: SpeechAnalyzer?
  private var inputContinuation: AsyncStream<AnalyzerInput>.Continuation?
  private var resultTask: Task<Void, Never>?
  private var analyzerTask: Task<Void, Never>?
  private let audioLifecycleLock = NSLock()
  private var stopped = false
  private var acceptsAudioConversions = false
  private var tapInstalled = false
  private let audioConversionQueue = DispatchQueue(
    label: "app.cogwheel.conduit.speech-analyzer-audio",
    qos: .userInteractive
  )
  private let audioConversionQueueKey = DispatchSpecificKey<UInt8>()
  private let engineMutationGate = NativeSttResourceMutationGate()
  let startupCompletion = NativeSttShutdownCompletion()
  let callAudioReady = NativeSttShutdownCompletion()
  private let shutdownCompletion = NativeSttShutdownCompletion()
  private let finishNotificationLock = NSLock()
  private var didNotifyFinished = false

  init(
    localeId: String?,
    preserveAudioSession: Bool,
    emitPartialResults: Bool,
    accumulateResults: Bool,
    emitAudio: Bool,
    emit: @escaping ([String: Any]) -> Void,
    isCurrent: @escaping () -> Bool,
    onFinished: @escaping (SpeechAnalyzerSttSession) -> Void
  ) async throws {
    self.localeId = localeId
    self.preserveAudioSession = preserveAudioSession
    self.emitPartialResults = emitPartialResults
    self.accumulateResults = accumulateResults
    self.emitAudio = emitAudio
    self.emit = emit
    self.isCurrent = isCurrent
    self.onFinished = onFinished
    audioConversionQueue.setSpecific(
      key: audioConversionQueueKey,
      value: 1
    )
  }

  deinit {
    cleanupForDeinit()
  }

  static func isAvailable(localeId: String?) async -> Bool {
    guard let supportedLocale = await supportedLocale(localeId: localeId) else {
      return false
    }
    let transcriber = makeTranscriber(locale: supportedLocale)
    return await AssetInventory.status(forModules: [transcriber]) != .unsupported
  }

  func prepare() async throws -> Preparation {
    let requestedLocale = try await Self.requiredSupportedLocale(localeId: localeId)
    try checkActive()
    let transcriber = Self.makeTranscriber(locale: requestedLocale)
    let modules: [any SpeechModule] = [transcriber]

    if let installationRequest = try await AssetInventory.assetInstallationRequest(
      supporting: modules
    ) {
      emit(["type": "status", "message": "downloading", "engine": "speechAnalyzer"])
      try await installationRequest.downloadAndInstall()
      try checkActive()
    }

    let analyzer = SpeechAnalyzer(
      modules: modules,
      options: SpeechAnalyzer.Options(priority: .userInitiated, modelRetention: .whileInUse)
    )
    try withActiveResourceMutation {
      self.analyzer = analyzer
    }

    guard await Self.requestSpeechAuthorization() else {
      throw NSError(
        domain: "NativeSttBridge",
        code: 8,
        userInfo: [NSLocalizedDescriptionKey: "Speech recognition permission was not granted"]
      )
    }
    try checkActive()
    try await Self.requestMicrophonePermission()
    try checkActive()
    return Preparation(transcriber: transcriber, analyzer: analyzer)
  }

  func startCapture(_ preparation: Preparation) async throws {
    let transcriber = preparation.transcriber
    let analyzer = preparation.analyzer
    let modules: [any SpeechModule] = [transcriber]

    // Hold engine mutation admission before the first input-node access. Voice
    // processing and format discovery can mutate AVAudioEngine internally;
    // stop() must not remove taps or stop the engine concurrently with them.
    guard engineMutationGate.begin() else {
      throw CancellationError()
    }
    defer { engineMutationGate.end() }
    try withActiveResourceMutation {
      try configureAudioSession()
    }
    let inputNode = audioEngine.inputNode
    Self.enableVoiceProcessingIfAvailable(inputNode, preserveAudioSession: preserveAudioSession)
    let inputFormat = inputNode.outputFormat(forBus: 0)
    try Self.validateInputFormat(inputFormat)
    audioCapture?.close()
    let capture = emitAudio ? try NativeDictationAudioEmitter(format: inputFormat, emit: emit) : nil
    audioCapture = capture
    // The tap below requests 1024 frames, but iOS treats that as a hint and
    // can deliver 4096+ frame buffers (especially with voice processing).
    // Size the pool so those still take the preallocated fast path; anything
    // larger falls back to a one-off copy inside the pool.
    guard let tapBufferPool = NativeSttPCMBufferPool(
      format: inputFormat,
      frameCapacity: 4096,
      count: 4
    ) else {
      throw NSError(
        domain: "NativeSttBridge",
        code: 11,
        userInfo: [NSLocalizedDescriptionKey: "Unable to allocate microphone buffers"]
      )
    }
    let analyzerFormat = try await Self.analyzerFormat(
      compatibleWith: modules,
      naturalFormat: inputFormat
    )
    let converter = try Self.makeConverter(from: inputFormat, to: analyzerFormat)
    try await analyzer.prepareToAnalyze(in: analyzerFormat)
    try checkActive()

    let inputStream = AsyncStream<AnalyzerInput>(
      bufferingPolicy: .bufferingNewest(4)
    ) { continuation in
      self.syncOnAudioConversionQueue {
        self.inputContinuation = continuation
      }
    }

    if isStopped {
      await finishAudioInputAfterDraining()
      throw CancellationError()
    }

    var committedText = ""
    let pendingResultTask = Task { [weak self] in
      guard let self else { return }
      do {
        for try await result in transcriber.results {
          guard !self.isStopped, self.isCurrent() else { return }
          let text = String(result.text.characters)
          if result.isFinal {
            let emittedText: String
            if self.accumulateResults {
              committedText = NativeSttText.merge(committedText, text)
              emittedText = committedText
            } else {
              emittedText = text.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            self.emitResult(emittedText, isFinal: true)
          } else if self.emitPartialResults {
            let emittedText = self.accumulateResults
              ? NativeSttText.merge(committedText, text)
              : text.trimmingCharacters(in: .whitespacesAndNewlines)
            self.emitResult(emittedText, isFinal: false)
          }
        }
        self.finishIfActive { self.emitDone() }
      } catch is CancellationError {
        self.finishIfActive { self.emitDone() }
      } catch {
        self.finishIfActive {
          self.emitError(
            code: "SPEECH_ANALYZER_ERROR",
            message: error.localizedDescription
          )
          self.emitDone()
        }
      }
    }

    let pendingAnalyzerTask = Task { [weak self] in
      guard let self else { return }
      do {
        try await analyzer.start(inputSequence: inputStream)
        // `start(inputSequence:)` returns once SpeechAnalyzer has accepted the
        // sequence; it is not a terminal recognition signal. The transcriber
        // results task owns natural completion and emits the single `done`
        // event. Retiring here would tear down a successfully started session
        // before its first result arrives.
      } catch is CancellationError {
        self.finishIfActive { self.emitDone() }
      } catch {
        self.finishIfActive {
          self.emitError(
            code: "SPEECH_ANALYZER_ERROR",
            message: error.localizedDescription
          )
          self.emitDone()
        }
      }
    }

    do {
      try withActiveResourceMutation {
        resultTask = pendingResultTask
        analyzerTask = pendingAnalyzerTask
      }
    } catch {
      pendingAnalyzerTask.cancel()
      pendingResultTask.cancel()
      await finishAudioInputAfterDraining()
      throw error
    }

    let didInstallTap = installAudioTapIfActive {
      inputNode.installTap(onBus: 0, bufferSize: 1024, format: inputFormat) { [weak self] buffer, _ in
        capture?.append(buffer)
        guard let self,
              let inputLease = tapBufferPool.copyFromTap(buffer) else { return }
        // AVAudioEngine owns the tap buffer. The render callback normally only
        // performs a bounded copy into one of four preallocated buffers plus a
        // non-blocking queue admission; buffers larger than a pool slot take a
        // one-off allocation rather than being dropped. Conversion and any
        // other durable allocation happen on the serial worker.
        let didEnqueue = self.enqueueAudioConversionIfActive { [weak self] in
          defer { inputLease.release() }
          guard let self else { return }
          guard self.isAcceptingAudioConversions, self.isCurrent() else { return }
          let analyzerBuffer: AVAudioPCMBuffer
          if let converter {
            guard let converted = Self.convert(
              buffer: inputLease.buffer,
              to: analyzerFormat,
              using: converter
            ) else { return }
            analyzerBuffer = converted
          } else {
            // AnalyzerInput retains its AVAudioPCMBuffer. Make the durable
            // buffer on this worker before returning the pool slot.
            guard let copied = copyNativeSttPCMBuffer(inputLease.buffer) else {
              return
            }
            analyzerBuffer = copied
          }
          guard self.isAcceptingAudioConversions else { return }
          self.inputContinuation?.yield(AnalyzerInput(buffer: analyzerBuffer))
        }
        if !didEnqueue {
          inputLease.release()
        }
      }
    }
    guard didInstallTap else {
      await finishAudioInputAfterDraining()
      analyzerTask?.cancel()
      resultTask?.cancel()
      throw CancellationError()
    }

    try checkActive()
    audioEngine.prepare()
    try audioEngine.start()
    try checkActive()
    if !isStopped {
      emit(["type": "status", "message": "listening", "engine": "speechAnalyzer"])
    }
  }

  func stop() async {
    let stopState = beginStopping()
    guard stopState.shouldStop else {
      await shutdownCompletion.wait()
      return
    }
    await engineMutationGate.waitUntilDrained()
    await tearDownResources(hadTap: stopState.hadTap, finalPass: false)
    // Permission, asset, and analyzer APIs are not synchronously cancellable.
    // Wait until their startup continuation exits, then make a second pass so
    // anything created after the first stop pass cannot survive stop().
    await startupCompletion.wait()
    await tearDownResources(
      hadTap: takeInstalledTapForCleanup(),
      finalPass: true
    )
    shutdownCompletion.complete()
  }

  private func tearDownResources(hadTap: Bool, finalPass: Bool) async {
    if hadTap {
      audioEngine.inputNode.removeTap(onBus: 0)
    }
    audioEngine.stop()
    audioCapture?.close()
    // beginStopping() closes admission under the same lock used when a tap
    // callback enqueues conversion work. The queue barrier therefore runs
    // after every accepted conversion and no later callback can enqueue
    // behind it. Finish the AsyncStream only after that barrier drains.
    await finishAudioInputAfterDraining()
    analyzerTask?.cancel()
    resultTask?.cancel()
    let analyzerToCancel = analyzer
    await analyzerToCancel?.cancelAndFinishNow()
    // Keep the analyzer reachable through the first pass. Startup may still
    // resume an async prepare call with its local reference; the final pass
    // cancels that same object again after startup has definitely exited.
    if finalPass {
      analyzer = nil
    }
    if !preserveAudioSession {
      try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
  }

  private func cleanupForDeinit() {
    engineMutationGate.close()
    let stopState = beginStopping()
    if stopState.hadTap {
      audioEngine.inputNode.removeTap(onBus: 0)
    }
    audioEngine.stop()
    audioCapture?.close()
    syncOnAudioConversionQueue {
      inputContinuation?.finish()
      inputContinuation = nil
    }
    analyzerTask?.cancel()
    resultTask?.cancel()
    startupCompletion.complete()
    shutdownCompletion.complete()
  }

  private func checkActive() throws {
    if isStopped || !isCurrent() || Task.isCancelled {
      throw CancellationError()
    }
  }

  private var isStopped: Bool {
    audioLifecycleLock.lock()
    let value = stopped
    audioLifecycleLock.unlock()
    return value
  }

  private var isAcceptingAudioConversions: Bool {
    audioLifecycleLock.lock()
    let value = acceptsAudioConversions && !stopped
    audioLifecycleLock.unlock()
    return value
  }

  private func installAudioTapIfActive(_ install: () -> Void) -> Bool {
    audioLifecycleLock.lock()
    defer { audioLifecycleLock.unlock() }
    guard !stopped else { return false }
    install()
    tapInstalled = true
    acceptsAudioConversions = true
    return true
  }

  private func enqueueAudioConversionIfActive(
    _ conversion: @escaping () -> Void
  ) -> Bool {
    // Never block AVAudioEngine's real-time callback behind teardown.
    guard audioLifecycleLock.try() else { return false }
    defer { audioLifecycleLock.unlock() }
    guard acceptsAudioConversions, !stopped else { return false }
    // Enqueue while holding the lifecycle lock. beginStopping() acquires the
    // same lock before it closes admission, so its later queue barrier cannot
    // overtake any conversion that was already accepted here.
    audioConversionQueue.async(execute: conversion)
    return true
  }

  private func beginStopping() -> (shouldStop: Bool, hadTap: Bool) {
    engineMutationGate.close()
    callAudioReady.complete()
    audioLifecycleLock.lock()
    defer { audioLifecycleLock.unlock() }
    guard !stopped else { return (false, false) }
    stopped = true
    acceptsAudioConversions = false
    let hadTap = tapInstalled
    tapInstalled = false
    return (true, hadTap)
  }

  private func takeInstalledTapForCleanup() -> Bool {
    audioLifecycleLock.lock()
    let hadTap = tapInstalled
    tapInstalled = false
    acceptsAudioConversions = false
    audioLifecycleLock.unlock()
    return hadTap
  }

  private func withActiveResourceMutation(_ mutation: () throws -> Void) throws {
    audioLifecycleLock.lock()
    defer { audioLifecycleLock.unlock() }
    guard !stopped, isCurrent(), !Task.isCancelled else {
      throw CancellationError()
    }
    try mutation()
  }

  private func finishAudioInputAfterDraining() async {
    await withCheckedContinuation { continuation in
      let finishWork = DispatchWorkItem { [weak self] in
        self?.inputContinuation?.finish()
        self?.inputContinuation = nil
        continuation.resume()
      }
      audioConversionQueue.async(execute: finishWork)
    }
  }

  private func syncOnAudioConversionQueue(_ work: () -> Void) {
    if DispatchQueue.getSpecific(key: audioConversionQueueKey) == 1 {
      work()
    } else {
      audioConversionQueue.sync(execute: work)
    }
  }

  /// Transcribes saved PCM entirely on-device without opening a microphone,
  /// creating a temporary audio file, or activating an audio session. Input is mono 16 kHz PCM16.
  /// Loads a supported locale's model and requests speech permission; empty results fail.
  static func transcribeRecording(_ pcm: Foundation.Data, localeId: String?) async throws -> String {
    let locale = try await requiredSupportedLocale(localeId: localeId)
    guard await isAvailable(localeId: localeId) else {
      throw NSError(domain: "NativeSttBridge", code: 13, userInfo: [NSLocalizedDescriptionKey: "On-device transcription is unavailable for this device or language"])
    }
    let transcriber = makeTranscriber(locale: locale)
    let modules: [any SpeechModule] = [transcriber]
    if let assets = try await AssetInventory.assetInstallationRequest(supporting: modules) {
      try await assets.downloadAndInstall()
    }
    guard await requestSpeechAuthorization() else {
      throw NSError(domain: "NativeSttBridge", code: 8, userInfo: [NSLocalizedDescriptionKey: "Speech recognition permission was not granted"])
    }
    let analyzer = SpeechAnalyzer(modules: modules)
    guard let inputFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 1, interleaved: true) else {
      throw NSError(domain: "NativeSttBridge", code: 12)
    }
    let outputFormat = try await analyzerFormat(compatibleWith: modules, naturalFormat: inputFormat)
    let converter = try makeConverter(from: inputFormat, to: outputFormat)
    try await analyzer.prepareToAnalyze(in: outputFormat)
    let results = Task {
      var text = ""
      for try await result in transcriber.results where result.isFinal {
        let segment = String(result.text.characters).trimmingCharacters(in: .whitespacesAndNewlines)
        if !segment.isEmpty { text += (text.isEmpty ? "" : " ") + segment }
      }
      return text
    }
    let input = AsyncThrowingStream<AnalyzerInput, Error> { continuation in
      do {
        for offset in stride(from: 0, to: pcm.count, by: 32000) {
          let count = min(32000, pcm.count - offset)
          guard let buffer = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: AVAudioFrameCount(count / 2)),
                let target = buffer.int16ChannelData?[0] else {
            throw NSError(domain: "NativeSttBridge", code: 12)
          }
          buffer.frameLength = buffer.frameCapacity
          pcm.withUnsafeBytes { bytes in
            UnsafeMutableRawPointer(target).copyMemory(from: bytes.baseAddress!.advanced(by: offset), byteCount: count)
          }
          if let converter {
            guard let converted = convert(buffer: buffer, to: outputFormat, using: converter) else {
              throw NSError(domain: "NativeSttBridge", code: 12)
            }
            continuation.yield(AnalyzerInput(buffer: converted))
          } else { continuation.yield(AnalyzerInput(buffer: buffer)) }
        }
        continuation.finish()
      } catch { continuation.finish(throwing: error) }
    }
    do {
      if let end = try await analyzer.analyzeSequence(input) {
        try await analyzer.finalizeAndFinish(through: end)
      } else { await analyzer.cancelAndFinishNow() }
      let text = try await results.value.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !text.isEmpty else { throw NSError(domain: "NativeSttBridge", code: 14, userInfo: [NSLocalizedDescriptionKey: "No speech was recognized"]) }
      return text
    } catch {
      results.cancel()
      await analyzer.cancelAndFinishNow()
      throw error
    }
  }

  private static func supportedLocale(localeId: String?) async -> Locale? {
    let locale = localeId
      .map { Locale(identifier: $0.replacingOccurrences(of: "-", with: "_")) } ?? Locale.current
    return await DictationTranscriber.supportedLocale(equivalentTo: locale)
  }

  private static func requiredSupportedLocale(localeId: String?) async throws -> Locale {
    if let locale = await supportedLocale(localeId: localeId) {
      return locale
    }
    throw NSError(
      domain: "NativeSttBridge",
      code: 1,
      userInfo: [NSLocalizedDescriptionKey: "SpeechAnalyzer does not support this locale"]
    )
  }

  private static func makeTranscriber(locale: Locale) -> DictationTranscriber {
    var preset = DictationTranscriber.Preset.progressiveLongDictation
    preset.reportingOptions.insert(.volatileResults)
    preset.reportingOptions.insert(.frequentFinalization)
    preset.transcriptionOptions.insert(.punctuation)
    return DictationTranscriber(locale: locale, preset: preset)
  }

  private func configureAudioSession() throws {
    guard !preserveAudioSession else { return }
    let session = AVAudioSession.sharedInstance()
    try session.setCategory(
      .playAndRecord,
      mode: .measurement,
      options: [.allowBluetoothHFP, .defaultToSpeaker]
    )
    try session.setActive(true, options: .notifyOthersOnDeactivation)
  }

  private static func enableVoiceProcessingIfAvailable(
    _ inputNode: AVAudioInputNode,
    preserveAudioSession: Bool
  ) {
    guard preserveAudioSession else { return }
    try? inputNode.setVoiceProcessingEnabled(true)
  }

  private static func requestSpeechAuthorization() async -> Bool {
    await withCheckedContinuation { continuation in
      SFSpeechRecognizer.requestAuthorization { status in
        continuation.resume(returning: status == .authorized)
      }
    }
  }

  private static func requestMicrophonePermission() async throws {
    let granted = await withCheckedContinuation { continuation in
      AVAudioSession.sharedInstance().requestRecordPermission { granted in
        continuation.resume(returning: granted)
      }
    }
    guard granted else {
      throw NSError(
        domain: "NativeSttBridge",
        code: 5,
        userInfo: [NSLocalizedDescriptionKey: "Microphone permission was not granted"]
      )
    }
  }

  private static func analyzerFormat(
    compatibleWith modules: [any SpeechModule],
    naturalFormat: AVAudioFormat
  ) async throws -> AVAudioFormat {
    if let format = await SpeechAnalyzer.bestAvailableAudioFormat(
      compatibleWith: modules,
      considering: naturalFormat
    ) {
      return format
    }
    if let format = await SpeechAnalyzer.bestAvailableAudioFormat(
      compatibleWith: modules
    ) {
      return format
    }
    throw NSError(
      domain: "NativeSttBridge",
      code: 9,
      userInfo: [NSLocalizedDescriptionKey: "SpeechAnalyzer has no compatible audio format"]
    )
  }

  private static func validateInputFormat(_ format: AVAudioFormat) throws {
    guard format.sampleRate > 0, format.channelCount > 0 else {
      throw NSError(
        domain: "NativeSttBridge",
        code: 6,
        userInfo: [NSLocalizedDescriptionKey: "Microphone input format is unavailable"]
      )
    }
  }

  private static func makeConverter(
    from inputFormat: AVAudioFormat,
    to outputFormat: AVAudioFormat
  ) throws -> AVAudioConverter? {
    guard !formatsMatch(inputFormat, outputFormat) else {
      return nil
    }
    guard let converter = AVAudioConverter(from: inputFormat, to: outputFormat) else {
      throw NSError(
        domain: "NativeSttBridge",
        code: 10,
        userInfo: [NSLocalizedDescriptionKey: "Unable to convert microphone audio for SpeechAnalyzer"]
      )
    }
    return converter
  }

  private static func formatsMatch(_ lhs: AVAudioFormat, _ rhs: AVAudioFormat) -> Bool {
    lhs.sampleRate == rhs.sampleRate &&
      lhs.channelCount == rhs.channelCount &&
      lhs.commonFormat == rhs.commonFormat &&
      lhs.isInterleaved == rhs.isInterleaved
  }

  private func emitResult(_ text: String, isFinal: Bool) {
    emit([
      "type": "result",
      "text": text,
      "final": isFinal,
      "engine": "speechAnalyzer",
    ])
  }

  private func emitError(code: String, message: String) {
    audioCapture?.close()
    emit([
      "type": "error",
      "code": code,
      "message": message,
      "engine": "speechAnalyzer",
    ])
  }

  private func emitDone() {
    audioCapture?.close()
    emit(["type": "done", "engine": "speechAnalyzer"])
  }

  private func finishIfActive(_ emitTerminalEvent: () -> Void) {
    guard !isStopped, isCurrent() else { return }
    finishNotificationLock.lock()
    guard !didNotifyFinished else {
      finishNotificationLock.unlock()
      return
    }
    didNotifyFinished = true
    finishNotificationLock.unlock()

    // An explicit stop can win after the initial eligibility check. Its
    // lifecycle transition owns teardown and has already deactivated events.
    guard !isStopped, isCurrent() else { return }
    emitTerminalEvent()
    onFinished(self)
  }

  private static func convert(
    buffer: AVAudioPCMBuffer,
    to outputFormat: AVAudioFormat,
    using converter: AVAudioConverter
  ) -> AVAudioPCMBuffer? {
    let ratio = outputFormat.sampleRate / buffer.format.sampleRate
    let frameCapacity = max(
      AVAudioFrameCount(1),
      AVAudioFrameCount(ceil(Double(buffer.frameLength) * ratio)) + 32
    )
    guard let outputBuffer = AVAudioPCMBuffer(
      pcmFormat: outputFormat,
      frameCapacity: frameCapacity
    ) else {
      return nil
    }

    var didProvideInput = false
    var conversionError: NSError?
    let status = converter.convert(to: outputBuffer, error: &conversionError) { _, outStatus in
      if didProvideInput {
        outStatus.pointee = .noDataNow
        return nil
      }
      didProvideInput = true
      outStatus.pointee = .haveData
      return buffer
    }

    guard status != .error, outputBuffer.frameLength > 0 else {
      return nil
    }
    return outputBuffer
  }

}
