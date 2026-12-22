import ConduitProtocol

extension TranscriptModel {
  /// The core's `isChatStreamingProvider`: one of the replies after the
  /// last question still streams, or, behind answers that only wait to be
  /// sent, one of those before; or an answer streams here.
  static func answering(_ stored: [ChatMessageDto], live: [String: Live]) -> Bool {
    if live.values.contains(where: { !$0.ended }) { return true }
    var waits = false
    for message in stored.reversed() {
      if message.role == "assistant" {
        if message.streaming { return true }
        waits = waits || message.queued != nil
      } else {
        guard waits else { return false }
        waits = false
      }
    }
    return false
  }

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
