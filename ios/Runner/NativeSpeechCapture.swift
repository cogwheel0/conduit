import AVFoundation

/// A microphone engine with one tap. Each input gets a new one: an engine can go on
/// telling the format of the input that it had before.
protocol NativeSpeechEngine: AnyObject {
  /// What `AVAudioEngineConfigurationChange` is posted for.
  var changesOf: AnyObject { get }
  var isRunning: Bool { get }

  /// The input's format as it is now.
  func inputFormat() -> AVAudioFormat
  func start(
    format: AVAudioFormat,
    onBuffer: @escaping (AVAudioPCMBuffer) -> Void
  ) throws
  func stop()
}

final class NativeMicrophoneEngine: NativeSpeechEngine {
  private let engine = AVAudioEngine()
  private let voiceProcessing: Bool
  private var opened = false
  private var tapped = false

  init(voiceProcessing: Bool) {
    self.voiceProcessing = voiceProcessing
  }

  var changesOf: AnyObject { engine }
  var isRunning: Bool { engine.isRunning }

  func inputFormat() -> AVAudioFormat {
    if !opened {
      opened = true
      if voiceProcessing { try? engine.inputNode.setVoiceProcessingEnabled(true) }
    }
    return engine.inputNode.outputFormat(forBus: 0)
  }

  func start(
    format: AVAudioFormat,
    onBuffer: @escaping (AVAudioPCMBuffer) -> Void
  ) throws {
    engine.inputNode.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
      onBuffer(buffer)
    }
    tapped = true
    engine.prepare()
    try engine.start()
  }

  func stop() {
    if tapped {
      engine.inputNode.removeTap(onBus: 0)
      tapped = false
    }
    engine.stop()
  }
}

/// A recognizer's microphone. iOS stops an engine whose input changes, as when a car
/// or a headset takes the call over (#3783): then a new engine goes on, with the
/// format that the input has by now.
///
/// Nothing starts any more once it is stopped.
final class NativeSpeechCapture {
  typealias Sink = (AVAudioPCMBuffer) -> Void

  /// More changes than this within [changesWithin] are no route that settles.
  static let mostChanges = 8
  static let changesWithin: TimeInterval = 10

  private let makeEngine: () -> NativeSpeechEngine
  private let makeSink: (_ format: AVAudioFormat, _ again: Bool) throws -> Sink
  private let onFailure: (Error) -> Void
  private let notificationCenter: NotificationCenter

  /// An input that is moving can have no format yet.
  private let retryDelays: [TimeInterval]

  private let lock = NSLock()
  private let queue: DispatchQueue
  private var engine: NativeSpeechEngine?
  private var format: AVAudioFormat?
  private var observer: NSObjectProtocol?
  private var started = false
  private var stopped = false

  /// Which change the engine is being made anew for.
  private var change = 0
  private var changes: [DispatchTime] = []

  /// [makeSink] gives what takes the audio of an input; [again] says that another one
  /// did before. [onFailure] hears that no input could be opened any more.
  init(
    notificationCenter: NotificationCenter = .default,
    retryDelays: [TimeInterval] = [0.25, 0.5, 1],
    queue: DispatchQueue = DispatchQueue(label: "app.cogwheel.conduit.speech-capture"),
    makeEngine: @escaping () -> NativeSpeechEngine,
    makeSink: @escaping (_ format: AVAudioFormat, _ again: Bool) throws -> Sink,
    onFailure: @escaping (Error) -> Void
  ) {
    self.notificationCenter = notificationCenter
    self.retryDelays = retryDelays
    self.queue = queue
    self.makeEngine = makeEngine
    self.makeSink = makeSink
    self.onFailure = onFailure
  }

  deinit {
    stop()
  }

  /// The input's format, before anything is captured.
  func open() throws -> AVAudioFormat {
    lock.lock()
    defer { lock.unlock() }
    guard !stopped else { throw CancellationError() }
    return try openLocked().format
  }

  func start() throws {
    lock.lock()
    defer { lock.unlock() }
    guard !stopped else { throw CancellationError() }
    do {
      try startLocked(again: false)
      started = true
    } catch {
      closeLocked()
      throw error
    }
  }

  func stop() {
    lock.lock()
    stopped = true
    closeLocked()
    lock.unlock()
  }

  /// The call's audio became active under a capture that runs already: its engine can
  /// be deaf for good (#1725).
  func audioActivated() {
    queue.async { [weak self] in self?.startAgain() }
  }

  private func openLocked() throws -> (engine: NativeSpeechEngine, format: AVAudioFormat) {
    let opened = engine ?? makeEngine()
    engine = opened
    let format = opened.inputFormat()
    guard format.sampleRate > 0, format.channelCount > 0 else {
      throw NSError(
        domain: "NativeSttBridge",
        code: 6,
        userInfo: [NSLocalizedDescriptionKey: "Microphone input format is unavailable"]
      )
    }
    return (opened, format)
  }

  private func startLocked(again: Bool) throws {
    // Read anew: it can have changed since [open].
    let (opened, format) = try openLocked()
    let sink = try makeSink(format, again)
    self.format = format
    observer = notificationCenter.addObserver(
      forName: .AVAudioEngineConfigurationChange,
      object: opened.changesOf,
      queue: nil
    ) { [weak self, weak opened] _ in
      // The engine must not be let go of from within its own notification.
      self?.queue.async { [weak self, weak opened] in
        guard let self, let opened else { return }
        self.changed(opened)
      }
    }
    try opened.start(format: format, onBuffer: sink)
  }

  private func closeLocked() {
    if let observer { notificationCenter.removeObserver(observer) }
    observer = nil
    engine?.stop()
    engine = nil
    format = nil
  }

  private func changed(_ changedEngine: NativeSpeechEngine) {
    lock.lock()
    let isOurs = !stopped && started && engine === changedEngine
    let goesOn = isOurs && changedEngine.isRunning && isFormat(changedEngine.inputFormat())
    lock.unlock()
    if isOurs, !goesOn { startAgain() }
  }

  private func isFormat(_ now: AVAudioFormat) -> Bool {
    now.sampleRate == format?.sampleRate && now.channelCount == format?.channelCount
  }

  private func startAgain() {
    lock.lock()
    guard !stopped, started else { return lock.unlock() }
    change += 1
    let change = change
    let now = DispatchTime.now()
    changes = changes.filter { $0 + Self.changesWithin > now } + [now]
    let settles = changes.count <= Self.mostChanges
    lock.unlock()
    if settles {
      tryAgain(change, attempt: 0)
    } else {
      fail(change, NSError(
        domain: "NativeSttBridge",
        code: 24,
        userInfo: [NSLocalizedDescriptionKey: "The microphone's input did not settle"]
      ))
    }
  }

  private func tryAgain(_ change: Int, attempt: Int) {
    lock.lock()
    guard !stopped, change == self.change else { return lock.unlock() }
    closeLocked()
    do {
      try startLocked(again: true)
      lock.unlock()
    } catch {
      closeLocked()
      lock.unlock()
      if error is CancellationError { return }
      guard attempt < retryDelays.count else { return fail(change, error) }
      queue.asyncAfter(deadline: .now() + retryDelays[attempt]) { [weak self] in
        self?.tryAgain(change, attempt: attempt + 1)
      }
    }
  }

  private func fail(_ change: Int, _ error: Error) {
    lock.lock()
    guard !stopped, change == self.change else { return lock.unlock() }
    stopped = true
    closeLocked()
    lock.unlock()
    onFailure(error)
  }
}
