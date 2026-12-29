import 'package:freezed_annotation/freezed_annotation.dart';

part 'chat_export.freezed.dart';
part 'chat_export.g.dart';

/// What `chats.export` writes.
enum ChatExportFormat {
  /// The whole chat, every branch, as the JSON Open WebUI imports.
  json,

  /// The branch the transcript shows, as readable Markdown.
  markdown,
}

/// Params for `chats.export`.
@freezed
abstract class ExportChat with _$ExportChat {
  const factory ExportChat({
    required String chatId,
    required ChatExportFormat format,

    /// Whether a Markdown transcript has what the models wrote before their
    /// answers. A JSON backup always does.
    @Default(true) bool thinking,
  }) = _ExportChat;

  factory ExportChat.fromJson(Map<String, dynamic> json) =>
      _$ExportChatFromJson(json);
}

/// Reply to `chats.export`: the file to save, read from the chat's stored
/// copy. The window asks where to save it.
@freezed
abstract class ChatExportFile with _$ChatExportFile {
  const factory ChatExportFile({
    /// The name the save panel suggests: the title, then a stamp.
    required String fileName,
    required String content,
    required String mimeType,

    /// Edits made here that have not reached the server yet are in it.
    @Default(false) bool hasUnsyncedChanges,
  }) = _ChatExportFile;

  factory ChatExportFile.fromJson(Map<String, dynamic> json) =>
      _$ChatExportFileFromJson(json);
}
