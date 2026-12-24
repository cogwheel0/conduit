import ConduitProtocol

extension TranscriptModel {
  /// Whether a row on screen draws `file`: a question, or the answer or
  /// version its row shows now.
  func draws(_ file: ChatFileWay) -> Bool {
    rows.contains { row in
      let drawn = row.parts.flatMap { part -> [ChatFileDto] in
        guard case .block(let block) = part, block.kind == .files else { return [] }
        return block.files ?? []
      }
      return (row.files + drawn).contains { ChatFileWay($0) == file }
    }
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
