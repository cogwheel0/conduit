import ConduitProtocol
import ConduitStrings
import Foundation

/// What the chat page's rows say, in the app's words: a block's one line,
/// an error, a step-aside row's name.
public struct TranscriptWords {
  public let strings: ConduitStrings

  public init(_ strings: ConduitStrings) { self.strings = strings }

  /// The item that opens each message's words: a question's own item, or
  /// its files when it has no words; an answer's first chunk or Thinking
  /// row, or its header when it has neither.
  public static func leads(_ items: [TranscriptItem]) -> Set<String> {
    var lead: [String: String] = [:]
    var header: [String: String] = [:]
    for item in items {
      switch item.content {
      // A merged response's words are its own, under its line: the
      // answer's, which the header names, lead.
      case .chunk where item.id.hasPrefix(item.row + "/m/"):
        break
      case .question, .chunk, .thinking:
        if lead[item.row] == nil { lead[item.row] = item.id }
      case .header, .questionFiles:
        if header[item.row] == nil { header[item.row] = item.id }
      default:
        break
      }
    }
    for (row, id) in header where lead[row] == nil { lead[row] = id }
    return Set(lead.values)
  }

  /// What one item says to VoiceOver, its own element; nil for an item
  /// that says nothing of its own (its words are another's, or it holds
  /// only controls). A list recycles items, so each chunk says its own
  /// prose: a message is heard from whatever of it is on screen. The lead
  /// of an answer also says the model's name when the header shows; a
  /// question is one element, with its held state.
  /// `drawn` says which of a chunk's segments show as a picture.
  public func spoken(
    _ item: TranscriptItem, header: String?, leads: Bool, held: Bool,
    notSent: NotSent? = nil, style: TranscriptMarkdown.Style, drawn: (Int) -> Bool = { _ in false }
  ) -> String? {
    func named(_ words: String) -> String {
      guard leads, let header, !header.isEmpty else { return words }
      return words.isEmpty ? header : "\(header), \(words)"
    }
    switch item.content {
    case .question(let text):
      return [
        strings.you, text, held ? strings.chatHeldMessageWaiting : "",
        notSent.map(self.notSent) ?? "",
      ]
      .filter { !$0.isEmpty }.joined(separator: ", ")
    case .chunk(let text, _):
      // A diagram or formula drawn as a picture says its own words: here,
      // only its name.
      let segments = TranscriptMarkdown.segments(text, style: style).enumerated().map { index, segment in
        switch segment {
        case .code(let language, _) where language?.lowercased() == "mermaid" && drawn(index):
          TranscriptMarkdown.Segment.text(NSAttributedString(string: strings.nativeChatPageDiagram))
        case .math where drawn(index):
          TranscriptMarkdown.Segment.text(NSAttributedString(string: strings.nativeChatPageFormula))
        default:
          segment
        }
      }
      return named(TranscriptMarkdown.plainText(segments))
    case .thinking:
      return named(strings.thinking)
    case .header(let name):
      return leads ? name : nil
    case .questionFiles:
      // Said before the first file's own name: the files stay controls.
      guard leads else { return nil }
      return [strings.you, held ? strings.chatHeldMessageWaiting : "", notSent.map(self.notSent) ?? ""]
        .filter { !$0.isEmpty }.joined(separator: ", ")
    default:
      return nil
    }
  }

  /// What a display formula drawn as a picture says as its own element:
  /// its name, then its source, which the message does not say (`spoken`
  /// says only its name). The element keeps the name though the message
  /// said it: a finger that lands on the picture hears only the element.
  public static func elementLabel(name: String, formula tex: String) -> String {
    tex.isEmpty ? name : "\(name), \(tex)"
  }

  /// What a diagram drawn as a picture says as its own element: its name,
  /// as a formula's, then its labels as drawn. A scene does not say which
  /// label is which, so none is left out: a participant drawn at the top
  /// and bottom is said twice, and so is a message sent twice.
  public static func elementLabel(name: String, diagram labels: [String]) -> String {
    ([name] + labels).joined(separator: ", ")
  }

  /// Why a question sent from the page did not go, in the app's words.
  public func notSent(_ reason: NotSent) -> String {
    "\(strings.nativeChatPageNotSent) · \(refusal(reason))"
  }

  /// Why a send or a Regenerate did not go, in the app's words.
  /// What a refused edit says; nil when it says nothing (another chat
  /// opened, or stopped). An edit never leaves for the standard page from
  /// its refusal: it stays open with its words until the person cancels it
  /// (the standard page edits in its own editor and would not get them).
  public func editRefusal(_ reason: NotSent) -> String? {
    switch reason {
    case .chatClosed, .stopped: nil
    case .notReady, .composerHolds: strings.nativeChatPageNotSent
    default: refusal(reason)
    }
  }

  public func refusal(_ reason: NotSent) -> String {
    switch reason {
    case .noModels: strings.noModelsAvailable
    case .backend(let refusal): refusal.words(strings)
    case .replyRunning: strings.chatDataControlsResponseRunning
    case .libreChatTemporary: strings.libreChatTemporaryChatOff
    case .temporaryNotAllowed: strings.temporaryChatNotAllowed
    case .temporaryChatCannotGoOn: strings.temporaryChatCannotGoOn
    case .trayChanged: strings.nativeChatPageTrayChanged
    case .trayNotReady: strings.queuedDraftUploading
    case .hermesFiles(let notAHermesModel):
      notAHermesModel ? strings.hermesFilesOnlyForHermesModels : strings.hermesFilesOnlyInHermesChats
    case .fileRefused(let reason, let name, let limit):
      fileRefusal(reason, name: name, limit: limit) ?? strings.errorMessage
    case .contextNotOffered: strings.nativeChatPageContextNotOffered
    case .notReady, .composerHolds, .chatClosed: strings.nativeChatPageStepAside
    case .failed, .stopped: strings.errorMessage
    case .always(let refusal): refusal.words(strings)
    case .settingsUnread: strings.settingsUnread
    // The page asks; a refused edit or Regenerate says that it did not go.
    case .earlierMessages: strings.nativeChatPageNotSent
    case .comparison(let reason, let models, let source):
      ComparisonRefusal.words(reason, models: models, source: source, listed: [], strings: strings)
    }
  }

  /// Why a queue's batch was refused (`QueueState.refusalArgs`): in the app's
  /// words for a reason it knows, else `text`, the send's own.
  public func queueRefusal(args: [String: String]?, text: String?) -> String? {
    guard let args else { return text }
    if let refusal = AlwaysRefusal(args: args) { return refusal.words(strings) }
    if let refusal = BackendRefusal(args: args) { return refusal.words(strings) }
    if args["reason"] == "temporaryChatCannotGoOn" { return strings.temporaryChatCannotGoOn }
    if let earlier = EarlierMessages(args: args) { return earlier.goesTo(strings) }
    guard args["reason"] == "fileRefused" else { return text }
    return fileRefusal(args["refusal"] ?? "", name: args["name"], limit: args["limit"].flatMap(Int.init)) ?? text
  }

  /// Why a file was not taken, by the core's `FileRefusalReason`; nil for a
  /// reason this build does not know.
  public func fileRefusal(_ reason: String, name: String? = nil, limit: Int? = nil) -> String? {
    let name = name ?? strings.attachmentLabel
    let limit = limit ?? 0
    switch reason {
    case "imagesNotTaken": return strings.fileRefusalImagesNotTaken
    case "modelReadsNoImages": return strings.fileRefusalModelReadsNoImages
    case "imageModelTakesNoImages": return strings.fileRefusalImageModelTakesNoImages
    case "pictureNeedsWords": return strings.fileRefusalPictureNeedsWords
    case "pdfNotTaken": return strings.fileRefusalPdfNotTaken
    case "tooManyImages": return strings.fileRefusalTooManyImages(count: limit)
    case "tooManyFiles": return strings.fileRefusalTooManyFiles(count: limit)
    case "tooLargeTogether": return strings.fileRefusalTooLargeTogether(size: limit)
    case "fileTooLarge": return strings.fileRefusalFileTooLarge(name: name, size: limit)
    case "fileUnreadable": return strings.fileRefusalFileUnreadable(name: name)
    case "fileEmpty": return strings.fileRefusalFileEmpty(name: name)
    case "fileUnsupported": return strings.fileRefusalFileUnsupported(name: name)
    case "tooManyPages": return strings.fileRefusalTooManyPages(name: name, pages: limit)
    case "unpacksTooLarge": return strings.fileRefusalUnpacksTooLarge(name: name, size: limit)
    case "notUtf8": return strings.fileRefusalNotUtf8(name: name)
    case "fileLocked": return strings.fileRefusalFileLocked(name: name)
    case "tooMuchText": return strings.fileRefusalTooMuchText
    case "tooMuchChatPdfText": return strings.fileRefusalTooMuchChatPdfText
    case "attachedElsewhere": return strings.fileRefusalAttachedElsewhere
    case "attachedForAnotherModel": return strings.fileRefusalAttachedForAnotherModel(name: name)
    case "notSentWithEdit": return strings.fileRefusalNotSentWithEdit(name: name)
    case "uploadsNotAllowed": return strings.fileRefusalUploadsNotAllowed
    case "notRegenerated": return strings.fileRefusalNotRegenerated
    default: return nil
    }
  }

  /// A block's one-line row.
  public func title(_ block: MessageBlockDto) -> String {
    switch block.kind {
    case .reasoning:
      switch block.title {
      case .thinking: return strings.thinking
      case .thoughtFor: return strings.thoughtForDuration(duration: duration(max(block.durationSeconds ?? 0, 0)))
      case .summary:
        let summary = block.summary?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return summary.isEmpty ? strings.thoughts : summary
      case .thoughts, .unknown, nil:
        return block.pending == true ? strings.thinking : strings.thoughts
      }
    case .toolCalls:
      let calls = block.calls ?? []
      let running = calls.contains { $0.pending || !$0.done }
      if calls.count == 1, let call = calls.first {
        let name = toolName(call)
        if let label = call.label, !label.isEmpty { return label }
        return running ? strings.toolCallRunning(name: name) : strings.toolCallUsed(name: name)
      }
      let names = calls.map(toolName).joined(separator: ", ")
      return running
        ? strings.markdownDetailsGroupPendingTitle(summary: names)
        : strings.markdownDetailsGroupCompleteTitle(summary: names)
    case .details:
      if let line = ServerWrittenRows.line(block, strings) { return line }
      let summary = block.summary?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      return summary.isEmpty ? strings.markdownDetailsUntitled : summary
    case .status:
      if let summary = block.summary, !summary.isEmpty {
        return block.pending == true
          ? strings.markdownDetailsGroupPendingTitle(summary: summary)
          : strings.markdownDetailsGroupCompleteTitle(summary: summary)
      }
      return block.statuses?.last.map(status) ?? ""
    case .codeInterpreter: return strings.codeInterpreter
    case .codeExecution:
      let name = block.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      return name.isEmpty ? strings.codeExecutionTitle : name
    case .error: return error(block)
    case .compaction:
      if block.isError == true { return strings.contextCompactionFailed }
      return block.pending == true ? strings.compactingContext : strings.contextCompacted
    default: return ""
    }
  }

  /// A status line: the core's own in the app's language, else the server's
  /// words.
  func status(_ line: MessageStatusDto) -> String {
    switch line.phrase {
    case .knowledgeSearch: line.query.map { strings.chatStatusSearchingKnowledge(query: $0) } ?? line.description
    case .searching: strings.chatStatusSearching
    case .querying: strings.chatStatusQuerying
    case .sourcesRetrieved: line.count.map { strings.chatStatusSources(count: $0) } ?? line.description
    case .processing: strings.chatStatusProcessing
    default: line.description
    }
  }

  /// A block's body when open and not markdown: plain text in a monospace
  /// box.
  public func body(_ block: MessageBlockDto) -> String {
    switch block.kind {
    case .toolCalls:
      return (block.calls ?? []).map { call in
        var lines = [toolName(call)]
        if !call.arguments.isEmpty { lines.append("\(strings.toolCallInput): \(call.arguments)") }
        if !call.result.isEmpty { lines.append("\(strings.output): \(call.result)") }
        return lines.joined(separator: "\n")
      }.joined(separator: "\n\n")
    case .status:
      return (block.statuses ?? []).map(status).joined(separator: "\n")
    case .codeInterpreter, .codeExecution:
      var parts = [block.code ?? ""]
      if let output = block.output, !output.isEmpty { parts.append("\(strings.output):\n\(output)") }
      if let error = block.error, !error.isEmpty { parts.append(error) }
      return parts.filter { !$0.isEmpty }.joined(separator: "\n\n")
    default:
      return ""
    }
  }

  /// What an opened command's row shows: its output as written, or that it
  /// printed nothing.
  public func processOutput(_ block: MessageBlockDto) -> String {
    let output = block.body ?? ""
    return output.isEmpty ? strings.commandNoOutput : output
  }

  /// What an error row says: the app's words for a failure the services
  /// recognised (`MessageBlockDto.type`, from the core's
  /// `assistantErrorWording`), else the error's own, else a fixed sentence.
  public func error(_ block: MessageBlockDto) -> String {
    switch block.type {
    case "directToolsUnsupported": return strings.directModelToolsUnsupported
    case "heldReplyStillRunning": return strings.heldReplyStillRunning
    case "messageNotSent": return strings.channelSendError
    case "settingsUnread": return strings.settingsUnread
    case "tailscaleAlwaysNotConnected": return strings.tailscaleAlwaysNotConnected
    case "tailscaleAlwaysNotInBuild": return strings.tailscaleAlwaysNotInBuild
    case "tailscaleAlwaysNoRoute": return strings.tailscaleAlwaysNoRoute
    case "tailscaleNotAllowed": return strings.tailscaleNotAllowed
    case "savedServersUnread": return strings.savedServersUnread
    case "tetherInterrupted": return strings.tetherRelayInterrupted
    case "tetherUnavailable": return strings.tetherRelayUnavailable
    case "tetherBusy": return strings.tetherRelayBusy
    default:
      // A file the message's model did not take.
      if let refused = block.type.flatMap({ fileRefusal($0, name: block.errorName, limit: block.errorLimit) }) {
        return refused
      }
      let text = block.error?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      return text.isEmpty ? strings.errorMessage : text
    }
  }

  /// A queued answer's title and line, in Flutter's banner's words: never
  /// the request's own error text, but why it failed when `errorType` names
  /// it, a waiting one's last try too. A waiting one whose server is set to
  /// Always, or takes messages at its `https` address only, or behind a proxy
  /// that asks for its sign-in, says that (the
  /// core's `queuedCard`, held to `queued_card.json`). No line once the message
  /// it follows is gone, as the line names Retry.
  public func queued(_ queued: QueuedCompletionDto) -> (title: String, line: String?) {
    let failed = queued.failed || queued.parentGone
    let proxy = queued.errorType == "proxySignIn" && !failed && queued.alwaysRefused == nil
    let offline = queued.offline && !proxy
    let title =
      failed
      ? strings.chatQueuedFailedTitle : offline ? strings.chatQueuedOfflineTitle : strings.chatQueuedPendingTitle
    let refused = failed ? nil : AlwaysRefusal(reason: queued.alwaysRefused)
    let line =
      if let refused {
        refused.words(strings)
      } else if proxy {
        strings.proxySignInEnded
      } else if queued.offline && !failed {
        strings.chatQueuedOfflineMessage
      } else if queued.errorType == "httpsOnly" && !failed {
        strings.serverTakesHttpsOnly
      } else if queued.errorType == "settingsUnread" {
        strings.settingsUnread
      } else {
        failed ? strings.chatQueuedFailedMessage : strings.chatQueuedPendingMessage
      }
    return (title, queued.parentGone ? nil : line)
  }

  /// A step-aside row's name.
  public func aside(_ aside: TranscriptRow.Aside) -> String {
    switch aside {
    case .mcpApp(let tool): tool.isEmpty ? strings.embedPreviewTitle : tool
    }
  }

  /// A Compare Models column's segment: its model, numbered when another
  /// column shares the name, then how it stands, as Flutter's tab says it.
  public func column(_ column: TranscriptColumns.Column, of columns: [TranscriptColumns.Column]) -> String {
    let shared = columns.filter { $0.name == column.name }.count > 1
    let name =
      column.name.isEmpty
      ? strings.chatComparisonSlotLabel(model: strings.chatComparisonUnnamedModel, number: column.number)
      : shared ? strings.chatComparisonSlotLabel(model: column.name, number: column.number) : column.name
    switch column.status {
    case .responding: return "\(name) · \(strings.chatComparisonSlotResponding)"
    case .failed: return "\(name) · \(strings.chatComparisonSlotFailed)"
    case nil: return name
    }
  }

  private func toolName(_ call: ToolCallDto) -> String {
    call.name.isEmpty ? strings.markdownDetailsGroupUnnamedTool : call.name
  }

  private func duration(_ seconds: Int) -> String {
    seconds < 60
      ? strings.thinkingElapsedSeconds(seconds: seconds)
      : strings.thinkingElapsedMinutes(minutes: seconds / 60, seconds: String(seconds % 60))
  }
}
