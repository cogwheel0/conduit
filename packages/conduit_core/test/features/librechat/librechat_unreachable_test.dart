import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/local_conversation_loader.dart'
    show readStoredConversation;
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/librechat/models/librechat_server.dart';
import 'package:conduit_core/features/librechat/providers/librechat_model_providers.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart';
import 'package:conduit_core/features/librechat/providers/librechat_server_routing.dart';
import 'package:conduit_core/features/librechat/providers/librechat_sync_providers.dart'
    show libreChatSyncEngineProvider;
import 'package:conduit_core/features/librechat/services/librechat_auth_service.dart';
import 'package:conduit_core/features/librechat/services/librechat_errors.dart'
    show LibreChatApiException;
import 'package:conduit_core/features/tailscale/models/tailscale_models.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/navigation/route_redirect.dart';
import 'package:conduit_core/navigation/routes.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/ports/secure_key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:conduit_core/providers/primary_account_providers.dart';
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:conduit_core/testing.dart';
import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:fake_async/fake_async.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

final class _Preferred extends PreferredBackendController {
  @override
  PreferredBackend build() => PreferredBackend.libreChat;
}

final class _NoChatOpen extends ActiveConversationNotifier {
  @override
  Conversation? build() => null;
}

/// The screen while a LibreChat reply runs and its server goes away.
FakeLibreChatResponse _json(Map<String, Object?> body, [int status = 200]) =>
    FakeLibreChatResponse.json(body, statusCode: status);

// As `POST /api/agents/chat/abort` says it (librechat-src).
const _settled = {
  'success': false,
  'settled': true,
  'code': 'RUN_ALREADY_SETTLED',
};
const _unsaved = {'success': true, 'persistenceFailed': true};
const _replaced = {'code': 'RUN_REPLACED'};
const _running = {'code': 'RUN_STILL_ACTIVE'};

void main() {
  late Duration stopWait;
  late FakeLibreChatServer fake;
  late ProviderContainer container;
  late bool online;
  late List<StreamController<Uint8List>> streams;
  late Completer<void> following;
  late StreamController<bool> screen;
  late StreamIterator<bool> awake;

  late Map<String, dynamic> resumeState;
  late bool lostAtStream;
  late bool warned;

  /// What a turn waited between two tries.
  late List<int> waits;

  /// Whether it takes as long, for a test on fake time.
  late bool realWaits;

  setUpAll(() {
    warned = driftRuntimeOptions.dontWarnAboutMultipleDatabases;
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
  });
  tearDownAll(
    () => driftRuntimeOptions.dontWarnAboutMultipleDatabases = warned,
  );

  setUp(() async {
    PreferencesStore.installLoader(() async => InMemoryKeyValueStore());
    await PreferencesStore.ensureInitialized();
    addTearDown(PreferencesStore.debugReset);
    online = true;
    stopWait = Duration.zero;
    resumeState = {};
    lostAtStream = false;
    waits = [];
    realWaits = false;
    streams = [];
    following = Completer<void>();
    screen = StreamController<bool>();
    awake = StreamIterator(screen.stream);
    fake = FakeLibreChatServer()
      ..addUser()
      ..on('POST', '/api/agents/chat/([^/]+)', (request, match) =>
          FakeLibreChatResponse.json({
            'streamId': 'c1',
            'conversationId': 'c1',
            'generationCreatedAt': 7,
            'status': 'started',
          }))
      ..on('POST', '/api/agents/chat/abort', (request, match) =>
          throw const SocketException('Network is unreachable'))
      ..on('GET', '/api/agents/chat/stream/c1', (request, match) {
        if (lostAtStream) online = lostAtStream = false;
        if (!online) throw const SocketException('Network is unreachable');
        streams.add(StreamController<Uint8List>());
        if (!following.isCompleted) following.complete();
        if (request.uri.queryParameters['resume'] == 'true') {
          streams.last.add(
            utf8.encode(
              'data: ${jsonEncode({'sync': true, 'resumeState': resumeState})}'
              '\n\n',
            ),
          );
        }
        return FakeLibreChatResponse(
          200,
          contentType: 'text/event-stream',
          stream: streams.last.stream,
        );
      })
      ..on('GET', '/api/agents/chat/status/c1', (request, match) {
        if (!online) throw const SocketException('Network is unreachable');
        return FakeLibreChatResponse.json({
          'active': true,
          'createdAt': 7,
          'resumeState': resumeState,
        });
      })
      ..on('GET', '/api/endpoints', (request, match) =>
          FakeLibreChatResponse.json({
            'Ollama': {'type': 'custom'},
          }))
      ..on('GET', '/api/models', (request, match) =>
          FakeLibreChatResponse.json({
            'Ollama': ['llama3.2'],
          }))
      ..on('GET', '/api/agents', (request, match) =>
          FakeLibreChatResponse.json({'data': <Object>[], 'has_more': false}));
    final libreChatDb = AppDatabase(NativeDatabase.memory());
    final owuiDb = AppDatabase(NativeDatabase.memory());
    final directDb = AppDatabase(NativeDatabase.memory());
    container = ProviderContainer(
      overrides: [
        ...openWebUiStorageOpenOverrides(database: owuiDb),
        preferredBackendProvider.overrideWith(_Preferred.new),
        secureStorageProvider.overrideWithValue(InMemorySecureKeyValueStore()),
        libreChatHttpAdapterProvider.overrideWithValue(fake),
        libreChatDatabaseProvider.overrideWithValue(libreChatDb),
        directLocalDatabaseProvider.overrideWithValue(directDb),
        isOnlineProvider.overrideWithValue(true),
        activeConversationProvider.overrideWith(_NoChatOpen.new),
        isAuthenticatedProvider2.overrideWithValue(false),
        reviewerModeProvider.overrideWithValue(false),
        socketServiceProvider.overrideWithValue(null),
        apiServiceProvider.overrideWithValue(null),
        libreChatTurnSleepProvider.overrideWithValue((wait) {
          waits.add(wait.inSeconds);
          return Future<void>.delayed(realWaits ? wait : Duration.zero);
        }),
        libreChatStopFallbackProvider.overrideWith((_) => stopWait),
        chatWakelockToggleProvider.overrideWithValue(({
          required bool enable,
        }) async => screen.add(enable)),
      ],
    );
    addTearDown(() async {
      container.dispose();
      for (final stream in streams) {
        unawaited(stream.close());
      }
      await libreChatDb.close();
      await owuiDb.close();
      await directDb.close();
    });
    container
      ..listen(chatMessagesProvider, (_, _) {})
      ..listen(chatWakelockCoordinatorProvider, (_, _) {});
    const server = LibreChatServer(baseUrl: 'https://chat.example.com');
    final auth = LibreChatAuthService(server, adapter: fake);
    final signedIn = await auth.signIn(
      email: 'dev@example.com',
      password: 'devpassword',
    ) as LibreChatSignedIn;
    auth.close();
    await container
        .read(libreChatAccountsProvider)
        .saveSignedIn(server: server, session: signedIn.session);
    await container.read(libreChatSessionProvider.future);
    final catalog = await container.read(libreChatModelCatalogProvider.future);
    container.read(selectedModelProvider.notifier).set(catalog.single);
  });

  for (final (moment, status) in [
    ('the server puts its start off', 503),
    ('the server refuses it', 403),
    ('the server doesn\'t answer', null),
  ]) {
    test('a message that is stopped as $moment goes out no more, and stands in the '
        'chat to be sent again', () async {
      stopWait = status == null ? Duration.zero : const Duration(seconds: 8);
      fake
        ..addConversation(
          'c1',
          messageList: [
            {
              'messageId': 'u1',
              'parentMessageId': '00000000-0000-0000-0000-000000000000',
              'isCreatedByUser': true,
              'text': 'Which bird?',
              'createdAt': '2026-10-18T10:00:00.000Z',
            },
            {
              'messageId': 'a1',
              'parentMessageId': 'u1',
              'isCreatedByUser': false,
              'text': 'A heron.',
              'createdAt': '2026-10-18T10:00:01.000Z',
            },
          ],
        )
        ..on('GET', '/api/agents/chat/status/c1', (_, _) => _json({'active': false}));
      final open = container.read(activeConversationProvider.notifier);
      open.set(await container.read(loadConversationProvider('c1').future));
      await pumpEventQueue();
      var starts = 0;
      fake.on('POST', '/api/agents/chat/([^/]+)', (request, match) {
        // The Stop asks there, too.
        if (match.group(1) == 'abort') return _json({'success': false}, 404);
        starts++;
        container.read(stopGenerationProvider)();
        return status == null
            ? Completer<FakeLibreChatResponse>().future
            : _json({'message': 'Not now.'}, status);
      });
      late ChatSendPlaceholderHandle sent;
      await durableSend(
        container,
        'And its nest?',
        null,
        onAssistantPlaceholderCreated: (handle) => sent = handle,
      );
      await pumpEventQueue();
      check(starts).equals(1);
      // Nobody has it: its words are not let go of.
      check((sent.accepted, sent.isInChat)).equals((false, true));
      for (final again in [false, true]) {
        if (again) {
          open.set(await container.refresh(loadConversationProvider('c1').future));
          await pumpEventQueue();
        }
        check([
          for (final it in container.read(chatMessagesProvider))
            (it.content, it.isStreaming, it.error),
        ]).deepEquals([
          ('Which bird?', false, null),
          ('A heron.', false, null),
          ('And its nest?', false, null),
          ('', false, null),
        ]);
      }
    });
  }

  for (final onItsWay in [true, false]) {
    test('a message that the server puts off is over at the press of Stop, '
        '${onItsWay ? 'pressed before its answer' : 'in the wait before it is tried again'}',
        () {
      stopWait = const Duration(seconds: 8);
      realWaits = true;
      fakeAsync((async) {
        final said = <bool?>[];
        void stop() => unawaited(
          // As a call's cancel, which is told what came of it.
          container
              .read(stopOneAnswerProvider)(
                container.read(chatMessagesProvider).last.id,
              )
              .then(said.add),
        );
        var starts = 0;
        fake.on('POST', '/api/agents/chat/([^/]+)', (request, match) {
          starts++;
          if (onItsWay) stop();
          return FakeLibreChatResponse(
            503,
            body: jsonEncode({'code': 'SERVER_NOT_READY'}),
            headers: {'retry-after': '20'},
          );
        });
        var over = false;
        sendMessageWithContainer(
          container,
          'Herons?',
          null,
        ).then((_) => over = true).ignore();
        async.elapse(const Duration(seconds: 1));
        if (!onItsWay) {
          check(waits).deepEquals([20]);
          check(over).isFalse();
          stop();
          async.elapse(Duration.zero);
        }
        check(over).isTrue();
        // The server never had it, so nobody writes it.
        check(said).deepEquals([true]);
        check(container.read(chatMessagesProvider).last.isStreaming).isFalse();
        check(waits).length.equals(onItsWay ? 0 : 1);
        async.elapse(const Duration(hours: 1));
        check(starts).equals(1);
      });
    });
  }

  /// What the screen is told next: to stay awake, or that it may sleep.
  Future<bool> told() async {
    check(await awake.moveNext()).isTrue();
    return awake.current;
  }

  bool running() =>
      container.read(chatMessagesProvider).last.isStreaming &&
      container.read(localChatGenerationActiveProvider);

  /// The reply as its run has it, with what is still to reach the list.
  ChatMessage live() => container
      .read(libreChatRunRegistryProvider)
      .forConversation('c1')!
      .assistant!;

  /// Has a reply under way, then loses the server, until the screen may sleep.
  Future<void> replyThenOffline() async {
    await sendMessageWithContainer(container, 'Hi', null);
    await following.future;
    check(await told()).isTrue();
    online = false;
    unawaited(streams.last.close());
    check(await told()).isFalse();
  }

  test('the screen may sleep while the server of a running reply cannot be '
      'reached, and stays awake again once it says something', () async {
    await replyThenOffline();
    check(running()).isTrue();

    online = true;
    check(await told()).isTrue();
    check(running()).isTrue();
  });

  test('a reply stopped while its server cannot be reached leaves the next '
      'one its screen', () async {
    await replyThenOffline();

    final run = container.read(libreChatRunRegistryProvider);
    await run.stop(run.forConversation('c1')!);
    check(running()).isFalse();

    final release = holdLocalChatGeneration(container);
    check(await told()).isTrue();
    release();
    check(await told()).isFalse();
  });

  // What the abort answers; the server's last frame never comes but once.
  for (final (what, answer, frame, taken) in [
    ('that it stopped', () => _json({'success': true}), false, true),
    ('that the reply was over', () => _json(_settled), false, true),
    ('that nothing runs there', () => _json({}, 404), false, true),
    ('that it could not save it', () => _json(_unsaved), false, true),
    ('that a newer one runs', () => _json(_replaced, 409), false, true),
    ('that it still runs', () => _json(_running, 409), false, false),
    ('with a failure', () => _json({}, 500), false, false),
    ('with a failure, and the end comes', () => _json({}, 500), true, true),
    ('nothing', () => throw const SocketException('Gone'), false, false),
  ]) {
    test('a stop the server answers $what is '
        '${taken ? 'confirmed' : 'not confirmed'}', () async {
      fake.on('POST', '/api/agents/chat/abort', (request, match) => answer());
      stopWait = const Duration(seconds: 8);
      await sendMessageWithContainer(container, 'Hi', null);
      await following.future;
      await pumpEventQueue();
      void Function()? wait;
      final told = runZoned(
        () => container.read(stopOneAnswerProvider)(
          container.read(chatMessagesProvider).last.id,
        ),
        zoneSpecification: ZoneSpecification(
          // How long the server's last frame is waited for.
          createTimer: (self, parent, zone, duration, run) {
            if (duration == stopWait) wait = run;
            return parent.createTimer(zone, duration, run);
          },
        ),
      );
      await pumpEventQueue();
      if (frame) {
        streams.last.add(
          utf8.encode(
            'data: ${jsonEncode({
              'final': true,
              'aborted': true,
              'conversation': {'conversationId': 'c1'},
              'responseMessage': {'messageId': 'a1', 'content': <Object>[]},
            })}\n\n',
          ),
        );
        await pumpEventQueue();
      } else {
        wait!();
      }
      check(await told).equals(taken);
      check(running()).isFalse();
    });
  }

  test('the account in use stays signed in, and its page open, while the way '
      'its server is reached changes', () async {
    final handle = container.read(libreChatSessionHandleProvider);
    final model = container.read(selectedModelProvider);
    final page = Routes.settingsPageLocation('librechat-server:chat');
    final seen = <String>{};
    void look() {
      seen
        ..add('${container.read(primaryAuthNavigationStateProvider)}')
        ..add('leaves to ${resolveRouteRedirect(page, container.read)}')
        ..add(
          'handle '
          '${identical(container.read(libreChatSessionHandleProvider), handle)}',
        )
        ..add('api ${container.read(libreChatApiServiceProvider) != null}')
        ..add('model ${container.read(selectedModelProvider)?.id == model?.id}');
    }

    for (final dependency in routeRedirectDependencies) {
      container.listen<Object?>(dependency, (_, _) => look());
    }
    container
      ..listen(libreChatSessionProvider, (_, _) => look())
      ..listen(libreChatApiServiceProvider, (_, _) => look())
      ..listen(libreChatModelCatalogProvider, (_, _) => look())
      ..listen(selectedModelProvider, (_, _) => look());

    for (final routing in [
      ServerTailscaleRouting.never,
      ServerTailscaleRouting.auto,
    ]) {
      check(
        await saveLibreChatRouting(
          container,
          accountId: container.read(activeLibreChatAccountProvider)!.id,
          routing: routing,
        ),
      ).equals(LibreChatRoutingOutcome.saved);
      await pumpEventQueue();
      look();
      check(seen).deepEquals({
        '${AuthNavigationState.authenticated}',
        'leaves to null',
        'handle true',
        'api true',
        'model true',
      });
      check(
        (container.read(libreChatSessionProvider).requireValue
                as LibreChatSignedInState)
            .account
            .server
            .tailscaleRouting,
      ).equals(routing);
      check(container.read(libreChatHttpClientProvider)!.server.tailscaleRouting)
          .equals(routing);
    }
  });

  test('a reply stopped for a change of how its server is reached ends with '
      'the change', () async {
    stopWait = const Duration(hours: 1);
    await sendMessageWithContainer(container, 'Hi', null);
    await following.future;
    check(running()).isTrue();

    var waits = 0;
    check(
      await runZoned(
        () => saveLibreChatRouting(
          container,
          accountId: container.read(activeLibreChatAccountProvider)!.id,
          routing: ServerTailscaleRouting.never,
          stopReplies: true,
        ),
        zoneSpecification: ZoneSpecification(
          // The wait for the server's last frame, which never runs out here.
          createTimer: (self, parent, zone, duration, run) {
            if (duration != stopWait) {
              return parent.createTimer(zone, duration, run);
            }
            waits++;
            return parent.createTimer(zone, Duration.zero, () {});
          },
        ),
      ),
    ).equals(LibreChatRoutingOutcome.saved);

    check(waits).equals(1);
    check(running()).isFalse();
  });

  test('stopping the replies on some accounts leaves one on another account '
      'running', () async {
    await sendMessageWithContainer(container, 'Hi', null);
    await following.future;
    final run = container
        .read(libreChatRunRegistryProvider)
        .forConversation('c1')!;
    final stop = container.read(stopLibreChatRunsOnProvider);

    stop(['librechat:elsewhere']);
    await pumpEventQueue();
    check(run.isDone).isFalse();

    stop([run.accountId!]);
    await run.done;
    check(running()).isFalse();
  });

  test('stopping a reply whose server cannot be reached never lets the screen '
      'sleep under another one', () async {
    await replyThenOffline();
    final release = holdLocalChatGeneration(container);
    check(await told()).isTrue();

    final run = container.read(libreChatRunRegistryProvider);
    await run.stop(run.forConversation('c1')!);
    release();
    await pumpEventQueue();
    unawaited(screen.close());
    check(await told()).isFalse();
    check(await awake.moveNext()).isFalse();
  });

  for (final back in [true, false]) {
    test('a new chat that can\'t be read after its reply is asked for again, '
        '${back ? 'and kept on this device once it can' : 'but not without end'}',
        () async {
      await sendMessageWithContainer(container, 'Hi', null);
      await following.future;
      fake.addConversation(
        'c1',
        messageList: [
          {
            'messageId': 'a1',
            'parentMessageId': '00000000-0000-0000-0000-000000000000',
            'isCreatedByUser': false,
            'text': 'Hello.',
            'createdAt': '2026-10-18T10:00:01.000Z',
          },
        ],
      );
      var down = true;
      fake.on('GET', '/api/messages/c1', (request, match) =>
          down
              ? _json({}, 500)
              : FakeLibreChatResponse.json(fake.messages['c1']));
      final run = container
          .read(libreChatRunRegistryProvider)
          .forConversation('c1')!;
      streams.last.add(
        utf8.encode(
          'data: ${jsonEncode({
            'final': true,
            'conversation': {'conversationId': 'c1'},
            'responseMessage': {'messageId': 'a1', 'text': 'Hello.'},
          })}\n\n',
        ),
      );
      if (back) {
        await run.done;
        for (var i = 0; i < 400 && waits.length < 2; i++) {
          await pumpEventQueue(times: 1);
        }
        down = false;
      }
      await pumpEventQueue(times: 400);

      check(waits).deepEquals(back ? [1, 2] : [1, 2, 4, 8]);
      final kept = await readStoredConversation(container, 'c1');
      check([
        for (final message in kept?.messages ?? const <ChatMessage>[])
          message.content,
      ]).deepEquals([if (back) 'Hello.']);
    });
  }

  test('a chat whose account is left while it is read after its reply is not '
      'asked for again', () async {
    await sendMessageWithContainer(container, 'Hi', null);
    await following.future;
    final held = Completer<void>();
    final asked = Completer<void>();
    fake.on('GET', '/api/messages/c1', (request, match) async {
      if (!asked.isCompleted) asked.complete();
      await held.future;
      return _json({}, 500);
    });
    fake.addConversation('c1', messageList: const []);
    final run = container
        .read(libreChatRunRegistryProvider)
        .forConversation('c1')!;
    streams.last.add(
      utf8.encode(
        'data: ${jsonEncode({
          'final': true,
          'conversation': {'conversationId': 'c1'},
          'responseMessage': {'messageId': 'a1', 'text': 'Hello.'},
        })}\n\n',
      ),
    );
    await run.done;
    await asked.future;
    container.invalidate(libreChatSyncEngineProvider);
    await pumpEventQueue();
    held.complete();
    await pumpEventQueue(times: 200);
    check(waits).isEmpty();
  });

  test('a chat whose next message the server refuses is not asked for again '
      'where it can\'t be read', () async {
    fake
      ..addConversation(
        'c1',
        messageList: [
          {
            'messageId': 'a1',
            'parentMessageId': '00000000-0000-0000-0000-000000000000',
            'isCreatedByUser': false,
            'text': 'Hello.',
            'createdAt': '2026-10-18T10:00:01.000Z',
          },
        ],
      )
      ..on('GET', '/api/agents/chat/status/c1', (request, match) =>
          _json({'active': false}));
    container
        .read(activeConversationProvider.notifier)
        .set(await container.read(loadConversationProvider('c1').future));
    await pumpEventQueue();
    fake
      ..on('POST', '/api/agents/chat/([^/]+)', (request, match) =>
          _json({'message': 'You have hit your message limit.'}, 403))
      ..on('GET', '/api/messages/c1', (request, match) => _json({}, 500));
    await check(
      sendMessageWithContainer(container, 'And now?', null),
    ).throws<LibreChatApiException>();
    await pumpEventQueue(times: 200);
    check(waits).isEmpty();
  });

  /// Opens a chat whose reply still runs, and loses its server before the
  /// stream says a word. [saved] is what the history has of the reply.
  Future<void> openThenOffline({String? saved}) async {
    fake.addConversation(
      'c1',
      messageList: [
        {
          'messageId': 'u1',
          'parentMessageId': '00000000-0000-0000-0000-000000000000',
          'isCreatedByUser': true,
          'text': 'Still going?',
          'createdAt': '2026-10-18T10:00:00.000Z',
        },
        if (saved != null)
          {
            'messageId': 'a1',
            'parentMessageId': 'u1',
            'isCreatedByUser': false,
            'text': saved,
            'createdAt': '2026-10-18T10:00:01.000Z',
          },
      ],
    );
    lostAtStream = true;
    container
        .read(activeConversationProvider.notifier)
        .set(await container.read(loadConversationProvider('c1').future));
    check(await told()).isTrue();
    check(await told()).isFalse();
  }

  List<String> shown() => [
    for (final message in container.read(chatMessagesProvider)) message.id,
  ];

  for (final named in [false, true]) {
    test('a reply followed in a reopened chat shows, to be stopped, when its '
        'server is lost before it says a word (${named ? '' : 'not '}named)', () async {
      if (named) resumeState = {'responseMessageId': 'a1'};
      await openThenOffline();
      check(running()).isTrue();
      check(container.read(isOwnChatStreamingProvider)).isTrue();

      container.read(stopGenerationProvider)();
      final run = container.read(libreChatRunRegistryProvider);
      await run.forConversation('c1')?.done;
      check(shown()).deepEquals(['u1']);
      check(
        container.read(activeConversationProvider)!.messages.map((it) => it.id),
      ).deepEquals(['u1']);
      check(
        isLibreChatReplyRunning(
          container,
          container.read(activeConversationProvider),
        ),
      ).isFalse();
    });
  }

  test('a reply the reopened chat has in part is the one shown running, and '
      'keeps its text when stopped offline', () async {
    resumeState = {'responseMessageId': 'a1'};
    await openThenOffline(saved: 'Partial');
    check(shown()).deepEquals(['u1', 'a1']);
    check(running()).isTrue();
    final notifier = container.read(chatMessagesProvider.notifier);
    check(notifier.wasAskedHere('a1')).isFalse();

    container.read(stopGenerationProvider)();
    final run = container.read(libreChatRunRegistryProvider);
    await run.forConversation('c1')?.done;
    check(shown()).deepEquals(['u1', 'a1']);
    check(running()).isFalse();
    check(container.read(chatMessagesProvider).last.content).equals('Partial');
  });

  test('what the server has of a reply shows when the chat is reopened, and '
      'stays when it is stopped offline', () async {
    resumeState = {
      'responseMessageId': 'a1',
      'aggregatedContent': [
        {'type': 'text', 'text': 'Half a'},
      ],
    };
    await openThenOffline();
    check(shown()).deepEquals(['u1', 'a1']);
    check(live().content).equals('Half a');
    check(running()).isTrue();

    container.read(stopGenerationProvider)();
    final run = container.read(libreChatRunRegistryProvider);
    await run.forConversation('c1')?.done;
    check(shown()).deepEquals(['u1', 'a1']);
    check(running()).isFalse();
    check(container.read(chatMessagesProvider).last.content).equals('Half a');
  });

  test('a question the reopened chat did not have goes above the reply already '
      'shown', () async {
    await openThenOffline();
    resumeState = {
      'userMessage': {
        'messageId': 'u2',
        'parentMessageId': 'u1',
        'text': 'And now?',
      },
      'responseMessageId': 'a2',
      'aggregatedContent': [
        {'type': 'text', 'text': 'Yes'},
      ],
    };
    online = true;
    check(await told()).isTrue();
    await pumpEventQueue();
    check(shown()).deepEquals(['u1', 'u2', 'a2']);
    check(live().content).equals('Yes');
    check(
      container.read(chatMessagesProvider).last.metadata?['parentId'],
    ).equals('u2');
  });

  test('a question that took the place of a wordless thought is still there '
      'when the reply is stopped offline', () async {
    await sendMessageWithContainer(container, 'Hi', null);
    await following.future;
    check(await told()).isTrue();
    Future<void> resumeWith(List<Map<String, dynamic>> parts) async {
      resumeState = {'responseMessageId': 'a1', 'aggregatedContent': parts};
      following = Completer<void>();
      unawaited(streams.last.close());
      await following.future;
      await pumpEventQueue();
    }

    await resumeWith([
      {'type': 'think', 'think': ''},
    ]);
    check(live().content).isNotEmpty();
    await resumeWith([
      {
        'type': 'tool_call',
        'tool_call': {
          'id': 'call-1',
          'name': 'ask_user_question',
          'args': '{"questions":[{"question":"Which city?"}]}',
        },
      },
    ]);
    online = false;
    unawaited(streams.last.close());
    check(await told()).isFalse();
    final run = container.read(libreChatRunRegistryProvider);
    await run.stop(run.forConversation('c1')!);

    final reply = container.read(chatMessagesProvider).last;
    check(reply.output ?? const []).any(
      (it) => it.has((item) => item['name'], 'name').equals(
        'ask_user_question',
      ),
    );
    check(reply.content).contains('ask_user_question');
  });
}
