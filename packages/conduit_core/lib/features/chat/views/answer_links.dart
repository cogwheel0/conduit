import 'package:conduit_core/features/direct_connections/services/direct_model_registry.dart'
    show kDirectModelIdPrefix;
import 'package:conduit_core/features/hermes/models/hermes_model.dart'
    show kHermesModelIdPrefix;
import 'package:conduit_core/features/hermes/services/hermes_run_transport.dart'
    show kHermesTransport;
import 'package:conduit_core/features/direct_connections/services/direct_chat_bridge.dart'
    show kDirectTransport;
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/providers/account_change_chats.dart';

/// Whether the links in an answer of [chat] are its Open WebUI server's, so
/// that one to a file there (`openWebUiLinkedFileId`) opens that file.
///
/// Decided by the answer shown: [message] itself, or its version at
/// [versionIndex], which another model can have written. An account also
/// keeps chats that a Direct model or a Hermes agent answered; their words
/// name nothing on its server.
bool answerLinksAreOpenWebUi(
  Conversation? chat,
  ChatMessage message, {
  int versionIndex = -1,
}) {
  if (chatOwnerOf(chat) != ChatOwner.openWebUi) return false;
  final isVersion = versionIndex >= 0 && versionIndex < message.versions.length;
  // A version keeps no transport, only its model.
  final transport = isVersion ? null : message.metadata?['transport'];
  if (transport == kHermesTransport || transport == kDirectTransport) {
    return false;
  }
  final model =
      (isVersion ? message.versions[versionIndex].model : message.model) ?? '';
  return !model.startsWith(kDirectModelIdPrefix) &&
      !model.startsWith(kHermesModelIdPrefix);
}
