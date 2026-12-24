import ConduitProtocol

extension TranscriptModel {
  /// The model of the answer row `id` shows, or of the version chosen.
  func shownModel(_ id: String) -> String? {
    stored.first { $0.id == id }.flatMap { Shown($0, version: activeVersions[id]).model } ?? live[id]?.model
  }

  /// Which of its answers row `id` shows: another once one is chosen, or a
  /// new one came.
  func shownAnswer(_ id: String) -> [Int] {
    [activeVersions[id] ?? -1, stored.first { $0.id == id }?.versions.count ?? 0]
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
