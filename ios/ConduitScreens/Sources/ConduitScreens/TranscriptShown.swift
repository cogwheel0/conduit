import ConduitProtocol

extension TranscriptModel {
  /// The core's `isChatStreamingProvider`: a stored reply is being written,
  /// wherever it stands (the core says which, `answersBeingWritten`), or an
  /// answer streams here.
  static func answering(_ stored: [ChatMessageDto], live: [String: Live]) -> Bool {
    live.values.contains { !$0.ended } || stored.contains { $0.streaming }
  }

  /// The core's `isChatAnswerOwedProvider`: an answer runs, or waits to be
  /// sent, a comparison's columns among them (`answer_owed.json`). `writing`
  /// is what the app says of a reply being written in this chat, by the same
  /// rule as `answering`. Without it, the stored flags stand in, less those
  /// of an answer seen to end here: a chat cut short can keep one for ever.
  static func owed(_ stored: [ChatMessageDto], live: [String: Live], writing: Bool?) -> Bool {
    if live.values.contains(where: { !$0.ended }) || stored.contains(where: { $0.queued != nil }) { return true }
    if let writing { return writing }
    func runs(_ id: String, _ streaming: Bool) -> Bool { streaming && live[id]?.ended != true }
    return stored.contains { answer in
      runs(answer.id, answer.streaming) || answer.versions.contains { runs($0.id, $0.streaming) }
    }
  }

  /// What the app says of a reply being written in this chat.
  var toldAnswering: Bool? { messageFacts.chatId == chatId ? messageFacts.answering : nil }

  /// No reply is being written, whatever the stored copy says: one cut short,
  /// by a restart say, can keep its mark for ever.
  var cutShort: Bool { toldAnswering == false && !live.values.contains { !$0.ended } }

  /// What an answer shows: the message, or the version chosen.
  struct Shown {
    var blocks: [MessageBlockDto]
    var content: String
    var model: String?
    var modelName: String?
    var sources: [ChatSourceDto]
    var streaming: Bool
    var usage: ChatUsageDto?
    /// Waiting in the offline queue: its notice is its only status.
    var queued = false
    /// One of its versions is shown, not the message itself.
    var isVersion = false

    init(_ message: ChatMessageDto, version: Int?) {
      if let version, message.versions.indices.contains(version) {
        let shown = message.versions[version]
        isVersion = true
        blocks = shown.blocks
        content = shown.content
        model = shown.model
        modelName = shown.modelName
        sources = shown.sources
        streaming = shown.streaming
        usage = shown.usage
      } else {
        blocks = message.blocks
        content = message.content
        model = message.model
        modelName = message.modelName
        sources = message.sources
        streaming = message.streaming
        usage = message.usage
        queued = message.queued != nil
      }
      if blocks.isEmpty, !content.isEmpty { blocks = [MessageBlockDto(kind: .text, markdown: content)] }
    }

    var followUps: [String] {
      blocks.first { $0.kind == .followUps }?.followUps ?? []
    }
  }
}
