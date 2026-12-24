import 'package:checks/checks.dart';
import 'package:conduit_core/features/direct_connections/direct_connections.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart'
    show kHermesDefaultModelId;
import 'package:conduit_core/features/hermes/services/hermes_run_transport.dart'
    show kHermesTransport;
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/providers/account_change_chats.dart';
import 'package:test/test.dart';

/// An answer: how it came, if that is known, its model, and the models of the
/// earlier versions kept of it.
typedef _Answer = (String?, String?, List<String?>);

/// Whose an open temporary chat is, which a model of this device answered in
/// last: an account change closes the account's, and leaves the device's.
void main() {
  // No connection is set up here: an id is judged by its form alone.
  final direct = DirectModelId.encode('shed', 'finch');
  final apple = DirectModelId.encode(
    kAppleOnDeviceProfileId,
    kAppleOnDeviceRemoteModelId,
  );
  // A Direct connection set up in Open WebUI, which its server asks.
  final serversOwn = DirectModelId.encode('owui_5f1c', 'finch');
  const server = 'harbor-model';

  Conversation chat(List<_Answer> answers) => Conversation(
    id: 'local:0b6f2c1e-6a53-4f0e-8f55-3c1f6f1f7f10',
    title: 'Herons',
    createdAt: DateTime.utc(2026),
    updatedAt: DateTime.utc(2026),
    metadata: const {'backend': kDirectTransport},
    messages: [
      for (final (index, (transport, model, versions)) in answers.indexed) ...[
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
            for (final (kept, model) in versions.indexed)
              ChatMessageVersion(
                id: 'a$index-$kept',
                content: 'One.',
                timestamp: DateTime.utc(2026),
                model: model,
              ),
          ],
        ),
      ],
    ],
  );

  final _Answer fromDirect = (kDirectTransport, direct, const []);
  final _Answer fromServer = ('taskSocket', server, const []);
  for (final (what, answers, owner) in <(String, List<_Answer>, ChatOwner)>[
    ('no answer yet', [], ChatOwner.openWebUi),
    ('Direct', [fromDirect], ChatOwner.device),
    ('Apple', [(kDirectTransport, apple, [])], ChatOwner.device),
    (
      'Direct, then Hermes',
      [fromDirect, (kHermesTransport, kHermesDefaultModelId, [])],
      ChatOwner.device,
    ),
    ('Open WebUI', [fromServer], ChatOwner.openWebUi),
    ('Open WebUI, then Direct', [fromServer, fromDirect], ChatOwner.openWebUi),
    ('Direct, then Open WebUI', [fromDirect, fromServer], ChatOwner.openWebUi),
    (
      'a Direct connection of the account',
      [('taskSocket', serversOwn, [])],
      ChatOwner.openWebUi,
    ),
    (
      'an Open WebUI answer that failed with no mark',
      [fromDirect, (null, server, [])],
      ChatOwner.openWebUi,
    ),
    (
      'an answer with neither a mark nor a model',
      [fromDirect, (null, null, [])],
      ChatOwner.openWebUi,
    ),
    (
      'an answer of this device with no mark',
      [(null, direct, [])],
      ChatOwner.device,
    ),
    (
      'an Open WebUI answer given back when a Direct one failed',
      [(kDirectTransport, server, [])],
      ChatOwner.openWebUi,
    ),
    (
      'Direct, over a version from Open WebUI',
      [
        (kDirectTransport, direct, [server]),
      ],
      ChatOwner.openWebUi,
    ),
    (
      'Direct, over a version from a Direct connection of the account',
      [
        (kDirectTransport, direct, [serversOwn]),
      ],
      ChatOwner.openWebUi,
    ),
    (
      'Direct, over versions from this device',
      [
        (kDirectTransport, direct, [apple, kHermesDefaultModelId]),
      ],
      ChatOwner.device,
    ),
  ]) {
    test('answered by $what: the ${owner.name}\'s', () {
      check(chatOwnerOf(chat(answers))).equals(owner);
    });
  }
}
