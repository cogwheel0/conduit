import 'package:conduit_core/features/direct_connections/services/direct_chat_bridge.dart'
    show kDirectTransport;
import 'package:conduit_core/features/direct_connections/services/direct_model_registry.dart'
    show DirectModelId;
import 'package:conduit_core/features/direct_connections/services/openwebui_direct_connection_store.dart'
    show kOpenWebUiProfileIdPrefix;
import 'package:conduit_core/features/hermes/models/hermes_model.dart'
    show kHermesModelIdPrefix;
import 'package:conduit_core/features/hermes/services/hermes_run_transport.dart'
    show kHermesTransport;
import 'package:conduit_core/models/chat_message.dart';

/// Whether the temporary chat [messages] is this device's: every answer in it,
/// and every earlier version kept of one, is known to be from a Direct
/// connection of the device, an Apple model or Hermes. Any other may be from
/// the account's server, one that failed before it was marked included, and
/// makes the chat the account's: it closes with the account's session. So does
/// a chat with no answer yet.
///
/// A doubt costs a temporary chat at sign-out. It never leaves an account's
/// answer readable after it.
bool temporaryChatIsTheDevices(Iterable<ChatMessage> messages) {
  final answers = messages.where((message) => message.role == 'assistant');
  return answers.isNotEmpty &&
      answers.every(
        (answer) =>
            _isTheDevices(answer.metadata?['transport'], answer.model) &&
            // A version keeps its model, not how it came.
            answer.versions.every(
              (version) => _isTheDevices(null, version.model),
            ),
      );
}

bool _isTheDevices(Object? transport, String? modelId) => switch (transport) {
  kHermesTransport => true,
  // The mark of a turn that failed can be on the answer it gave back.
  kDirectTransport => modelId == null || _isMadeHere(modelId),
  null => modelId != null && _isMadeHere(modelId),
  _ => false,
};

/// Whether [modelId] has the form only this device gives a model. The
/// connection is not looked up: it may have been removed since. One set up in
/// Open WebUI answers through the account's server.
bool _isMadeHere(String modelId) {
  if (modelId.startsWith(kHermesModelIdPrefix)) return true;
  final direct = DirectModelId.decode(modelId);
  return direct != null &&
      !direct.profileId.startsWith(kOpenWebUiProfileIdPrefix);
}
