#if os(iOS)
  import ConduitProtocol
  import ConduitStrings
  import LinkPresentation
  import UIKit
  import UniformTypeIdentifiers

  /// The draft's saved recordings above the composer, beside the queue's
  /// line: one plain line each ("Saved Recording · 0:07"), a tap opening
  /// its menu (Transcribe on Server, Transcribe on Device, Export Recording,
  /// Discard Recording), and under them what went wrong, in red, with what
  /// to do about it.
  final class ChatRecordingsRow: UIView {
    var onTranscribe: ((String, Bool) -> Void)?
    var onExport: ((String, UIView) -> Void)?
    var onDiscard: ((String) -> Void)?

    private let lines = UIStackView()
    /// The language the lines are drawn in.
    private(set) var language: String?

    override init(frame: CGRect) {
      super.init(frame: frame)
      lines.axis = .vertical
      lines.alignment = .fill
      lines.translatesAutoresizingMaskIntoConstraints = false
      addSubview(lines)
      NSLayoutConstraint.activate([
        lines.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
        lines.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
        lines.topAnchor.constraint(equalTo: topAnchor),
        lines.bottomAnchor.constraint(equalTo: bottomAnchor),
      ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func show(_ model: ChatRecordingsModel, strings: ConduitStrings) {
      language = strings.localization
      lines.arrangedSubviews.forEach { $0.removeFromSuperview() }
      for recording in model.recordings {
        lines.addArrangedSubview(line(recording, model: model, strings: strings))
      }
      if let problem = model.problem {
        lines.addArrangedSubview(problemLine(problem.id, problem.problem, model: model, strings: strings))
      }
    }

    private func line(_ recording: RecordingDto, model: ChatRecordingsModel, strings: ConduitStrings) -> UIButton {
      var configuration = UIButton.Configuration.plain()
      configuration.image = UIImage(systemName: "waveform")
      configuration.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(textStyle: .footnote)
      configuration.imagePadding = 8
      configuration.baseForegroundColor = .secondaryLabel
      configuration.title = "\(strings.savedRecording) · \(Self.clock(recording.durationMs))"
      configuration.titleLineBreakMode = .byWordWrapping
      configuration.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer {
        var attributes = $0
        attributes.font = .preferredFont(forTextStyle: .footnote)
        attributes.foregroundColor = .label
        return attributes
      }
      configuration.contentInsets = NSDirectionalEdgeInsets(top: 4, leading: 8, bottom: 4, trailing: 8)
      configuration.showsActivityIndicator = model.transcribing == recording.id
      configuration.indicator = .popup
      let button = UIButton(configuration: configuration)
      button.contentHorizontalAlignment = .leading
      button.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
      button.showsMenuAsPrimaryAction = true
      button.isEnabled = !model.isBusy(recording.id) && model.transcribing == nil
      button.menu = menu(recording.id, empty: recording.byteCount == 0, model: model, strings: strings, from: button)
      button.accessibilityLabel = "\(strings.savedRecording), \(Self.clock(recording.durationMs))"
      return button
    }

    /// The recording's actions; one with no audio can only be discarded, as
    /// Flutter's row has it.
    private func menu(
      _ id: String, empty: Bool, model: ChatRecordingsModel, strings: ConduitStrings, from source: UIView
    ) -> UIMenu {
      let discard = UIAction(
        title: strings.recordingDiscard, image: UIImage(systemName: "trash"), attributes: .destructive
      ) { [weak self] _ in self?.onDiscard?(id) }
      guard !empty else { return UIMenu(children: [discard]) }
      return UIMenu(children: [
        UIMenu(options: .displayInline, children: transcribeActions(id, model: model, strings: strings)),
        UIAction(title: strings.exportRecording, image: UIImage(systemName: "square.and.arrow.up")) {
          [weak self, weak source] _ in
          guard let source else { return }
          self?.onExport?(id, source)
        },
        discard,
      ])
    }

    /// Transcribe on Server, and Transcribe on Device: dimmed, with why,
    /// where it cannot run here.
    private func transcribeActions(_ id: String, model: ChatRecordingsModel, strings: ConduitStrings) -> [UIAction] {
      let server = UIAction(title: strings.transcribeOnServer, image: UIImage(systemName: "text.bubble")) {
        [weak self] _ in self?.onTranscribe?(id, false)
      }
      let device = UIAction(title: strings.transcribeOnDevice, image: UIImage(systemName: "iphone")) {
        [weak self] _ in self?.onTranscribe?(id, true)
      }
      if let why = model.localUnavailable {
        device.attributes = .disabled
        device.subtitle = Self.words(why, strings)
      }
      return [server, device]
    }

    /// What went wrong, in red, its menu offering what Flutter's error
    /// menu offers for it.
    private func problemLine(
      _ id: String, _ problem: ChatRecordingsModel.Problem, model: ChatRecordingsModel, strings: ConduitStrings
    ) -> UIButton {
      let words: String =
        switch problem {
        case .capture: strings.recordingCaptureInterrupted
        case .transcription: strings.recordingTranscriptionFailed
        case .export: strings.recordingExportFailed
        case .discard: strings.recordingDiscardFailed
        }
      var configuration = UIButton.Configuration.plain()
      configuration.title = words
      configuration.titleLineBreakMode = .byWordWrapping
      configuration.baseForegroundColor = .systemRed
      configuration.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer {
        var attributes = $0
        attributes.font = .preferredFont(forTextStyle: .footnote)
        return attributes
      }
      configuration.contentInsets = NSDirectionalEdgeInsets(top: 4, leading: 8, bottom: 4, trailing: 8)
      let button = UIButton(configuration: configuration)
      button.contentHorizontalAlignment = .leading
      button.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
      button.showsMenuAsPrimaryAction = true
      let actions: [UIMenuElement] =
        switch problem {
        case .export:
          [
            UIAction(title: strings.exportRecording, image: UIImage(systemName: "square.and.arrow.up")) {
              [weak self, weak button] _ in
              guard let button else { return }
              self?.onExport?(id, button)
            }
          ]
        case .discard:
          [
            UIAction(title: strings.recordingDiscard, image: UIImage(systemName: "trash"), attributes: .destructive) {
              [weak self] _ in self?.onDiscard?(id)
            }
          ]
        case .capture, .transcription:
          transcribeActions(id, model: model, strings: strings)
        }
      button.menu = UIMenu(children: actions)
      button.accessibilityLabel = words
      return button
    }

    static func words(_ why: LocalTranscriptionUnavailable, _ strings: ConduitStrings) -> String {
      switch why {
      case .needsNewerSystem: strings.transcribeOnDeviceNeedsNewerIos
      case .languageNotSupported: strings.transcribeOnDeviceLanguageNotSupported
      case .permissionDenied: strings.transcribeOnDeviceSpeechRecognitionOff
      // `needsModel` is whisper's; a phone has none to download.
      case .notInThisBuild, .needsModel, .unknown: strings.transcribeOnDeviceNotAvailable
      }
    }

    static func clock(_ milliseconds: Int) -> String {
      let seconds = milliseconds / 1000
      return "\(seconds / 60):" + String(format: "%02d", seconds % 60)
    }
  }

  extension ChatPageContentController {
    func wireRecordings() {
      recordingsRow.isHidden = true
      recordingsRow.onTranscribe = { [weak self] id, onDevice in self?.transcribeRecording(id, onDevice: onDevice) }
      recordingsRow.onExport = { [weak self] id, source in self?.exportRecording(id, from: source) }
      recordingsRow.onDiscard = { [weak self] id in self?.confirmDiscard(id) }
      recordings?.onChange = { [weak self] in
        guard let self else { return }
        self.showRecordings(rebuilt: true)
        // A transcription running holds Send (`wordsOut`) and dictation.
        self.showButton()
        self.composer.dictationOffered = self.offersDictation
      }
      refreshRecordings()
    }

    /// The microphone, unless a question is edited or a saved recording is
    /// transcribed: its words go into the field, which a dictation writes
    /// to as well (the row hides while one runs, so neither starts under
    /// the other).
    var offersDictation: Bool { editingQuestion == nil && recordings?.transcribing == nil }

    func refreshRecordings() {
      guard let recordings else { return }
      Task { await recordings.refresh() }
    }

    /// The draft's recordings change with the chat shown, when a dictation
    /// ends (a failed one saves its audio), and around a send (an accepted
    /// one discards them): they are read again then. The core says nothing
    /// of a change itself.
    func recordingsFollow(from old: ChatPageFacts, to new: ChatPageFacts) {
      if ChatRecordingsModel.rereads(from: old, to: new) { refreshRecordings() }
    }

    /// The line, while the draft has saved recordings and nothing is being
    /// dictated or edited (the field is then the dictation's or the edit's).
    /// Its lines are drawn again when the recordings change (`rebuilt`) or
    /// it comes back, not on every edit of the draft.
    func showRecordings(rebuilt: Bool = false) {
      let shown =
        recordings.map { !$0.recordings.isEmpty } == true && facts.dictation == .idle && editingQuestion == nil
        && !facts.readOnly && !facts.temporary
      if shown, rebuilt || recordingsRow.isHidden || recordingsRow.language != strings.localization,
        let recordings
      {
        recordingsRow.show(recordings, strings: strings)
      }
      guard recordingsRow.isHidden == shown else { return }
      let change = {
        self.recordingsRow.isHidden = !shown
        self.recordingsRow.alpha = shown ? 1 : 0
        self.view.layoutIfNeeded()
      }
      if UIAccessibility.isReduceMotionEnabled || view.window == nil {
        change()
      } else {
        UIView.animate(
          withDuration: 0.25, delay: 0, options: [.curveEaseInOut, .beginFromCurrentState], animations: change)
      }
      view.setNeedsLayout()
    }

    /// The words go after what the field holds, as Flutter's row puts them,
    /// for the chat they were asked in only.
    private func transcribeRecording(_ id: String, onDevice: Bool) {
      guard let recordings else { return }
      Task { [weak self] in
        // Not into a field a dictation or an edit has meanwhile.
        guard let words = await recordings.transcribe(id, onDevice: onDevice), let self,
          self.editingQuestion == nil, self.facts.dictation == .idle
        else { return }
        let text = RecordingWords.appended(words, to: self.composer.text)
        self.composer.text = text
        self.edited(text)
        self.composer.focus()
      }
    }

    /// The audio, held in memory only, handed to the share sheet as a WAV
    /// named "recording.wav": nothing is written to disk here.
    private func exportRecording(_ id: String, from source: UIView) {
      guard let recordings else { return }
      Task { [weak self] in
        guard let bytes = await recordings.export(id), let self else { return }
        let item = NSItemProvider()
        item.suggestedName = "recording.wav"
        let body = bytes.body
        item.registerDataRepresentation(forTypeIdentifier: UTType.wav.identifier, visibility: .all) { done in
          done(body, nil)
          return nil
        }
        let shared = UIActivityItemsConfiguration(itemProviders: [item])
        shared.metadataProvider = { key in
          guard key == .linkPresentationMetadata else { return nil }
          let named = LPLinkMetadata()
          named.title = item.suggestedName
          return named
        }
        let sheet = UIActivityViewController(activityItemsConfiguration: shared)
        sheet.popoverPresentationController?.sourceView = source
        sheet.popoverPresentationController?.sourceRect = source.bounds
        self.chatOpened.add(sheet)
        self.presentOnTop(sheet)
      }
    }

    /// Confirmed first, as Flutter's row asks, and only for the chat it was
    /// asked in while the recording is still its.
    private func confirmDiscard(_ id: String) {
      guard let recordings, let conversation = model?.conversation else { return }
      let alert = UIAlertController(
        title: strings.recordingDiscard, message: strings.recordingDiscardConfirmation, preferredStyle: .alert)
      alert.addAction(UIAlertAction(title: strings.cancel, style: .cancel))
      alert.addAction(
        UIAlertAction(title: strings.recordingDiscard, style: .destructive) { [weak self] _ in
          guard self?.model?.conversation == conversation, recordings.recordings.contains(where: { $0.id == id })
          else { return }
          Task { await recordings.discard(id) }
        })
      chatOpened.add(alert)
      presentOnTop(alert)
    }
  }
#endif
