// Where a Hermes model's files may go. A chat other than a Hermes session's
// is stored on its server (Open WebUI, or any other), its messages' files
// with it: the bytes, a data URL, a document's text. So a file attached for
// a Hermes model goes only into a Hermes chat of its own. The phone, the
// desktop daemon's services and the composers all ask here.
import 'package:conduit_core/features/chat/attachments/other_model_files.dart'
    show isPictureOfAnotherChat, refuseOtherModelFiles;
import 'package:conduit_core/features/chat/providers/attached_files_provider.dart';
import 'package:conduit_core/features/hermes/services/hermes_session_provenance.dart'
    show kHermesSessionConversationIdPrefix;

/// What the user is told when files go to a Hermes model in a chat that is
/// not a Hermes chat of its own ([HermesFilesRefusal.notItsOwnChat]).
const String kHermesFilesOnlyInHermesChatsMessage =
    'Hermes takes files only in its own chats.';

/// What the user is told when files prepared for Hermes go to another model
/// ([HermesFilesRefusal.notAHermesModel]).
const String kHermesFilesOnlyForHermesModelsMessage =
    'Files added for Hermes go only to Hermes. Choose a Hermes model, or '
    'remove them.';

/// Whether a message to a Hermes model may carry files in the chat
/// [chatId]: a Hermes session's own chat, or a chat not made yet (a Hermes
/// turn makes it one). Any other chat is kept by its server.
bool hermesFilesAllowedInChat(String? chatId) =>
    chatId == null || chatId.startsWith(kHermesSessionConversationIdPrefix);

/// Why a Hermes model's files were refused.
enum HermesFilesRefusal {
  /// Files for a Hermes model in a chat that is not a Hermes chat of its own
  /// ([hermesFilesAllowedInChat]).
  notItsOwnChat,

  /// Files prepared for Hermes ([markHermesFile]) in a message to another
  /// model, a comparison included.
  notAHermesModel,
}

/// A Hermes model's files refused, for [reason]. Thrown before anything of
/// the files is read, stored or sent.
final class HermesFilesRefusedException implements Exception {
  const HermesFilesRefusedException(this.reason);

  final HermesFilesRefusal reason;

  @override
  String toString() => switch (reason) {
    HermesFilesRefusal.notItsOwnChat => kHermesFilesOnlyInHermesChatsMessage,
    HermesFilesRefusal.notAHermesModel =>
      kHermesFilesOnlyForHermesModelsMessage,
  };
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
/// chats, and a file prepared for Hermes in a message to another model. Nor
/// does Hermes get a picture added in another chat for a model on this device.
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
      throw const HermesFilesRefusedException(HermesFilesRefusal.notItsOwnChat);
    }
    refuseOtherModelFiles(
      ids,
      taken: (id) => !isPictureOfAnotherChat(id, states),
      states: states,
    );
    return;
  }
  if (states.any(
    (state) => isHermesFile(state) && ids.contains(state.fileId),
  )) {
    throw const HermesFilesRefusedException(HermesFilesRefusal.notAHermesModel);
  }
}
