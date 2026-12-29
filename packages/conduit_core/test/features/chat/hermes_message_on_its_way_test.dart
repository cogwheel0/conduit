/// A message sent to a Hermes agent, which has not answered before the app ended:
/// where its words are after the next start. No chat of Hermes is stored here.
library;

import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/conduit_core.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/chat/composer/composer_draft_context.dart';
import 'package:conduit_core/features/chat/composer/left_in_box.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/services/historical_message_regeneration.dart';
import 'package:conduit_core/features/hermes/models/hermes_chat_input.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_connection_profile.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/features/hermes/models/hermes_run_event.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_api_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_backend_service.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:dio/dio.dart';
import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

const _harbour = HermesConfig(
  enabled: true,
  baseUrl: 'https://hermes.example',
  apiKey: 'key',
  sessionKey: 'memory',
  connectionId: 'harbour',
);

const _connections = [
  HermesConnectionProfile(
    id: 'harbour',
    name: 'Harbour',
    documentTrustPrincipalId: 'principal',
    baseUrl: 'https://hermes.example',
  ),
];

final class _Config extends HermesConfigController {
  @override
  HermesConfig build() => _harbour;

  @override
  List<HermesConnectionProfile> get connections => _connections;

  @override
  String documentTrustPrincipalId() => 'principal';

  @override
  Future<String> ensureSessionKey() async => 'memory';
}

/// Takes a message, and answers once it is let.
abstract base class _Hermes extends HermesApiService {
  _Hermes() : super(config: _harbour, dio: Dio());

  /// Done once it was sent the next message.
  var asked = Completer<void>();
  final said = <String>[];

  /// Completes as Hermes answers that it has it, or fails as it refuses it.
  var answer = Completer<void>();

  Future<void> take(String input) {
    said.add(input);
    asked.complete();
    return answer.future;
  }

  @override
  Future<String> createSession({
    String? title,
    CancelToken? cancelToken,
  }) async => 'session-1';
}

/// Over the API server.
final class _ApiServer extends _Hermes {
  @override
  Future<String> createRun({
    required String input,
    String? sessionId,
    String? instructions,
    String? previousResponseId,
    List<Map<String, dynamic>>? conversationHistory,
    CancelToken? cancelToken,
  }) async {
    await take(input);
    return 'run-${said.length}';
  }

  @override
  Stream<HermesRunEvent> runEvents(
    String runId, {
    String? sessionId,
    CancelToken? cancelToken,
    int? lastEventId,
    void Function(int seq)? onSequence,
  }) => Stream.fromIterable(const [
    HermesTokenDelta('Low at six.'),
    HermesRunDone(),
  ]);
}

/// Over the Desktop Gateway.
final class _Gateway extends _Hermes implements HermesDesktopTurnService {
  @override
  Future<List<Map<String, dynamic>>> getCurrentSessionMessages(
    String id,
  ) async => const [];

  @override
  Future<String> createDesktopSession({
    String? title,
    required HermesDesktopSessionOptions options,
    CancelToken? cancelToken,
  }) async => 'session-1';

  @override
  Future<HermesResponseStream> streamDesktopResponse(
    HermesChatInput input, {
    String? sessionId,
    required HermesDesktopSessionOptions options,
    CancelToken? cancelToken,
    String? voiceContext,
    int? truncateBeforeRowId,
    int? truncateSeenThroughRowId,
  }) async {
    await take('$input');
    return HermesResponseStream(
      sessionId: 'session-1',
      promptAccepted: () => true,
      events: Stream.fromIterable(const [
        HermesTokenDelta('Low at six.'),
        HermesRunDone(),
      ]),
    );
  }
}

final class _Selected extends SelectedModel {
  @override
  Model build() => hermesSyntheticModel();
}

final class _OpenAccess extends OpenWebUiDatabaseAccessNotifier {
  @override
  OpenWebUiDatabaseAccessPhase build() => OpenWebUiDatabaseAccessPhase.open;
}

final class _Off extends WebSearchEnabledNotifier {
  @override
  bool build() => false;
}

final class _NoImages extends ImageGenerationEnabledNotifier {
  @override
  bool build() => false;
}

final class _NoCode extends CodeInterpreterEnabledNotifier {
  @override
  bool build() => false;
}

void main() {
  setUpAll(() => driftRuntimeOptions.dontWarnAboutMultipleDatabases = true);

  for (final (kind, make) in <(String, _Hermes Function())>[
    ('the API server', _ApiServer.new),
    ('the Desktop Gateway', _Gateway.new),
  ]) {
    group('over $kind', () {
      late AppDatabase onDevice;
      late AppDatabase account;
      late _Hermes hermes;
      late ProviderContainer app;

      void start() {
        app = ProviderContainer(
          overrides: [
            openWebUiDatabaseAccessProvider.overrideWith(_OpenAccess.new),
            appDatabaseProvider.overrideWithValue(account),
            directLocalDatabaseProvider.overrideWithValue(onDevice),
            apiServiceProvider.overrideWithValue(null),
            socketServiceProvider.overrideWithValue(null),
            hermesConfigProvider.overrideWith(_Config.new),
            hermesActiveConnectionIdProvider.overrideWithValue('harbour'),
            hermesConnectionsProvider.overrideWithValue(_connections),
            hermesApiServiceProvider.overrideWithValue(hermes),
            selectedModelProvider.overrideWith(_Selected.new),
            reviewerModeProvider.overrideWithValue(false),
            webSearchEnabledProvider.overrideWith(_Off.new),
            imageGenerationEnabledProvider.overrideWith(_NoImages.new),
            codeInterpreterEnabledProvider.overrideWith(_NoCode.new),
          ],
        )
          ..read(hermesConfigProvider)
          ..listen(chatMessagesProvider, (_, _) {});
      }

      ComposerDraftContext box() => app.read(composerDraftContextProvider);

      Future<String> draft() async =>
          await box().store!.read(box().scope, box().chatId) ?? '';

      setUp(() {
        PreferencesStore.debugOverride(InMemoryKeyValueStore());
        onDevice = AppDatabase(NativeDatabase.memory());
        account = AppDatabase(NativeDatabase.memory());
        hermes = make();
        start();
      });

      tearDown(() async {
        app.dispose();
        await onDevice.close();
        await account.close();
        PreferencesStore.debugReset();
      });

      test('the words are in the message box again', () async {
        durableSend(app, 'When is the tide low?', null).ignore();
        await hermes.asked.future;

        app.dispose();
        start();

        check(await draft()).contains('When is the tide low?');
        check(hermes.said).length.equals(1);
      });

      test('but not once Hermes had them', () async {
        final from = box();
        final send = durableSend(app, 'When is the tide low?', null);
        await hermes.asked.future;
        hermes.answer.complete();
        await send;

        await from.store!.flush();
        app.dispose();
        start();

        check(await draft()).isEmpty();
      });

      // The message box lets go of a message as its run starts. One that never got
      // that far is in the box still, and in its chat.
      for (final edited in [false, true]) {
        test('what the message box kept of one that failed is out of it once that '
            'was answered, ${edited ? 'but not what was written since' : 'not '
                      'before'}', () async {
          const words = '{"v":1,"text":"When is the tide low?"}';
          final from = box();
          await from.store!.save(from.scope, from.chatId, words);
          var takes = 0;
          Future<void> ask(Future<void> Function() send, {bool fails = true}) async {
            hermes
              ..asked = Completer<void>()
              ..answer = Completer<void>();
            final sending = send().catchError((Object _) {});
            await hermes.asked.future;
            fails
                ? hermes.answer.completeError(StateError('Signed out.'))
                : hermes.answer.complete();
            await sending;
          }

          await ask(() => durableSend(app, 'When is the tide low?', null));
          final sent = app
              .read(chatMessagesProvider)
              .firstWhere((message) => message.role == 'user');
          app.read(leftInBoxProvider).left(sent.id, () {
            takes++;
            from.store!
                .clearIfUnchanged(from.scope, from.chatId, words)
                .ignore();
          });
          Future<void> again() => regenerateHistoricalMessageById(
            app,
            app.read(chatMessagesProvider).last.id,
          );
          await ask(again);
          check(takes, because: 'it failed again').equals(0);
          hermes
            ..asked = Completer<void>()
            ..answer = Completer<void>();
          final stopped = again().catchError((Object _) {});
          await hermes.asked.future;
          await app.read(stopGenerationSettledProvider)();
          hermes.answer.completeError(StateError('Stopped.'));
          await stopped;
          check(app.read(chatMessagesProvider).last)
            ..has((message) => message.isStreaming, 'streaming').isFalse()
            ..has((message) => message.error, 'error').isNull();
          check(takes, because: 'stopped before its first word').equals(0);
          if (edited) {
            await from.store!.save(from.scope, from.chatId, 'And high?');
          }
          await ask(again, fails: false);
          check(takes).equals(1);
          await from.store!.flush();
          check(await from.store!.read(from.scope, from.chatId) ?? '')
              .equals(edited ? 'And high?' : '');
        });
      }

      test('nor once they were sent again', () async {
        final from = box();
        final send = durableSend(app, 'When is the tide low?', null);
        await hermes.asked.future;
        hermes.answer.completeError(
          DioException.connectionError(
            requestOptions: RequestOptions(path: '/v1/runs'),
            reason: 'refused',
          ),
        );
        await send.catchError((Object _) {});
        hermes
          ..asked = Completer<void>()
          ..answer = (Completer<void>()..complete());
        await regenerateHistoricalMessageById(
          app,
          app.read(chatMessagesProvider).last.id,
        );

        await from.store!.flush();
        app.dispose();
        start();

        check(hermes.said).length.equals(2);
        check(await draft()).isEmpty();
      });
    });
  }
}
