import 'package:checks/checks.dart';
import 'package:conduit_core/features/direct_connections/direct_connections.dart';
import 'package:conduit_core/features/hermes/services/hermes_run_transport.dart'
    show kHermesTransport;
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/providers/account_change_chats.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show activeConversationProvider;
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

/// An answer: the mark of how it came, if it has one, and the marks of the
/// earlier versions kept of it.
typedef _Answer = (String?, List<String?>);

/// Whose an open temporary chat is, which a model of this device answered in
/// last: an account change closes the account's, and leaves the device's.
void main() {
  // A server may name its own model in the form of this device's.
  final model = DirectModelId.encode('shed', 'finch');

  Conversation chat(List<_Answer> answers) => Conversation(
    id: 'local:0b6f2c1e-6a53-4f0e-8f55-3c1f6f1f7f10',
    title: 'Herons',
    createdAt: DateTime.utc(2026),
    updatedAt: DateTime.utc(2026),
    metadata: const {'backend': kDirectTransport},
    messages: [
      for (final (index, (transport, versions)) in answers.indexed) ...[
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
          model: model,
          metadata: {'transport': ?transport},
          versions: [
            for (final (kept, transport) in versions.indexed)
              ChatMessageVersion(
                id: 'a$index-$kept',
                content: 'One.',
                timestamp: DateTime.utc(2026),
                model: model,
                transport: transport,
              ),
          ],
        ),
      ],
    ],
  );

  const _Answer direct = (kDirectTransport, []);
  const _Answer server = ('taskSocket', []);
  const _Answer unmarked = (null, []);
  for (final (what, answers, owner) in <(String, List<_Answer>, ChatOwner)>[
    ('nothing yet', [], ChatOwner.device),
    ('Direct', [direct], ChatOwner.device),
    ('Direct, then Hermes', [direct, (kHermesTransport, [])], ChatOwner.device),
    ('Open WebUI', [server], ChatOwner.openWebUi),
    ('Open WebUI, then Direct', [server, direct], ChatOwner.openWebUi),
    ('Direct, then Open WebUI', [direct, server], ChatOwner.openWebUi),
    (
      'one with no mark, whatever its model is called',
      [direct, unmarked],
      ChatOwner.openWebUi,
    ),
    (
      'Direct, over a version from Open WebUI',
      [
        (kDirectTransport, ['taskSocket']),
      ],
      ChatOwner.openWebUi,
    ),
    (
      'Direct, over a version with no mark',
      [
        (kDirectTransport, [null]),
      ],
      ChatOwner.openWebUi,
    ),
    (
      'Direct, over versions from this device',
      [
        (kDirectTransport, [kDirectTransport, kHermesTransport]),
      ],
      ChatOwner.device,
    ),
  ]) {
    test('answered by $what: the ${owner.name}\'s', () {
      check(chatOwnerOf(chat(answers))).equals(owner);
    });
  }

  for (final (what, answers, left, owner)
      in <(String, List<_Answer>, List<_Answer>, ChatOwner)>[
        ('Open WebUI\'s deleted', [server, direct], [direct], .openWebUi),
        ('all deleted', [server, direct], [], .openWebUi),
        ('Direct\'s deleted', [direct], [], .device),
      ]) {
    test('open, with $what: the ${owner.name}\'s', () {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      final open = container.read(activeConversationProvider.notifier)
        ..set(chat(answers))
        ..set(chat(left));
      Conversation shown() => container.read(activeConversationProvider)!;
      check(chatOwnerOf(shown())).equals(owner);

      // Whatever is said or changed in it later.
      open
        ..set(shown().copyWith(title: 'Egrets'))
        ..set(chat([direct]));
      check(chatOwnerOf(shown())).equals(owner);

      // Not the chat opened next.
      open.set(chat([direct]).copyWith(id: 'local:next'));
      check(chatOwnerOf(shown())).equals(ChatOwner.device);
    });
  }
}
