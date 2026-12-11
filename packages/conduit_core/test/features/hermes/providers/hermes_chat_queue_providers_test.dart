import 'package:checks/checks.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/features/hermes/providers/hermes_chat_queue_providers.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_session_provenance.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

/// Which open chats show a Hermes gateway's queue: a Hermes chat sent to a
/// Desktop Gateway, and no other backend's.
void main() {
  Conversation chat({bool native = true}) {
    final conversation = Conversation(
      id: 'local:hermes_stored-1',
      title: 'Weekend plan',
      createdAt: DateTime.utc(2026, 12, 1),
      updatedAt: DateTime.utc(2026, 12, 1),
      metadata: const {'hermesSessionId': 'stored-1'},
    );
    return native ? markNativeHermesConversation(conversation) : conversation;
  }

  String? openQueueId({
    required Model model,
    required HermesBackendMode mode,
    required Conversation conversation,
  }) {
    final container = ProviderContainer(
      overrides: [
        selectedModelProvider.overrideWithValue(model),
        hermesConfigProvider.overrideWith(() => _Config(mode)),
      ],
    );
    addTearDown(container.dispose);
    container.read(activeConversationProvider.notifier).set(conversation);
    return container.read(hermesOpenChatQueueIdProvider);
  }

  test('a Hermes chat on a Desktop Gateway shows its session\'s queue', () {
    check(
      openQueueId(
        model: hermesSyntheticModel(),
        mode: HermesBackendMode.desktopGateway,
        conversation: chat(),
      ),
    ).equals('stored-1');
  });

  test('a Hermes API server chat shows none', () {
    check(
      openQueueId(
        model: hermesSyntheticModel(),
        mode: HermesBackendMode.responsesApi,
        conversation: chat(),
      ),
    ).isNull();
  });

  test('another backend\'s model shows none, on a Hermes chat too', () {
    check(
      openQueueId(
        model: const Model(id: 'gpt-synthetic', name: 'Synthetic'),
        mode: HermesBackendMode.desktopGateway,
        conversation: chat(),
      ),
    ).isNull();
  });

  test('a chat that is not a Hermes session\'s shows none', () {
    check(
      openQueueId(
        model: hermesSyntheticModel(),
        mode: HermesBackendMode.desktopGateway,
        conversation: chat(native: false),
      ),
    ).isNull();
  });
}

final class _Config extends HermesConfigController {
  _Config(this.mode);

  final HermesBackendMode mode;

  @override
  HermesConfig build() => HermesConfig(
    enabled: true,
    baseUrl: 'https://hermes.example',
    mode: mode,
  );
}
