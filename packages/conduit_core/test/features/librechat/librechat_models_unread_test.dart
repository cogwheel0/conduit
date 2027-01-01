import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/direct_connections/providers/direct_connection_providers.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:conduit_core/services/optimized_storage_service.dart';
import 'package:conduit_core/auth/auth_state_manager.dart' show AuthStatus;
import 'package:conduit_core/database/chat_database_repository.dart'
    show ChatStorageKind;
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/providers/chat_model_choice.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/services/chat_backend_readiness.dart';
import 'package:conduit_core/features/chat/voice_call/voice_call_eligibility.dart';
import 'package:conduit_core/features/librechat/models/librechat_server.dart';
import 'package:conduit_core/features/librechat/providers/librechat_model_providers.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart';
import 'package:conduit_core/features/librechat/services/librechat_auth_service.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/ports/secure_key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:conduit_core/testing.dart';
import 'package:conduit_core/voice/voice_session.dart' show VoiceCallRefusal;
import 'package:riverpod/misc.dart' show Override;
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import '../../support/on_fake_time.dart';

final class _Preferred extends PreferredBackendController {
  @override
  PreferredBackend build() => PreferredBackend.libreChat;
}

final class _Open extends ActiveConversationNotifier {
  @override
  Conversation? build() => null;
}

final class _Storage implements OptimizedStorageService {
  @override
  Future<List<Model>> getLocalModels() async => const [];

  @override
  Future<void> saveLocalModels(List<Model> models) async {}

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError(invocation.memberName.toString());
}

final class _Hermes extends HermesConfigController {
  @override
  HermesConfig build() => const HermesConfig();
}

final class _Discovery extends DirectModelDiscoveryController {
  @override
  Future<DirectModelDiscoveryState> build() async =>
      DirectModelDiscoveryState();

  @override
  Future<void> refresh() async {}
}

/// A LibreChat server that answers everything but its list of models.
void main() {
  late FakeLibreChatServer fake;
  late bool readable;
  late int asked;

  setUp(() async {
    PreferencesStore.installLoader(() async => InMemoryKeyValueStore());
    await PreferencesStore.ensureInitialized();
    addTearDown(PreferencesStore.debugReset);
    readable = false;
    asked = 0;
    fake = FakeLibreChatServer()
      ..addUser()
      ..on(
        'GET',
        '/api/endpoints',
        (request, match) => FakeLibreChatResponse.json({
          'Ollama': {'type': 'custom'},
        }),
      )
      ..on(
        'GET',
        '/api/agents',
        (request, match) =>
            FakeLibreChatResponse.json({'data': <Object>[], 'has_more': false}),
      )
      ..on('GET', '/api/models', (request, match) {
        asked++;
        return readable
            ? FakeLibreChatResponse.json({
                'Ollama': ['llama3.2'],
              })
            : FakeLibreChatResponse.json({'message': 'x'}, statusCode: 500);
      });
  });

  ProviderContainer app([List<Override> more = const []]) {
    final container = ProviderContainer(
      overrides: [
        preferredBackendProvider.overrideWith(_Preferred.new),
        secureStorageProvider.overrideWithValue(InMemorySecureKeyValueStore()),
        libreChatHttpAdapterProvider.overrideWithValue(fake),
        activeConversationProvider.overrideWith(_Open.new),
        isAuthenticatedProvider2.overrideWithValue(false),
        isAuthLoadingProvider2.overrideWithValue(false),
        authStatusProvider.overrideWithValue(AuthStatus.unauthenticated),
        reviewerModeProvider.overrideWithValue(false),
        socketServiceProvider.overrideWithValue(null),
        apiServiceProvider.overrideWithValue(null),
        appSettingsProvider.overrideWithValue(const AppSettings()),
        optimizedStorageServiceProvider.overrideWithValue(_Storage()),
        hermesConfigProvider.overrideWith(_Hermes.new),
        directModelDiscoveryProvider.overrideWith(_Discovery.new),
        ...more,
      ],
      // Its own tries are over.
      retry: (_, _) => null,
    );
    addTearDown(container.dispose);
    container.listen(modelsProvider, (_, _) {});
    return container;
  }

  Future<ModelForSend> newChat(ProviderContainer c) =>
      takeModelForSend(c, captureChatSendOwner(c), stillSends: () => true);

  /// Signed in, after the server refused its list of models.
  Future<ProviderContainer> signedInUnread() async {
    final c = app();
    // As the app starts: listed before the account is known.
    await c.read(modelsProvider.future);
    check(await c.read(libreChatModelCatalogProvider.future)).isEmpty();
    const server = LibreChatServer(baseUrl: 'https://chat.example.com');
    final auth = LibreChatAuthService(server, adapter: fake);
    final signedIn = await auth.signIn(
      email: 'dev@example.com',
      password: 'devpassword',
    ) as LibreChatSignedIn;
    auth.close();
    await c
        .read(libreChatAccountsProvider)
        .saveSignedIn(server: server, session: signedIn.session);
    await c.read(libreChatSessionProvider.future);
    await c
        .read(libreChatModelCatalogProvider.future)
        .then<void>((_) {}, onError: (Object _) {});
    check(c.read(libreChatModelCatalogProvider).hasError).isTrue();
    return c;
  }

  for (final stored in [true, false]) {
    test('${stored ? 'a stored' : 'a new'} chat is told that the models could '
        'not be read, not that its own is gone or none is chosen, and each '
        'send asks for them again', () async {
      final c = await signedInUnread();
      if (stored) {
        c
            .read(activeConversationProvider.notifier)
            .set(
              withChatStorageProvenance(
                Conversation(
                  id: 'conv-tide',
                  title: 'Tide tables',
                  createdAt: DateTime.utc(2026),
                  updatedAt: DateTime.utc(2026),
                  model: 'librechat:model:Ollama/llama3.2',
                ),
                ChatStorageKind.libreChat,
              ),
            );
        await pumpEventQueue();
      }

      for (var send = 0; send < 2; send++) {
        final before = asked;
        if (stored) {
          await check(Future<void>.sync(() => prepareChatTurnBackend(c)))
              .throws<ChatBackendNotReadyException>(
                (it) => it
                    .has((error) => error.reason, 'reason')
                    .equals(ChatBackendNotReady.modelsUnread),
              );
        } else {
          check(await newChat(c)).equals(ModelForSend.unread);
        }
        check(asked).equals(before + 1);
      }

      readable = true;
      if (stored) {
        await prepareChatTurnBackend(c);
      } else {
        check(await newChat(c)).equals(ModelForSend.taken);
      }
      check(c.read(selectedModelProvider)?.id)
          .equals('librechat:model:Ollama/llama3.2');
    });
  }

  test('a call that finds no model is told that the models could not be read, '
      'and each call asks for them again and goes by the answer', () async {
    final c = await signedInUnread();
    final call = Provider(
      (ref) =>
          () => resolveVoiceCallEligibility(ref, newChat: true),
    );
    for (var tries = 0; tries < 2; tries++) {
      final before = asked;
      check((await c.read(call)()).refusal)
          .equals(VoiceCallRefusal.modelsUnread);
      check(asked).equals(before + 1);
    }
    readable = true;
    check(await c.read(call)())
      ..has(
        (it) => it.model?.id,
        'model',
      ).equals('librechat:model:Ollama/llama3.2')
      ..has(
        (it) => it.reason,
        'reason',
      ).equals(VoiceCallEligibilityReason.backendUnsupported);
  });

  fakeTimeTest('the first read, begun before the server was back, is not the answer of '
      'a new try', () async {
    final reads = <Completer<List<Model>>>[];
    final c = app([
      libreChatModelCatalogProvider.overrideWith((ref) {
        reads.add(Completer());
        return reads.last.future;
      }),
    ]);
    c.listen(libreChatModelCatalogProvider, (_, _) {});
    check(reads).length.equals(1);
    final again = readAccountModelsAnew(c.read, limit: kDefaultModelWait);
    reads.single.completeError(Exception('refused'));
    await pumpEventQueue();
    check(reads).length.equals(2);
    reads.last.complete(const [
      Model(id: 'librechat:model:Ollama/llama3.2', name: 'llama3.2'),
    ]);
    check(await again).isTrue();
  });

  test('a new chat waits five seconds for models that do not come', () {
    onFakeTime(() async {
      final c = app([
        libreChatModelCatalogProvider.overrideWith(
          (ref) => Completer<List<Model>>().future,
        ),
      ]);
      await c.read(modelsProvider.future);
      ModelForSend? found;
      unawaited(newChat(c).then((model) => found = model));
      await Future<void>.delayed(const Duration(seconds: 4));
      check(found).isNull();
      await Future<void>.delayed(const Duration(milliseconds: 1100));
      check(found).equals(ModelForSend.unread);
    });
  });
}
