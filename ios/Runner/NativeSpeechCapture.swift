import AVFoundation
import OSLog

/// A microphone engine with one tap. Each input gets a new one: an engine can go on
/// telling the format of the input that it had before.
protocol NativeSpeechEngine: AnyObject {
  /// What `AVAudioEngineConfigurationChange` is posted for.
  var changesOf: AnyObject { get }
  var isRunning: Bool { get }

  /// The input's format as it is now.
  func inputFormat() -> AVAudioFormat
  func start(onBuffer: @escaping (AVAudioPCMBuffer) -> Void) throws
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

  func start(onBuffer: @escaping (AVAudioPCMBuffer) -> Void) throws {
    // No format: one that the input has left by now ends the app, with an exception that
    // Swift can't catch.
    engine.inputNode.installTap(onBus: 0, bufferSize: 1024, format: nil) { buffer, _ in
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

/// What one engine's tap gives, in the format of its first buffer. Only the tap calls
/// [take], one buffer after another, on a queue of AVAudioEngine's: not on the thread that
/// renders, so that the first one may allocate.
private final class NativeSpeechTap {
  typealias Sink = (AVAudioPCMBuffer) -> Void

  private let makeSink: (AVAudioFormat) throws -> Sink
  private let onFailure: (Error) -> Void
  private let onOtherFormat: () -> Void
  private let onAudio: () -> Void
  private var format: AVAudioFormat?
  private var sink: Sink?
  private let lock = NSLock()
  private var taken = 0
  private var changedFormat = false
  private var awaited = true

  init(
    makeSink: @escaping (AVAudioFormat) throws -> Sink,
    onFailure: @escaping (Error) -> Void,
    onOtherFormat: @escaping () -> Void,
    onAudio: @escaping () -> Void
  ) {
    self.makeSink = makeSink
    self.onFailure = onFailure
    self.onOtherFormat = onOtherFormat
    self.onAudio = onAudio
  }

  /// Has the next buffer told, as the first one is.
  func awaitAudio() {
    lock.lock()
    awaited = true
    lock.unlock()
  }

  /// Whether the audio came in another format since, which is not taken.
  var isInOtherFormat: Bool {
    lock.lock()
    defer { lock.unlock() }
    return changedFormat
  }

  /// How many buffers were taken.
  var count: Int {
    lock.lock()
    defer { lock.unlock() }
    return taken
  }

  func take(_ buffer: AVAudioPCMBuffer) {
    if format == nil {
      format = buffer.format
      do {
        sink = try makeSink(buffer.format)
      } catch is CancellationError {
      } catch {
        onFailure(error)
      }
    }
    let isOther = buffer.format != format
    lock.lock()
    let isNews = isOther ? !changedFormat : awaited
    if isOther {
      changedFormat = true
    } else {
      taken += 1
      awaited = false
    }
    lock.unlock()
    if isNews { isOther ? onOtherFormat() : onAudio() }
    if !isOther { sink?(buffer) }
  }
}

/// A recognizer's microphone. iOS stops an engine whose input changes, as when a car
/// or a headset takes the call over (#3783): then a new engine goes on. One that runs on
/// after a change is left alone as long as it gives audio, whatever format it names.
///
/// Nothing starts any more once it is stopped.
final class NativeSpeechCapture {
  typealias Sink = (AVAudioPCMBuffer) -> Void

  /// More new engines than this within [changesWithin] are no route that settles.
  static let mostChanges = 8
  static let changesWithin: TimeInterval = 10

  /// An input that is moving can have no format yet.
  private static let retryDelays: [TimeInterval] = [0.25, 0.5, 1]

  /// How long a running engine may give nothing after a change, or a new one after its
  /// start. Each engine in a row that gave nothing has the next one wait longer: a car can
  /// need more than a second. After the last, the microphone counts as gone.
  private static let deafAfter: [TimeInterval] = [1, 2, 4, 4]

  private static let log = Logger(
    subsystem: Bundle.main.bundleIdentifier ?? "app.cogwheel.conduit",
    category: "SpeechCapture"
  )

  private let makeEngine: () -> NativeSpeechEngine
  private let makeSink: (_ again: Bool) throws -> (AVAudioFormat) throws -> Sink
  private let onFailure: (Error) -> Void
  private let onMoving: (Bool) -> Void
  private let notificationCenter: NotificationCenter
  private let later: (TimeInterval, @escaping () -> Void) -> Void

  private let lock = NSLock()
  private let queue: DispatchQueue
  private var engine: NativeSpeechEngine?
  private var tap: NativeSpeechTap?
  private var engineNumber = 0
  private var format: AVAudioFormat?
  private var observer: NSObjectProtocol?
  private var started = false
  private var stopped = false

  /// Which change the engine is being made anew for.
  private var change = 0
  private var changes: [DispatchTime] = []
  private var changesSeen = 0

  /// How many engines in a row ran and gave nothing. Only on `queue`.
  private var deafInARow = 0

  /// What audio is waited for from: an engine, since so many buffers. Only on `queue`.
  private var awaited: (engine: Int, taken: Int)?

  /// [makeSink] is asked before each engine starts; [again] says that another one ran
  /// before. What it gives makes, on the tap's thread, what takes the audio in the format
  /// of the first buffer. [onFailure] hears that no input could be opened any more, and
  /// [onMoving] true as the input changes, then false with the first audio after that.
  ///
  /// [makeSink] runs under this object's lock: nothing in it may let go of the last
  /// reference to this.
  init(
    notificationCenter: NotificationCenter = .default,
    queue: DispatchQueue = DispatchQueue(label: "app.cogwheel.conduit.speech-capture"),
    later: ((TimeInterval, @escaping () -> Void) -> Void)? = nil,
    makeEngine: @escaping () -> NativeSpeechEngine,
    makeSink: @escaping (_ again: Bool) throws -> (AVAudioFormat) throws -> Sink,
    onMoving: @escaping (Bool) -> Void = { _ in },
    onFailure: @escaping (Error) -> Void
  ) {
    self.notificationCenter = notificationCenter
    self.queue = queue
    self.later = later ?? { queue.asyncAfter(deadline: .now() + $0, execute: $1) }
    self.onMoving = onMoving
    self.makeEngine = makeEngine
    self.makeSink = makeSink
    self.onFailure = onFailure
  }

  deinit {
    stop()
  }

  /// The input's format, before anything is captured. Its engine is not used for more:
  /// the input can move, and the call's audio become active, before [start].
  func inputFormat() throws -> AVAudioFormat {
    lock.lock()
    defer { lock.unlock() }
    guard !stopped else { throw CancellationError() }
    let asked = makeEngine()
    defer { asked.stop() }
    return try Self.format(of: asked)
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

  private static func format(of engine: NativeSpeechEngine) throws -> AVAudioFormat {
    let format = engine.inputFormat()
    guard format.sampleRate > 0, format.channelCount > 0 else {
      throw NSError(
        domain: "NativeSttBridge",
        code: 6,
        userInfo: [NSLocalizedDescriptionKey: "Microphone input format is unavailable"]
      )
    }
    return format
  }

  private func startLocked(again: Bool) throws {
    let opened = makeEngine()
    engine = opened
    engineNumber += 1
    format = try Self.format(of: opened)
    let tap = NativeSpeechTap(
      makeSink: try makeSink(again),
      onFailure: { [weak self, weak opened] error in
        self?.queue.async { [weak self, weak opened] in
          guard let self, let opened, self.isOurs(opened) else { return }
          self.fail(error)
        }
      },
      onOtherFormat: { [weak self, weak opened] in
        self?.queue.async { [weak self, weak opened] in
          guard let self, let opened, self.isOurs(opened) else { return }
          self.startAgain()
        }
      },
      onAudio: { [weak self, weak opened] in
        self?.queue.async { [weak self, weak opened] in
          guard let self, let opened, self.isOurs(opened) else { return }
          self.deafInARow = 0
          self.onMoving(false)
        }
      }
    )
    self.tap = tap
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
    try opened.start(onBuffer: tap.take)
  }

  private func closeLocked() {
    if let observer { notificationCenter.removeObserver(observer) }
    observer = nil
    engine?.stop()
    engine = nil
    tap = nil
    format = nil
  }

  private func isOurs(_ other: NativeSpeechEngine) -> Bool {
    lock.lock()
    defer { lock.unlock() }
    return !stopped && started && engine === other
  }

  private func changed(_ changedEngine: NativeSpeechEngine) {
    lock.lock()
    guard !stopped, started, engine === changedEngine else { return lock.unlock() }
    changesSeen += 1
    let (seen, before) = (changesSeen, format)
    let taken = tap?.count ?? 0
    let runs = changedEngine.isRunning
    let now = changedEngine.inputFormat()
    lock.unlock()
    Self.log.notice(
      """
      input changed: number \(seen), running \(runs), buffers \(taken), \
      from \(Self.words(before), privacy: .public) to \(Self.words(now), privacy: .public)
      """
    )
    guard runs else { return startAgain() }
    onMoving(true)
    awaitAudio()
  }

  /// Makes a new engine, or says that the microphone is gone, unless the one that runs now
  /// gives audio in time.
  private func awaitAudio() {
    lock.lock()
    guard !stopped, let tap else { return lock.unlock() }
    tap.awaitAudio()
    let since = (engine: engineNumber, taken: tap.count)
    lock.unlock()
    // More changes meanwhile don't begin the wait again.
    if let awaited, awaited == since { return }
    awaited = since
    later(Self.deafAfter[deafInARow]) { [weak self] in
      guard let self, let awaited = self.awaited, awaited == since else { return }
      self.awaited = nil
      self.lock.lock()
      let isDeaf = !self.stopped && self.engineNumber == since.engine
        && self.tap?.count == since.taken
      self.lock.unlock()
      guard isDeaf else { return }
      self.deafInARow += 1
      guard self.deafInARow < Self.deafAfter.count else {
        return self.fail(NSError(
          domain: "NativeSttBridge",
          code: 25,
          userInfo: [NSLocalizedDescriptionKey: "The microphone gives no audio"]
        ))
      }
      self.startAgain()
    }
  }

  private static func words(_ format: AVAudioFormat?) -> String {
    format.map { "\(Int($0.sampleRate)) Hz \($0.channelCount) ch" } ?? "none"
  }

  private func startAgain() {
    lock.lock()
    guard !stopped, started else { return lock.unlock() }
    change += 1
    let change = change
    let now = DispatchTime.now()
    changes = changes.filter { $0 + Self.changesWithin > now } + [now]
    let settles = changes.count <= Self.mostChanges
    let hears = engine?.isRunning == true && tap?.isInOtherFormat != true
    lock.unlock()
    onMoving(true)
    Self.log.notice("new engine: number \(self.changes.count) in \(Int(Self.changesWithin)) s, settles \(settles)")
    if settles {
      tryAgain(change, attempt: 0)
    } else if hears {
      // It stays.
      awaitAudio()
    } else {
      fail(NSError(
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
      awaitAudio()
    } catch {
      closeLocked()
      lock.unlock()
      if error is CancellationError { return }
      guard attempt < Self.retryDelays.count else { return fail(error) }
      later(Self.retryDelays[attempt]) { [weak self] in
        self?.tryAgain(change, attempt: attempt + 1)
      }
    }
  }

  private func fail(_ error: Error) {
    lock.lock()
    guard !stopped else { return lock.unlock() }
    stopped = true
    closeLocked()
    lock.unlock()
    onFailure(error)
  }
}
