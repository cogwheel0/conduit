import 'package:conduit_core/features/direct_connections/services/direct_chat_bridge.dart'
    show kDirectTransport;
import 'package:conduit_core/features/hermes/services/hermes_run_transport.dart'
    show kHermesTransport;
import 'package:conduit_core/models/chat_message.dart';

/// Whether the temporary chat [messages] is this device's: every answer in it,
/// and every earlier version kept of one, has the mark this device gives an
/// answer it asks a Direct connection, an Apple model or Hermes for. Any other
/// is the account's, one with no mark included, and makes the chat the
/// account's: it closes with the account's session. So does a chat with no
/// answer yet.
///
/// A model's id proves nothing: a server may name its own as this device does.
/// A doubt costs a temporary chat at sign-out. It never leaves an account's
/// answer readable after it.
bool temporaryChatIsTheDevices(Iterable<ChatMessage> messages) {
  final answers = messages.where((message) => message.role == 'assistant');
  return answers.isNotEmpty &&
      answers.every(
        (answer) =>
            _isTheDevices(answer.metadata?['transport']) &&
            answer.versions.every(
              (version) => _isTheDevices(version.transport),
            ),
      );
}

bool _isTheDevices(Object? transport) =>
    transport == kDirectTransport || transport == kHermesTransport;
