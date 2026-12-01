// Where a Hermes model's files may go. A chat other than a Hermes session's
// is stored on its server (Open WebUI, or any other), its messages' files
// with it: the bytes, a data URL, a document's text. So a file attached for
// a Hermes model goes only into a Hermes chat of its own. The phone, the
// desktop daemon's services and the composers all ask here.
import 'package:conduit_core/features/chat/providers/attached_files_provider.dart';
import 'package:conduit_core/features/hermes/services/hermes_session_provenance.dart'
    show kHermesSessionConversationIdPrefix;

/// What the user is told when a Hermes model's files are refused here.
const String kHermesFilesOnlyInHermesChatsMessage =
    'Hermes takes files only in its own chats.';

/// Whether a message to a Hermes model may carry files in the chat
/// [chatId]: a Hermes session's own chat, or a chat not made yet (a Hermes
/// turn makes it one). Any other chat is kept by its server.
bool hermesFilesAllowedInChat(String? chatId) =>
    chatId == null || chatId.startsWith(kHermesSessionConversationIdPrefix);

/// A Hermes model's files refused in a chat that is not a Hermes chat of
/// its own ([hermesFilesAllowedInChat]), or sent to another model. Thrown
/// before anything of the files is read, stored or sent.
final class HermesFilesOnlyInHermesChatsException implements Exception {
  const HermesFilesOnlyInHermesChatsException();

  @override
  String toString() => kHermesFilesOnlyInHermesChatsMessage;
}

final Expando<bool> _hermesFiles = Expando<bool>('hermesFile');

/// Marks [state] as a file prepared for a Hermes model (a data URL, or a
/// document read on the device), which goes to Hermes or nowhere.
FileUploadState markHermesFile(FileUploadState state) {
  _hermesFiles[state] = true;
  return state;
}

/// Whether [state] was prepared for a Hermes model ([markHermesFile]).
bool isHermesFile(FileUploadState state) => _hermesFiles[state] == true;

/// Refuses a message whose files would reach a chat stored on a server
/// from a Hermes model: any file in a message to Hermes outside its own
/// chats, and a file prepared for Hermes in a message to another model.
/// [toHermes] is false for a comparison, which never runs on Hermes.
void ensureHermesFilesStayInHermesChats({
  required bool toHermes,
  required String? chatId,
  required Iterable<String>? attachmentIds,
  required Iterable<FileUploadState> states,
}) {
  final ids = attachmentIds?.toSet() ?? const <String>{};
  if (ids.isEmpty) return;
  if (toHermes) {
    if (!hermesFilesAllowedInChat(chatId)) {
      throw const HermesFilesOnlyInHermesChatsException();
    }
    return;
  }
  if (states.any(
    (state) => isHermesFile(state) && ids.contains(state.fileId),
  )) {
    throw const HermesFilesOnlyInHermesChatsException();
  }
}
