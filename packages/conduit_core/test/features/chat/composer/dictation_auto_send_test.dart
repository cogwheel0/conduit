import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/composer/composer_draft_context.dart';
import 'package:conduit_core/features/chat/composer/composer_recording_session.dart';
import 'package:conduit_core/features/chat/composer/dictation_auto_send.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/testing/fake_user_settings_server.dart';
import 'package:dio/dio.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

void main() {
  group('the shared cases', () {
    final file = File('test/fixtures/dictation_auto_send.json');
    final cases = (jsonDecode(file.readAsStringSync()) as Map)['cases'] as List;
    for (final row in cases.cast<Map<String, dynamic>>()) {
      test(row['name'], () {
        check(
          sendsDictation(
            base: row['base'] as String?,
            text: row['text'] as String,
            cancelled: row['cancelled'] as bool,
            autoSend: row['autoSend'] as bool,
          ),
        ).equals(row['sends'] as bool);
      });
    }
  });

  group('a dictation that ended', () {
    final session = Object();
    final conversation = Object();
    ComposerDraftContext draft({String chatId = 'c1', Object? signIn}) =>
        ephemeralComposerDraftContext(
          scope: 'chat',
          chatId: chatId,
          session: signIn ?? session,
        );
    final spokenFor = (
      draft: draft(),
      conversation: conversation,
      modelId: 'heron' as String?,
    );

    Future<ComposerDictation> dictated({bool taken = true}) async {
      final run = ComposerDictation(
        origin: spokenFor.draft,
        base: 'Tomorrow:',
        baseText: 'Tomorrow:',
        apply: (_, _, _) async => taken,
        target: spokenFor,
      );
      await run.write('any herons?', (text) => text);
      return run;
    }

    const said = 'Tomorrow: any herons?';

    test('is sent, and not once it broke off', () async {
      final run = await dictated();
      check(run.sends(spokenFor, text: said, autoSend: true)).isTrue();
      check(run.sends(spokenFor, text: said, autoSend: false)).isFalse();
      run.noteFailure();
      check(run.sends(spokenFor, text: said, autoSend: true)).isFalse();
    });

    test('is not sent when the box holds something else by now', () async {
      final run = await dictated();
      check(run.sends(spokenFor, text: '$said Or egrets?', autoSend: true))
          .isFalse();
      // Its words were not taken, as the box had been edited.
      final late = await dictated(taken: false);
      check(late.sends(spokenFor, text: said, autoSend: true)).isFalse();
    });

    for (final (what, now) in [
      (
        'chat',
        (
          draft: draft(chatId: 'c2'),
          conversation: conversation,
          modelId: 'heron',
        ),
      ),
      (
        'account or sign-in',
        (
          draft: draft(signIn: Object()),
          conversation: conversation,
          modelId: 'heron',
        ),
      ),
      (
        'empty chat, a temporary one closed meanwhile',
        (draft: spokenFor.draft, conversation: Object(), modelId: 'heron'),
      ),
      (
        'model',
        (draft: spokenFor.draft, conversation: conversation, modelId: 'egret'),
      ),
    ]) {
      test('is not sent to another $what', () async {
        final run = await dictated();
        check(run.sends(now, text: said, autoSend: true)).isFalse();
      });
    }
  });

  group('the setting', () {
    late FakeUserSettingsServer server;
    var kind = PrimaryAccountKind.openWebUi;

    setUp(() {
      PreferencesStore.debugOverride(InMemoryKeyValueStore());
      addTearDown(PreferencesStore.debugReset);
      kind = PrimaryAccountKind.openWebUi;
      server = FakeUserSettingsServer({
        'ui': {'speechAutoSend': true, 'theme': 'dark'},
      });
    });

    ProviderContainer open({bool account = true, HttpClientAdapter? adapter}) {
      final workers = WorkerManager();
      addTearDown(workers.dispose);
      final api = ApiService(
        serverConfig: const ServerConfig(
          id: 'a',
          name: 'A',
          url: 'https://chat.example',
        ),
        workerManager: workers,
        authToken: 'token',
      )..dio.httpClientAdapter = adapter ?? server;
      final container = ProviderContainer(
        retry: (_, _) => null,
        overrides: [
          apiServiceProvider.overrideWithValue(account ? api : null),
          isAuthenticatedProvider2.overrideWithValue(account),
          primaryAccountKindProvider.overrideWith((ref) => kind),
        ],
      );
      addTearDown(container.dispose);
      container.listen(dictationAutoSendProvider, (_, _) {});
      return container;
    }

    bool on(ProviderContainer container) =>
        container.read(dictationAutoSendProvider);
    Future<void> turnedOn(ProviderContainer container) {
      final seen = Completer<void>();
      container.listen(dictationAutoSendProvider, (_, on) {
        if (on && !seen.isCompleted) seen.complete();
      }, fireImmediately: true);
      return seen.future;
    }

    bool here(ProviderContainer container) =>
        container.read(appSettingsProvider).voiceAutoSendFinal;

    test(
      "is the account's, off until it is known, and written there",
      () async {
        final container = open();
        check(on(container)).isFalse();
        await turnedOn(container);

        await container.read(dictationAutoSendProvider.notifier).set(false);
        check(on(container)).isFalse();
        check(server.settings['ui'] as Map)
            .deepEquals({'speechAutoSend': false, 'theme': 'dark'});
        check(here(container)).isFalse();
      },
    );

    test('is the server\'s default where the account has none', () async {
      server
        ..settings = {'ui': <String, dynamic>{}}
        ..interfaceDefaults = {'speechAutoSend': true};
      await turnedOn(open());
    });

    test('stays off when the account\'s cannot be read', () async {
      final container = open(adapter: _Down());
      await container
          .read(appSettingsProvider.notifier)
          .setVoiceAutoSendFinal(true);
      await check(container.read(rawUserSettingsProvider.future)).throws();
      await pumpEventQueue();
      check(on(container)).isFalse();
    });

    for (final (what, account) in [
      ('no account', false),
      ('LibreChat', true),
    ]) {
      test("is this device's with $what in charge", () async {
        if (account) kind = PrimaryAccountKind.libreChat;
        final container = open(account: account);
        await pumpEventQueue();
        check(on(container)).isFalse();
        await container.read(dictationAutoSendProvider.notifier).set(true);
        await pumpEventQueue();
        check(on(container)).isTrue();
        check(here(container)).isTrue();
        check(server.log).isEmpty();
      });
    }
  });
}

final class _Down implements HttpClientAdapter {
  @override
  Future<ResponseBody> fetch(_, _, _) async =>
      throw const SocketException('down');

  @override
  void close({bool force = false}) {}
}
