import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show
        captureChatMutationOwner,
        exportOpenWebUiChat,
        exportOpenWebUiChatTranscript,
        exportReadableChat,
        hasReadableExport;
import 'package:conduit_core/features/chat/utils/chat_export_file_name.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:riverpod/riverpod.dart';

/// [conversation] as the file [request] asks for, read from its stored copy
/// and named with [now]. A Direct, Apple or LibreChat model's chat has the
/// Markdown alone. Throws a `ChatBranchException` when it can't be read.
Future<ChatExportFile> exportedChat(
  ProviderContainer container,
  Conversation conversation,
  ExportChat request,
  DateTime now,
) async {
  final markdownOnly = hasReadableExport(conversation);
  if (request.format == ChatExportFormat.markdown) {
    return ChatExportFile(
      fileName: chatExportFileName(conversation.title, now, 'md'),
      content: markdownOnly
          ? await exportReadableChat(
              container,
              conversation: conversation,
              thinking: request.thinking,
            )
          : await exportOpenWebUiChatTranscript(
              container,
              conversation: conversation,
              owner: captureChatMutationOwner(container, conversation),
              thinking: request.thinking,
            ),
      mimeType: 'text/markdown',
    );
  }
  if (markdownOnly) {
    throw const RpcError(
      code: ConduitErrorCodes.unsupported,
      debugMessage: 'only an Open WebUI chat has a backup',
    );
  }
  final export = await exportOpenWebUiChat(
    container,
    conversation: conversation,
    owner: captureChatMutationOwner(container, conversation),
  );
  return ChatExportFile(
    fileName: chatExportFileName(
      export.title.isEmpty ? conversation.title : export.title,
      now,
      'json',
    ),
    content: export.toJson(),
    mimeType: 'application/json',
    hasUnsyncedChanges: export.hasUnsyncedChanges,
  );
}
