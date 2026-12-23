import 'package:checks/checks.dart';
import 'package:conduit_core/features/direct_connections/direct_connections.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/providers/account_change_chats.dart';
import 'package:test/test.dart';

/// Whose an open temporary chat is, which a model of this device answered in
/// last: an account change closes the account's, and leaves the device's.
void main() {
  Conversation answeredBy(List<String?> transports) => Conversation(
    id: 'local:0b6f2c1e-6a53-4f0e-8f55-3c1f6f1f7f10',
    title: 'Herons',
    createdAt: DateTime.utc(2026),
    updatedAt: DateTime.utc(2026),
    metadata: const {'backend': kDirectTransport},
    messages: [
      for (final (index, transport) in transports.indexed) ...[
        ChatMessage(
          id: 'q$index',
          role: 'user',
          content: 'Any herons?',
          timestamp: DateTime.utc(2026),
        ),
        ChatMessage(
          id: 'a$index',
          role: 'assistant',
          content: 'Two.',
          timestamp: DateTime.utc(2026),
          metadata: {'transport': ?transport},
        ),
      ],
    ],
  );

  for (final (transports, owner) in <(List<String?>, ChatOwner)>[
    ([], ChatOwner.device),
    ([kDirectTransport, kDirectTransport], ChatOwner.device),
    ([kDirectTransport, 'taskSocket'], ChatOwner.openWebUi),
    (['taskSocket', kDirectTransport], ChatOwner.openWebUi),
    // No server took this one's request.
    ([null, kDirectTransport], ChatOwner.device),
  ]) {
    test('answered over $transports, it is the ${owner.name}\'s', () {
      check(chatOwnerOf(answeredBy(transports))).equals(owner);
    });
  }
}
