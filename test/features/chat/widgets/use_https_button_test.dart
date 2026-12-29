import 'dart:io';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit/features/chat/providers/text_to_speech_provider.dart';
import 'package:conduit/features/chat/widgets/assistant_message_widget.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:conduit_core/database/daos/outbox_https_only.dart';
import 'package:conduit_core/features/chat/providers/queued_completion_provider.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/openwebui_registry.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/persistence/hive_boxes.dart';
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/ports/secure_key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/optimized_storage_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mocktail/mocktail.dart';

import '../../auth/views/support/in_memory_http.dart';

class _NoSpeech extends TextToSpeechController {
  @override
  TextToSpeechState build() => const TextToSpeechState();
}

class _Storage extends Mock implements OptimizedStorageService {}

/// The card of a message whose server takes messages at https only.
void main() {
  final l10n = lookupAppLocalizations(const Locale('en'));

  Future<void> pumpCard(
    WidgetTester tester,
    ServerConfig server,
    OptimizedStorageService storage, {
    AnswerErrorCode? failed,
    bool readOnly = false,
  }) async {
    final message = ChatMessage(
      id: 'waiting',
      role: 'assistant',
      content: '',
      timestamp: DateTime(2024),
      isStreaming: failed == null,
      error: failed == null
          ? null
          : ChatMessageError(failure: AnswerFailure(failed)),
    );
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          textToSpeechControllerProvider.overrideWith(_NoSpeech.new),
          optimizedStorageServiceProvider.overrideWithValue(storage),
          activeServerProvider.overrideWith((_) async => server),
          queuedCompletionInfoForMessageProvider('waiting').overrideWith(
            (ref) => Stream<QueuedCompletionInfo?>.value(
              failed != null
                  ? null
                  : const QueuedCompletionInfo(
                      databaseOwner: Object(),
                      seq: 42,
                      chatId: 'chat-1',
                      scopedChatId: 'chat-1',
                      assistantMessageId: 'waiting',
                      phase: QueuedCompletionPhase.pending,
                      isOffline: false,
                      lastError: kHttpsOnlyError,
                    ),
            ),
          ),
        ],
        child: MaterialApp(
          theme: AppTheme.light(TweakcnThemes.conduit),
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: AssistantMessageWidget(
              message: message,
              isStreaming: failed == null,
              readOnly: readOnly,
              showFollowUps: false,
              animateOnMount: false,
              onCopy: () {},
              onRegenerate: () {},
              onDelete: () {},
            ),
          ),
        ),
      ),
    );
    await tester.pump();
  }

  testWidgets('it offers Use https in place of Retry, and says why the '
      'address stayed', (tester) async {
    const server = ServerConfig(
      id: 'account-1',
      name: 'Harbour',
      url: 'http://chat.example',
    );
    final storage = _Storage();
    when(() => storage.endpointSelection).thenReturn(const {});
    when(storage.getReviewerMode).thenAnswer((_) async => false);
    var asked = 0;
    when(storage.getOpenWebUiRegistryStrict).thenAnswer((_) async {
      asked++;
      // The account's server is gone from the saved ones.
      return OpenWebUiRegistry.empty.mergeServerConfigs([
        server.copyWith(url: 'http://other.example'),
      ]);
    });
    await pumpCard(tester, server, storage);

    // The button is there: nothing sends the user to Settings.
    expect(find.text(l10n.queuedNeedsHttps), findsOne);
    expect(find.text(l10n.retry), findsNothing);
    expect(find.text(l10n.cancel), findsOne);

    await tester.tap(find.text(l10n.serverHttpsOfferAccept));
    for (var i = 0; i < 5; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    check(asked).isGreaterThan(0);
    expect(find.text(l10n.errorMessage), findsOne);
    // It can be tried again.
    expect(find.text(l10n.serverHttpsOfferAccept), findsOne);
    await tester.pump(const Duration(seconds: 10));
  });

  testWidgets('an answer that failed for the http address offers https while '
      'that is in use', (tester) async {
    const http = ServerConfig(
      id: 'account-1',
      name: 'Harbour',
      url: 'http://chat.example',
    );
    for (final (server, failed, readOnly, offered) in [
      (http, AnswerErrorCode.httpsOnly, false, true),
      (http, AnswerErrorCode.httpsOnly, true, false),
      (
        http.copyWith(url: 'https://chat.example'),
        AnswerErrorCode.httpsOnly,
        false,
        false,
      ),
      (http, AnswerErrorCode.unknown, false, false),
    ]) {
      final storage = _Storage();
      when(storage.getReviewerMode).thenAnswer((_) async => false);
      await pumpCard(
        tester,
        server,
        storage,
        failed: failed,
        readOnly: readOnly,
      );
      await tester.pump(const Duration(seconds: 1));
      expect(
        find.text(l10n.serverHttpsOfferAccept),
        offered ? findsOne : findsNothing,
        reason: '${server.url} ${failed.name}, read only: $readOnly',
      );
      // Settings are named only where the address is still to be changed there.
      final forHttp = failed == AnswerErrorCode.httpsOnly;
      final there = forHttp && !offered && server.url.startsWith('http:');
      expect(
        find.text(l10n.queuedNeedsHttps),
        forHttp && !there ? findsOne : findsNothing,
      );
      expect(
        find.text(l10n.serverTakesHttpsOnly),
        there ? findsOne : findsNothing,
      );
      await tester.pumpWidget(const SizedBox());
    }
  });

  testWidgets('Use https has the server used at its https address from then '
      'on', (tester) async {
    final server = _server.copyWith(url: 'http://chat.example');
    final previousOverrides = HttpOverrides.current;
    HttpOverrides.global = _OpenWebUi();
    addTearDown(() => HttpOverrides.global = previousOverrides);
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    addTearDown(PreferencesStore.debugReset);
    final workers = WorkerManager(maxConcurrentTasks: 1);
    addTearDown(workers.dispose);
    Future<Box<dynamic>> box(String name) =>
        Hive.openBox<dynamic>(name, bytes: Uint8List(0));
    final storage = OptimizedStorageService(
      secureStorage: InMemorySecureKeyValueStore(),
      boxes: HiveBoxes(
        preferences: await box(HiveBoxNames.preferences),
        caches: await box(HiveBoxNames.caches),
        attachmentQueue: await box(HiveBoxNames.attachmentQueue),
        metadata: await box(HiveBoxNames.metadata),
      ),
      workerManager: workers,
    );
    addTearDown(Hive.close);
    await storage.saveServerConfigs([server]);
    await storage.setActiveServerId(server.id);
    final saved = (await storage.getOpenWebUiRegistryStrict()).servers.single;
    await storage.editServerEndpoints(
      saved.id,
      (endpoints) => [
        ...endpoints,
        OpenWebUiEndpoint(id: 'https', url: 'https://chat.example'),
      ],
    );
    Future<String> inUse() async =>
        (await storage.getServerConfigsStrict()).single.url;
    check(await inUse()).equals(server.url);

    await pumpCard(tester, server, storage);
    await tester.tap(find.text(l10n.serverHttpsOfferAccept));
    for (var i = 0; i < 20; i++) {
      await tester.runAsync(() async {});
      await tester.pump(const Duration(milliseconds: 100));
    }

    check(await inUse()).equals('https://chat.example');
    expect(find.text(l10n.errorMessage), findsNothing);
    await tester.pump(const Duration(seconds: 10));
  });

  for (final (what, server) in [
    ('address saved beside it', _server),
    ('headers', _server.copyWith(customHeaders: const {'X-Gate': 'synthetic'})),
    (
      'client certificate',
      _server.copyWith(
        mtlsCertificateChainPem: '-----BEGIN CERTIFICATE-----',
        mtlsPrivateKeyPem: '-----BEGIN PRIVATE KEY-----',
      ),
    ),
  ]) {
    final beside = what == 'address saved beside it';
    testWidgets(
      beside
          ? 'the https address on another port saved beside it is used '
                'without asking http'
          : "with the server's $what, a port that http names is asked about "
                'before anything goes there',
      (tester) async {
        final network = _OtherPort();
        final before = HttpOverrides.current;
        HttpOverrides.global = network;
        addTearDown(() => HttpOverrides.global = before);
        final storage = _Storage();
        when(() => storage.endpointSelection).thenReturn(const {});
        when(() => storage.sessionRevocationRevision).thenReturn(0);
        when(storage.getReviewerMode).thenAnswer((_) async => false);
        when(storage.getEffectiveActiveServerId)
            .thenAnswer((_) async => server.id);
        final one = OpenWebUiRegistry.empty.mergeServerConfigs([server]);
        final saved = one.servers.single;
        final registry = OpenWebUiRegistry(
          accounts: one.accounts,
          servers: [
            OpenWebUiServer(
              id: saved.id,
              name: saved.name,
              endpoints: [
                ...saved.endpoints,
                if (beside)
                  OpenWebUiEndpoint(
                    id: 'far',
                    url: 'https://chat.example:8443',
                  ),
              ],
            ),
          ],
        );
        when(storage.getOpenWebUiRegistryStrict)
            .thenAnswer((_) async => registry);
        await pumpCard(tester, server, storage);
        Future<void> tap(String text) async {
          await tester.tap(find.text(text).last);
          for (var i = 0; i < 10; i++) {
            // Closing an answer unread ends outside of fake time.
            await tester.runAsync(() => Future<void>.delayed(Duration.zero));
            await tester.pump(const Duration(milliseconds: 100));
          }
        }

        final question = find.text(
          l10n.accountsAddressConfirmMessage('chat.example:8443'),
        );
        await tap(l10n.serverHttpsOfferAccept);
        if (beside) {
          expect(question, findsNothing);
          check(network.asked.toSet())
              .deepEquals({('chat.example:8443', false)});
          await tester.pump(const Duration(seconds: 10));
          return;
        }
        expect(question, findsOne);
        check(network.asked).deepEquals([('chat.example:8080', false)]);
        check(network.certificates).equals(0);

        await tap(l10n.cancel);
        expect(question, findsNothing);
        check(network.asked).length.equals(1);
        check(network.certificates).equals(0);

        if (what != 'headers') return;
        // A yes to a server that is no Open WebUI: it says so.
        await tap(l10n.serverHttpsOfferAccept);
        await tap(l10n.accountsAddressConfirmAction);
        check(network.asked.last).equals(('chat.example:8443', true));
        expect(find.text(l10n.serverNotOpenWebUI), findsOne);
        await tester.pump(const Duration(seconds: 10));
      },
    );
  }
}

const _server = ServerConfig(
  id: 'account-1',
  name: 'Harbour',
  url: 'http://chat.example:8080',
);

/// Sends http on to https at another port, where something else answers.
final class _OtherPort extends InMemoryHttp {
  /// Where each request went, and whether the server's header was in it.
  final asked = <(String, bool)>[];

  /// The clients made with a client certificate to show.
  var certificates = 0;

  @override
  HttpClient createHttpClient(SecurityContext? context) {
    if (context != null) certificates++;
    return super.createHttpClient(context);
  }

  @override
  Future<InMemoryAnswer> answer(Uri url, HttpHeaders headers) async {
    asked.add((url.authority, headers.value('X-Gate') != null));
    return (status: 404, type: 'text/plain', body: 'Not Found');
  }

  @override
  String? redirectOf(Uri url) =>
      url.isScheme('http') ? 'https://chat.example:8443${url.path}' : null;
}

/// Open WebUI at each address.
final class _OpenWebUi extends InMemoryHttp {
  @override
  Future<InMemoryAnswer> answer(Uri url, HttpHeaders headers) async => (
    status: HttpStatus.ok,
    type: 'application/json',
    body: '{"status":true,"version":"0.14.2","features":{}}',
  );
}
