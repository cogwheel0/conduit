import AVFoundation
import Speech

/// Where the microphone's audio goes: the request of the task that runs now.
private final class NativeSttRequestSlot {
  private let lock = NSLock()
  private var request: SFSpeechAudioBufferRecognitionRequest?

  func append(_ buffer: AVAudioPCMBuffer) {
    lock.lock()
    defer { lock.unlock() }
    request?.append(buffer)
  }

  /// The request before gets nothing more once this returns.
  func set(_ next: SFSpeechAudioBufferRecognitionRequest?) {
    lock.lock()
    request = next
    lock.unlock()
  }
}

final class SFSpeechNativeSttSession: NativeSttRecognizerSession {
  private static let segmentFinalizationDelay: TimeInterval = 1.2

  private let localeId: String?
  private let preserveAudioSession: Bool
  private let emitPartialResults: Bool
  private let accumulateResults: Bool
  private let savedAudio: NativeSttSavedAudio?
  private let allowOnlineFallback: Bool
  private let emit: ([String: Any]) -> Void
  private let isCurrent: () -> Bool
  private let onFinished: (SFSpeechNativeSttSession) -> Void
  /// Never to be asked anything on `stateQueue`: it waits for that as it starts.
  private var capture: NativeSpeechCapture!
  /// One for each input: what the input before still gives must not reach a request
  /// that takes another format.
  private var requestSlot = NativeSttRequestSlot()
  private var recognizer: SFSpeechRecognizer?
  private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
  private var recognitionTask: SFSpeechRecognitionTask?
  /// Only on `stateQueue`, as [words].
  private var silence: NativeSttSilence!

  /// Only on `stateQueue`.
  private let taskEnd = NativeSttTaskEnd()
  private var words: NativeSttTaskWords
  private var didNotifyFinished = false
  private let lifecycleLock = NSLock()
  private var stopped = false
  private let stateQueue = DispatchQueue(
    label: "app.cogwheel.conduit.sf-speech-state",
    qos: .userInitiated
  )
  private let stateQueueKey = DispatchSpecificKey<UInt8>()
  private let engineMutationGate = NativeSttResourceMutationGate()
  let startupCompletion = NativeSttShutdownCompletion()
  let callAudioReady = NativeSttShutdownCompletion()
  private let shutdownCompletion = NativeSttShutdownCompletion()

  init(
    localeId: String?,
    preserveAudioSession: Bool,
    emitPartialResults: Bool,
    accumulateResults: Bool,
    allowOnlineFallback: Bool,
    emitAudio: Bool,
    emit: @escaping ([String: Any]) -> Void,
    isCurrent: @escaping () -> Bool,
    onFinished: @escaping (SFSpeechNativeSttSession) -> Void
  ) throws {
    self.localeId = localeId
    self.preserveAudioSession = preserveAudioSession
    self.emitPartialResults = emitPartialResults
    self.accumulateResults = accumulateResults
    savedAudio = emitAudio ? NativeSttSavedAudio(emit: emit) : nil
    words = NativeSttTaskWords(accumulates: accumulateResults)
    self.allowOnlineFallback = allowOnlineFallback
    self.emit = emit
    self.isCurrent = isCurrent
    self.onFinished = onFinished
    stateQueue.setSpecific(key: stateQueueKey, value: 1)
    silence = NativeSttSilence(
      schedule: { [stateQueue] end in
        stateQueue.asyncAfter(deadline: .now() + Self.segmentFinalizationDelay, execute: end)
      },
      onSilence: { [weak self] in self?.finalizePendingSegment() }
    )
    capture = NativeSpeechCapture(
      makeEngine: { NativeMicrophoneEngine(voiceProcessing: preserveAudioSession) },
      makeSink: { [weak self] again in
        guard let self else { throw CancellationError() }
        return try self.makeSink(again: again)
      },
      onMoving: { [weak self] moving in
        self?.stateQueue.async { [weak self] in
          self?.silence.input(isMoving: moving)
          self?.taskEnd.input(isMoving: moving)
        }
      },
      onFailure: { [weak self] error in
        self?.stateQueue.async { [weak self] in self?.handleRecognitionError(error) }
      }
    )
  }

  func callAudioDidActivate() { capture.audioActivated() }

  deinit {
    cleanupForDeinit()
  }

  func prepare() async throws -> SFSpeechRecognizer {
    guard await requestSpeechAuthorization() else {
      throw NSError(
        domain: "NativeSttBridge",
        code: 2,
        userInfo: [NSLocalizedDescriptionKey: "Speech recognition permission was not granted"]
      )
    }
    try checkActive()

    let recognizer = try makeRecognizer()
    try withActiveResourceMutation {
      syncOnStateQueue {
        self.recognizer = recognizer
      }
    }
    try await Self.requestMicrophonePermission()
    try checkActive()
    return recognizer
  }

  func startCapture(_: SFSpeechRecognizer) async throws {
    guard engineMutationGate.begin() else { throw CancellationError() }
    defer { engineMutationGate.end() }
    try withActiveResourceMutation { try configureAudioSession() }
    try capture.start()
    try checkActive()
    if !isStopped {
      emit(["type": "status", "message": "listening", "engine": "sfSpeech"])
    }
  }

  func stop() async {
    guard beginStopping() else {
      await shutdownCompletion.wait()
      return
    }
    await engineMutationGate.waitUntilDrained()
    capture.stop()
    syncOnStateQueue {
      stopRecognitionResources(deactivateAudioSession: !preserveAudioSession)
    }
    await startupCompletion.wait()
    // A permission continuation can resume after the first cleanup. Repeat
    // teardown after startup exits so late recognizer/audio resources cannot
    // outlive the acknowledged stop.
    syncOnStateQueue {
      stopRecognitionResources(deactivateAudioSession: !preserveAudioSession)
    }
    shutdownCompletion.complete()
  }

  private func stopRecognitionResources(deactivateAudioSession: Bool) {
    silence.cancel()
    requestSlot.set(nil)
    savedAudio?.close()
    recognitionRequest?.endAudio()
    recognitionTask?.cancel()
    recognitionRequest = nil
    recognitionTask = nil
    recognizer = nil
    if deactivateAudioSession {
      try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
  }

  /// What takes the audio of the next input. A request holds one format only, so each
  /// input begins a task of its own.
  private func makeSink(
    again: Bool
  ) throws -> (AVAudioFormat) throws -> NativeSpeechCapture.Sink {
    try syncOnStateQueue {
      savedAudio?.endInput()
      if again { words.loseInput() }
      try withActiveResourceMutation {
        guard let recognizer else { throw CancellationError() }
        requestSlot.set(nil)
        requestSlot = NativeSttRequestSlot()
        startRecognitionTaskOnStateQueue(recognizer)
      }
      // They go out only where nothing follows them.
      if !words.pending.isEmpty {
        if accumulateResults { emitResult(words.pending, isFinal: false) }
        silence.begin()
      }
      return { [requestSlot, savedAudio] format in
        let saved = try savedAudio?.beginInput(format)
        return { buffer in
          saved?.append(buffer)
          requestSlot.append(buffer)
        }
      }
    }
  }

  /// Runs only on `stateQueue`; lifecycle admission is held by the caller.
  private func startRecognitionTaskOnStateQueue(_ recognizer: SFSpeechRecognizer) {
    silence.cancel()
    requestSlot.set(nil)
    recognitionTask?.cancel()
    recognitionRequest?.endAudio()

    let request = SFSpeechAudioBufferRecognitionRequest()
    request.shouldReportPartialResults = emitPartialResults
    request.requiresOnDeviceRecognition = !allowOnlineFallback
    request.addsPunctuation = true
    recognitionRequest = request
    requestSlot.set(request)
    taskEnd.startedNext()

    recognitionTask = recognizer.recognitionTask(with: request) { [weak self] result, error in
      guard let self else { return }
      self.stateQueue.async { [weak self] in
        guard let self,
              !self.isStopped,
              self.isCurrent(),
              self.recognitionRequest === request else { return }
        if let result {
          self.handleRecognitionResult(result)
        }

        if let error {
          self.taskEnd.reached { [weak self] in self?.handleRecognitionError(error) }
        }
      }
    }
  }

  private func handleRecognitionResult(_ result: SFSpeechRecognitionResult) {
    let transcription = result.bestTranscription
    let formattedText = transcription.formattedString.trimmingCharacters(
      in: .whitespacesAndNewlines
    )
    guard let text = words.recognised(formattedText) else {
      // Its words are out already, but the task is over all the same.
      if accumulateResults, result.isFinal {
        silence.cancel()
        words.endTask(formattedText)
        restartRecognitionAfterFinal()
      }
      return
    }

    if result.isFinal {
      silence.cancel()
      emitResult(text, isFinal: true)
      words.commit()
      if accumulateResults { words.endTask(formattedText) }
      restartRecognitionAfterFinal()
      return
    }

    if emitPartialResults {
      emitResult(text, isFinal: false)
    }
    silence.begin()
  }

  private func restartRecognitionAfterFinal() {
    guard !isStopped, isCurrent() else { return }
    stateQueue.async { [weak self] in
      guard let self, !self.isStopped, self.isCurrent() else { return }
      guard self.engineMutationGate.begin() else { return }
      defer { self.engineMutationGate.end() }
      do {
        var recognizer: SFSpeechRecognizer?
        try self.withActiveResourceMutation {
          recognizer = self.recognizer
        }
        guard let recognizer else {
          self.savedAudio?.close()
          self.emit(["type": "done", "engine": "sfSpeech"])
          self.notifyFinished()
          return
        }
        try self.withActiveResourceMutation {
          self.startRecognitionTaskOnStateQueue(recognizer)
        }
        try self.checkActive()
        if !self.isStopped {
          self.emit(["type": "status", "message": "listening", "engine": "sfSpeech"])
        }
      } catch is CancellationError {
      } catch {
        self.handleRecognitionError(error)
      }
    }
  }

  private func handleRecognitionError(_ error: Error) {
    guard !isStopped, isCurrent() else { return }
    savedAudio?.close()
    // Nothing follows them any more, and words that were never final are not sent.
    silence.cancel()
    finalizePendingSegment()
    let isSilence = Self.isSilence(error)
    // In a call, silence is no fault: the call listens again, or says that it heard
    // nothing.
    if !(isSilence && preserveAudioSession) {
      emit([
        "type": "error",
        "code": isSilence || allowOnlineFallback
          ? "SFSPEECH_ERROR" : NativeSttRecognitionFailed.code,
        "message": nativeSttDescription(of: error),
        "engine": "sfSpeech",
      ])
    }
    emit(["type": "done", "engine": "sfSpeech"])
    notifyFinished()
  }

  /// "No speech detected", which Apple documents nowhere.
  static func isSilence(_ error: Error) -> Bool {
    let error = error as NSError
    return error.domain == "kAFAssistantErrorDomain" && error.code == 1110
  }

  private func finalizePendingSegment() {
    guard !isStopped, isCurrent() else { return }
    let text = words.pending.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty else { return }

    emitResult(text, isFinal: true)
    words.commit()
  }

  private func notifyFinished() {
    savedAudio?.close()
    guard !didNotifyFinished else { return }
    didNotifyFinished = true
    onFinished(self)
  }

  private func cleanupForDeinit() {
    engineMutationGate.close()
    _ = beginStopping()
    capture?.stop()
    syncOnStateQueue {
      stopRecognitionResources(deactivateAudioSession: false)
    }
    startupCompletion.complete()
    shutdownCompletion.complete()
  }

  private func checkActive() throws {
    if isStopped || !isCurrent() || Task.isCancelled {
      throw CancellationError()
    }
  }

  private var isStopped: Bool {
    lifecycleLock.lock()
    let value = stopped
    lifecycleLock.unlock()
    return value
  }

  private func beginStopping() -> Bool {
    engineMutationGate.close()
    callAudioReady.complete()
    lifecycleLock.lock()
    defer { lifecycleLock.unlock() }
    guard !stopped else { return false }
    stopped = true
    return true
  }

  private func withActiveResourceMutation(_ mutation: () throws -> Void) throws {
    lifecycleLock.lock()
    defer { lifecycleLock.unlock() }
    guard !stopped, isCurrent(), !Task.isCancelled else {
      throw CancellationError()
    }
    try mutation()
  }

  private func syncOnStateQueue<T>(
    _ work: () throws -> T
  ) rethrows -> T {
    if DispatchQueue.getSpecific(key: stateQueueKey) == 1 {
      return try work()
    }
    return try stateQueue.sync(execute: work)
  }

  private func emitResult(_ text: String, isFinal: Bool) {
    emit([
      "type": "result",
      "text": text,
      "final": isFinal,
      "engine": "sfSpeech",
    ])
  }

  private func makeRecognizer() throws -> SFSpeechRecognizer {
    let locale = localeId
      .map { Locale(identifier: $0.replacingOccurrences(of: "-", with: "_")) } ?? Locale.current
    guard let recognizer = SFSpeechRecognizer(locale: locale) else {
      throw NSError(
        domain: "NativeSttBridge",
        code: 3,
        userInfo: [NSLocalizedDescriptionKey: "SFSpeechRecognizer is unavailable"]
      )
    }
    guard allowOnlineFallback || recognizer.supportsOnDeviceRecognition else {
      throw NSError(
        domain: "NativeSttBridge",
        code: 4,
        userInfo: [NSLocalizedDescriptionKey: "SFSpeechRecognizer does not support on-device recognition for this locale"]
      )
    }
    guard recognizer.isAvailable else { throw NativeSttRecognizerUnavailable() }
    return recognizer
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

  private func requestSpeechAuthorization() async -> Bool {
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
        code: 7,
        userInfo: [NSLocalizedDescriptionKey: "Microphone permission was not granted"]
      )
    }
  }
}
