/// A message sent to LibreChat, whose server took the request and said nothing
/// before the app ended: where its words are after the next start.
library;

import 'dart:async';
import 'dart:convert';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/composer/composer_draft_context.dart';
import 'package:conduit_core/features/chat/composer/left_in_box.dart';
import 'package:conduit_core/features/chat/composer/sent_messages.dart';
import 'package:conduit_core/features/chat/composer/stored_composer_item.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/services/chat_message_actions.dart';
import 'package:conduit_core/features/chat/services/chat_draft_queue.dart';
import 'package:conduit_core/features/chat/services/historical_message_regeneration.dart';
import 'package:conduit_core/features/librechat/models/librechat_server.dart';
import 'package:conduit_core/features/librechat/models/librechat_server_info.dart';
import 'package:conduit_core/features/librechat/providers/librechat_model_providers.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart';
import 'package:conduit_core/features/librechat/providers/librechat_sync_providers.dart';
import 'package:conduit_core/features/librechat/services/librechat_auth_service.dart';
import 'package:conduit_core/features/librechat/services/librechat_provenance.dart';
import 'package:conduit_core/features/librechat/services/librechat_stream_client.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/ports/secure_key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:conduit_core/sync/pull_sync.dart';
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:conduit_core/testing.dart';
import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import '../../support/scripted_librechat_chat.dart';

final class _Preferred extends PreferredBackendController {
  @override
  PreferredBackend build() => PreferredBackend.libreChat;
}

final class _Active extends ActiveConversationNotifier {
  @override
  Conversation? build() => null;
}

final class _IdleSyncEngine extends SyncEngine {
  @override
  Future<PullResult?> requestPull({required String reason}) =>
      Future<PullResult?>.value(null);
}

const _root = '00000000-0000-0000-0000-000000000000';

const _server = LibreChatServer(baseUrl: 'https://chat.example.com');

bool _isMessage(FakeLibreChatRequest request) =>
    request.method == 'POST' && request.path.startsWith('/api/agents/chat/');

/// The app over what is on the device, as often as it is started.
final class _Device {
  _Device() : this._(FakeLibreChatServer()..addUser());

  _Device._(this.fake) : chat = ScriptedLibreChat(fake);

  final FakeLibreChatServer fake;
  final ScriptedLibreChat chat;
  final secrets = InMemorySecureKeyValueStore();
  final libreChat = AppDatabase(NativeDatabase.memory());
  final openWebUi = AppDatabase(NativeDatabase.memory());
  final direct = AppDatabase(NativeDatabase.memory());
  late ProviderContainer app;
  var _running = false;

  Future<void> start() async {
    app = ProviderContainer(
      overrides: [
        ...openWebUiStorageOpenOverrides(database: openWebUi),
        preferredBackendProvider.overrideWith(_Preferred.new),
        secureStorageProvider.overrideWithValue(secrets),
        libreChatHttpAdapterProvider.overrideWithValue(fake),
        libreChatDatabaseProvider.overrideWith(
          (ref) => ref.watch(libreChatSessionProvider).asData?.value
                  is LibreChatSignedInState
              ? libreChat
              : null,
        ),
        directLocalDatabaseProvider.overrideWithValue(direct),
        isOnlineProvider.overrideWithValue(true),
        libreChatStopFallbackProvider.overrideWithValue(Duration.zero),
        activeConversationProvider.overrideWith(_Active.new),
        isAuthenticatedProvider2.overrideWithValue(false),
        reviewerModeProvider.overrideWithValue(false),
        socketServiceProvider.overrideWithValue(null),
        apiServiceProvider.overrideWithValue(null),
        syncEngineProvider.overrideWith(_IdleSyncEngine.new),
        legacyConversationCachePurgerProvider.overrideWith(
          (ref) => () async {},
        ),
      ],
    )..listen(chatMessagesProvider, (_, _) {});
    _running = true;
  }

  Future<void> signIn() async {
    final auth = LibreChatAuthService(_server, adapter: fake);
    final signedIn = await auth.signIn(
      email: 'dev@example.com',
      password: 'devpassword',
    ) as LibreChatSignedIn;
    auth.close();
    await app
        .read(libreChatAccountsProvider)
        .saveSignedIn(
          server: _server,
          session: signedIn.session,
          info: LibreChatServerInfo.fromJson(const {
            'appTitle': 'Harbour home',
            'emailLoginEnabled': true,
            'serverDomain': '',
          }),
        );
    await ready();
  }

  Future<void> ready() async {
    app
      ..listen(libreChatSessionProvider, (_, _) {})
      ..listen(libreChatModelCatalogProvider, (_, _) {});
    await app.read(libreChatSessionProvider.future);
    final catalog = await app.read(libreChatModelCatalogProvider.future);
    app.read(selectedModelProvider.notifier).set(catalog.single);
  }

  /// The app was closed, whatever it was waiting for, and is started again.
  Future<void> startAgain() async {
    end();
    await start();
    await ready();
  }

  /// The chat [id] is on the server, and read from it: [turns] is a question,
  /// its answer, and so on.
  Future<void> onTheServer(String id, List<String> turns) async {
    fake.addConversation(
      id,
      title: 'Kites',
      messageList: [
        for (final (at, text) in turns.indexed)
          {
            'messageId': '$id-$at',
            'parentMessageId': at == 0 ? _root : '$id-${at - 1}',
            'isCreatedByUser': at.isEven,
            'text': text,
            if (at.isOdd)
              'content': [
                {'type': 'text', 'text': text},
              ],
            'createdAt': '2026-12-28T10:00:0$at.000Z',
          },
      ],
    );
    await app.read(libreChatSyncEngineProvider)!.pullChat(id);
  }

  /// Opens the chat [id] of the account, as it is stored.
  Future<void> open(String id) async {
    final now = DateTime(2026, 12, 28);
    final messages = [
      for (final row in await libreChat.messagesDao.getForChat(id))
        ChatMessage(
          id: row.id,
          role: row.role,
          content: row.content,
          timestamp: now,
          metadata: {'parentId': row.parentId},
        ),
    ];
    app.read(activeConversationProvider.notifier).set(
      stampLibreChatProvenance(
        withChatStorageProvenance(
          Conversation(
            id: id,
            title: 'Kites',
            createdAt: now,
            updatedAt: now,
            messages: messages,
          ),
          ChatStorageKind.libreChat,
        ),
      ),
    );
  }

  /// The process is gone, whatever it was waiting for.
  void end() {
    if (_running) app.dispose();
    _running = false;
  }

  Future<void> close() async {
    end();
    for (final stream in chat.streams) {
      if (!stream.isClosed) await stream.close();
    }
    await libreChat.close();
    await openWebUi.close();
    await direct.close();
  }

  ComposerDraftContext get box => app.read(composerDraftContextProvider);

  /// What the message box of the chat on screen finds stored.
  Future<String> draft() async {
    final context = box;
    return await context.store!.read(context.scope, context.chatId) ?? '';
  }

  /// The messages the server was sent.
  Iterable<FakeLibreChatRequest> get messages =>
      fake.requests.where(_isMessage);
  int get asked => messages.length;

  Future<void> _until(FutureOr<bool> Function() reached) async {
    for (var tries = 0; tries < 400; tries++) {
      if (await reached()) return;
      await Future<void>.delayed(Duration.zero);
    }
    fail('It never came to that.');
  }

  Future<void> untilStored(String id) =>
      _until(() async => await libreChat.chatsDao.getChat(id) != null);

  Future<void> untilStreamed() => _until(() => chat.streams.isNotEmpty);

  Future<void> untilQuiet() => _until(
    () => app
        .read(chatMessagesProvider)
        .every((message) => !message.isStreaming),
  );

  /// Sends [words]. The message box is emptied at the press, as a host does
  /// that shows the message at once.
  Future<void> send(String words) async {
    final before = asked;
    press(words).ignore();
    await untilAsked(before + 1);
  }

  Future<void> press(String words) async {
    final context = box;
    await context.store!.save(context.scope, context.chatId, words);
    await context.store!.save(context.scope, context.chatId, '');
    await durableSend(app, words, null);
  }

  Future<void> untilTold(String words) {
    final told = Completer<void>();
    final listening = app.listen(streamingContentProvider, (_, said) {
      if (!told.isCompleted && (said?.contains(words) ?? false)) told.complete();
    }, fireImmediately: true);
    return told.future.whenComplete(listening.close);
  }

  Future<void> untilAsked(int times) => _until(() => asked == times);
}

void main() {
  late _Device device;
  late Completer<void> silence;

  setUpAll(() => driftRuntimeOptions.dontWarnAboutMultipleDatabases = true);

  setUp(() async {
    PreferencesStore.installLoader(() async => InMemoryKeyValueStore());
    await PreferencesStore.ensureInitialized();
    silence = Completer<void>();
    device = _Device();
    await device.start();
    await device.signIn();
  });

  tearDown(() async {
    if (!silence.isCompleted) silence.complete();
    await device.close();
    PreferencesStore.debugReset();
  });

  /// The server has the next message, and says nothing.
  void serverSaysNothing() => device.fake.beforeAnswer = (request) =>
      _isMessage(request) ? silence.future
      : Future<void>.value();

  test('a new chat has the words in its message box again', () async {
    serverSaysNothing();
    await device.send('Which knot holds a kite line?');

    await device.startAgain();

    check(await device.draft()).contains('Which knot holds a kite line?');
    check(device.asked, because: 'nothing is sent again by itself').equals(1);
    // Once: what the box had is the box's from then on.
    await device.box.store!.save(device.box.scope, device.box.chatId, '');
    check(await device.draft()).isEmpty();
  });

  test('a chat that is there has them, and the newer ones', () async {
    await device.onTheServer('kites', ['Shall we fly?', 'Yes.']);
    await device.open('kites');
    serverSaysNothing();
    await device.send('Who brings the long rope?');
    await device.box.store!.save(
      device.box.scope,
      device.box.chatId,
      jsonEncode({'v': 1, 'text': 'And the tail?'}),
    );

    await device.startAgain();
    await device.open('kites');

    check(await device.draft())
      ..contains('And the tail?')
      ..contains('Who brings the long rope?');
  });

  test('one that had arrived does not come back', () async {
    await device.onTheServer('kites', ['Shall we fly?', 'Yes.']);
    await device.open('kites');
    serverSaysNothing();
    await device.send('Who brings the long rope?');

    await device.startAgain();
    await device.onTheServer('kites', [
      'Shall we fly?',
      'Yes.',
      'Who brings the long rope?',
      'Kit does.',
    ]);
    await device.open('kites');

    check(await device.draft()).isEmpty();
  });

  test('nor one whose new chat the server had made', () async {
    serverSaysNothing();
    await device.send('Which knot holds a kite line?');
    final request = device.messages.single.data! as Map;
    final id = libreChatConversationStartedBy(
      userId: device.app.read(activeLibreChatAccountProvider)!.userId,
      clientRequestId: '${request['clientRequestId']}',
    );

    await device.startAgain();
    await device.onTheServer(id, ['Which knot holds a kite line?', 'A bowline.']);

    check(await device.draft()).isEmpty();
  });

  test('the same words asked before are no sign of it', () async {
    await device.onTheServer('kites', ['Shall we fly?', 'Yes.', 'Why?', 'Wind.']);
    await device.open('kites');
    serverSaysNothing();
    await device.send('Why?');

    await device.startAgain();
    await device.open('kites');

    check(await device.draft()).contains('Why?');
  });

  test('what was attached comes back with them', () async {
    final file = const StoredComposerFile(
      id: 'file-1',
      name: 'tides.txt',
      size: 5,
      kept: 'kept-tides.txt',
    ).encode();
    serverSaysNothing();
    final box = device.box;
    await box.store!.saveItems(box.scope, box.chatId, [file]);
    await device.send('What do the tides say?');
    await box.store!.saveItems(box.scope, box.chatId, const []);
    check(
      (await device.libreChat.composerItemsDao.everyPayload())
          .map(StoredComposerItem.keptName)
          .nonNulls,
      because: 'its copy is needed meanwhile',
    ).deepEquals(['kept-tides.txt']);

    await device.startAgain();

    check(await device.draft()).contains('What do the tides say?');
    final after = device.box;
    check(
      await after.store!.readItems(after.scope, after.chatId),
    ).deepEquals([file]);
  });

  test('one that the server took is not kept, the one after it is', () async {
    unawaited(durableSend(device.app, 'First', null));
    await device.untilStored('conv-new');
    await device.untilStreamed();
    device.chat
      ..created('u-1', 'First')
      ..text('a-1', 'Yes.');
    await device.onTheServer('conv-new', ['First', 'Yes.']);
    device.chat.finish('a-1', 'Yes.');
    await device.untilQuiet();
    serverSaysNothing();
    await device.send('Second');

    await device.startAgain();
    check(await device.draft(), because: "the new chat's").isEmpty();
    await device.open('conv-new');

    check(await device.draft())
      ..contains('Second')
      ..not((it) => it.contains('First'));
  });

  test('a refused one stays where the message box had it', () async {
    device.chat.startAnswers.add(
      (_) => FakeLibreChatResponse.json({'message': 'No.'}, statusCode: 403),
    );
    final box = device.box;
    final words = jsonEncode({'v': 1, 'text': 'May I?'});
    await box.store!.save(box.scope, box.chatId, words);

    await check(durableSend(device.app, 'May I?', null)).throws<Object>();
    // Written on meanwhile, and sent as something else.
    await box.store!.save(box.scope, box.chatId, '');

    await device.startAgain();
    check(await device.draft()).isEmpty();
  });

  test('a message box that still had it has it once', () async {
    const typed = 'Ask @Tide watch when it is low ';
    final box = device.box;
    final row = jsonEncode({
      'v': 1,
      'text': typed,
      'mentions': [
        {
          'start': 4,
          'end': 15,
          'idType': 'M',
          'id': 'tide-watch',
          'label': 'Tide watch',
          'kind': 'entity',
        },
      ],
    });
    await box.store!.save(box.scope, box.chatId, row);
    serverSaysNothing();
    durableSend(
      device.app,
      'Ask <@M:tide-watch|Tide watch> when it is low',
      null,
    ).ignore();
    await device.untilAsked(1);

    await device.startAgain();

    check(await device.draft()).equals(row);
  });

  test('whoever reads the draft meanwhile finds nothing of it', () async {
    await device.onTheServer('kites', ['Shall we fly?', 'Yes.']);
    await device.open('kites');
    device.chat.startAnswers.add(
      (_) => FakeLibreChatResponse.json({'message': 'No.'}, statusCode: 403),
    );
    serverSaysNothing();
    final sent = device.press('Who brings the long rope?');
    await device.untilAsked(1);

    // Two windows open the chat.
    check(
      await Future.wait([device.draft(), device.draft()]),
    ).deepEquals(['', '']);

    // And while it is being refused. Its message box has the words.
    silence.complete();
    final read = device.draft();
    await check(sent).throws<Object>();
    check(await read).isEmpty();
    check(await device.draft()).isEmpty();
  });

  test('one that failed is in its chat, and in the draft once that is left',
      () async {
    await device.onTheServer('kites', ['Shall we fly?', 'Yes.']);
    await device.open('kites');
    device.chat.startAnswers.add(
      (_) => FakeLibreChatResponse.json({'message': 'No.'}, statusCode: 403),
    );
    // Not from the message box: from the messages that waited.
    await check(
      durableSend(
        device.app,
        'Who brings the long rope?',
        null,
        contextAttachments: const [],
      ),
    ).throws<Object>();
    check(
      device.app.read(chatMessagesProvider).map((message) => message.content),
    ).contains('Who brings the long rope?');
    check(await device.draft()).isEmpty();

    device.app.read(activeConversationProvider.notifier).set(null);
    await device.open('kites');

    check(
      await Future.wait([device.draft(), device.draft()]),
    ).every((it) => it.contains('Who brings the long rope?'));
    final box = device.box;
    check(
      'rope'.allMatches((await box.store!.read(box.scope, box.chatId))!),
    ).length.equals(1);
  });

  test('one refused before it stood in its chat is in the draft again',
      () async {
    await device.onTheServer('kites', ['Shall we fly?', 'Yes.']);
    await device.open('kites');
    // As a host does that keeps the message itself.
    final sent = device.app
        .read(sentMessagesProvider)
        .keep(
          device.box,
          'Who brings the long rope?',
          model: StoredComposerModel.undecided,
          plain: true,
          takes: true,
        )!;
    await check(
      durableSend(device.app, 'Who brings the long rope?', [
        'a-file-of-before',
      ], sent: sent),
    ).throws<Object>();
    check(device.asked).equals(0);

    standsFailed(sent, device.app);
    await sent.putBack();

    check(await device.draft()).equals('Who brings the long rope?');
  });

  test('one sent once more from its chat is kept, too', () async {
    device.chat.startAnswers.add(
      (_) => FakeLibreChatResponse.json({'message': 'No.'}, statusCode: 403),
    );
    await check(device.press('Which knot?')).throws<Object>();
    serverSaysNothing();
    regenerateHistoricalMessageById(
      device.app,
      device.app.read(chatMessagesProvider).last.id,
    ).ignore();
    await device.untilAsked(2);

    await device.startAgain();

    check(await device.draft()).contains('Which knot?');
  });

  test('what the message box kept of one that failed is out of it once that was '
      'answered', () async {
    device.chat.startAnswers.add(
      (_) => FakeLibreChatResponse.json({'message': 'No.'}, statusCode: 403),
    );
    await check(device.press('Which knot?')).throws<Object>();
    final sent = device.app
        .read(chatMessagesProvider)
        .firstWhere((message) => message.role == 'user');
    var takes = 0;
    device.app.read(leftInBoxProvider).left(sent.id, () => takes++);
    void again() => unawaited(
      regenerateHistoricalMessageById(
        device.app,
        device.app.read(chatMessagesProvider).last.id,
      ).catchError((Object _) {}),
    );
    // Left there by an answer before.
    device.app.read(streamingContentProvider.notifier).set('A reef knot.');
    again();
    await device.untilStreamed();
    check(takes).equals(0);
    await device.app.read(stopGenerationSettledProvider)();
    await device.untilQuiet();
    check(
      device.app.read(chatMessagesProvider).last,
    ).has((message) => message.error, 'error').isNull();
    check(takes, because: 'stopped before its first word').equals(0);

    again();
    await device._until(() => device.chat.streams.length == 2);
    device.chat
      ..created('u-1', 'Which knot?')
      ..text('a-1', 'A bowline.');
    await device.untilTold('A bowline.');
    check(takes).equals(1);
  });

  test('sent once more from the chat it failed in, it is that one', () async {
    await device.onTheServer('kites', ['Shall we fly?', 'Yes.']);
    await device.open('kites');
    device.chat.startAnswers.add(
      (_) => FakeLibreChatResponse.json({'message': 'No.'}, statusCode: 403),
    );
    await check(
      durableSend(
        device.app,
        'Who brings the long rope?',
        null,
        contextAttachments: const [],
      ),
    ).throws<Object>();

    unawaited(
      regenerateHistoricalMessageById(
        device.app,
        device.app.read(chatMessagesProvider).last.id,
      ).catchError((Object _) {}),
    );
    await device.untilStreamed();
    await device.box.store!.flush();
    await device.startAgain();
    await device.open('kites');

    check(device.asked).equals(2);
    check(await device.draft()).isEmpty();
  });

  test('an edited message is in its chat\'s message box, once', () async {
    await device.onTheServer('kites', ['Shall we fly?', 'Yes.']);
    await device.open('kites');
    final arrived = Completer<void>();
    device.fake.beforeAnswer = (request) {
      if (!_isMessage(request)) return Future<void>.value();
      arrived.complete();
      return silence.future;
    };
    resendEditedUserMessage(
      device.app,
      messageId: device.app.read(chatMessagesProvider).first.id,
      newText: 'Shall we row?',
    ).ignore();
    await arrived.future;
    await device.box.store!.flush();

    await device.startAgain();
    await device.open('kites');

    final draft = await device.draft();
    check('Shall we row?'.allMatches(draft)).length.equals(1);
  });

  // What waits goes out as one message, whose words are those of all.
  for (final (how, then, back) in <(String, String, bool)>[
    ('while they wait', 'waits', true),
    ('as they go out, and nobody knows whether they came', 'unheard', true),
    ('as they go out, and the server has them', 'arrived', false),
    ('once the server took them', 'taken', false),
    ('after the server refused them', 'refused', true),
    ('after they were refused before they went out', 'kept', true),
  ]) {
    test('messages that waited, the app ended $how: ${back ? 'in the message '
                  'box, once' : 'in the chat alone'}', () async {
      await device.onTheServer('kites', ['Shall we fly?', 'Yes.']);
      await device.open('kites');
      device.app.listen(activeChatDraftQueueProvider, (_, _) {});
      unawaited(durableSend(device.app, 'Which knot?', null));
      await device.untilStreamed();
      device.chat
        ..created('kites-2', 'Which knot?', parent: 'kites-1')
        ..text('kites-3', 'A bowline.');
      final queue = device.app.read(chatDraftQueueProvider.notifier);
      queue
        ..enqueue('Who brings the rope?')
        ..enqueue('And the tail?');
      const all = 'Who brings the rope?\n\nAnd the tail?';
      const asked = ['Shall we fly?', 'Yes.', 'Which knot?', 'A bowline.'];

      switch (then) {
        case 'unheard' || 'arrived':
          serverSaysNothing();
        case 'refused':
          device.chat.startAnswers.add(
            (_) =>
                FakeLibreChatResponse.json({'message': 'No.'}, statusCode: 403),
          );
        case 'kept':
          device.app.read(selectedModelProvider.notifier).set(
            const Model(id: 'gone', name: 'Gone'),
          );
      }
      if (then != 'waits') {
        await device.onTheServer('kites', asked);
        device.chat.finish('kites-3', 'A bowline.');
        await switch (then) {
          'kept' => device._until(
            () =>
                device.app.read(activeChatDraftQueueProvider)?.admissionFailed ??
                false,
          ),
          'refused' => device._until(
            () =>
                device.asked == 2 &&
                device.app.read(chatMessagesProvider).last.error != null,
          ),
          'taken' => device._until(() => device.chat.streams.length == 2),
          _ => device.untilAsked(2),
        };
      }
      await pumpEventQueue();
      check(await device.draft(), because: 'the app runs').isEmpty();
      check(
        device.app.read(activeChatDraftQueueProvider)?.drafts.length ?? 0,
      ).equals(then == 'waits' || then == 'kept' ? 2 : 0);

      await device.startAgain();
      if (then == 'arrived') {
        await device.onTheServer('kites', [...asked, all, 'Kit does.']);
      }
      await device.open('kites');
      final draft = await device.draft();
      back
          ? check(jsonDecode(draft))
                .isA<Map<String, dynamic>>()
                .has((it) => it['text'], 'text')
                .equals(all)
          : check(draft).isEmpty();
      check(
        (await device.libreChat.select(device.libreChat.composerDrafts).get())
            .where((row) => row.scope.contains(':sent:')),
        because: 'nothing is left behind',
      ).isEmpty();
      check(device.asked, because: 'nothing goes by itself').equals(
        then == 'waits' || then == 'kept' ? 1 : 2,
      );
    });
  }

  group('a message its server refused', () {
    const words = 'Who brings the rope?';
    List<String> shown() => [
      for (final message in device.app.read(chatMessagesProvider))
        message.error == null ? message.content : '${message.content}(failed)',
    ];
    Future<void> refused() async {
      device.chat.startAnswers.add(
        (_) => FakeLibreChatResponse.json({'message': 'No.'}, statusCode: 403),
      );
      await check(
        durableSend(device.app, words, null, contextAttachments: const []),
      ).throws<Object>();
    }

    setUp(() async {
      await device.onTheServer('kites', ['Shall we fly?', 'Yes.']);
      await device.open('kites');
      await refused();
      check(shown()).deepEquals(['Shall we fly?', 'Yes.', words, '(failed)']);
    });

    test('stays below what another device said meanwhile, until it is sent '
        'again', () async {
      await device.onTheServer('kites', [
        'Shall we fly?',
        'Yes.',
        'When?',
        'At noon.',
      ]);
      await pumpEventQueue();
      check(shown()).deepEquals([
        'Shall we fly?',
        'Yes.',
        'When?',
        'At noon.',
        words,
        '(failed)',
      ]);
      check(await device.draft(), because: 'it is in the chat').isEmpty();

      unawaited(
        regenerateHistoricalMessageById(
          device.app,
          device.app.read(chatMessagesProvider).last.id,
        ),
      );
      await device.untilStreamed();
      check((device.chat.starts.last)['parentMessageId']).equals('kites-3');
      device.chat
        ..created('kites-4', words, parent: 'kites-3')
        ..text('kites-5', 'Kit does.');
      await device.onTheServer('kites', [
        'Shall we fly?',
        'Yes.',
        'When?',
        'At noon.',
        words,
        'Kit does.',
      ]);
      device.chat.finish('kites-5', 'Kit does.');
      await device.untilQuiet();
      await pumpEventQueue();
      check(shown()).deepEquals([
        'Shall we fly?',
        'Yes.',
        'When?',
        'At noon.',
        words,
        'Kit does.',
      ]);
    });

    test('is there once where the server has it after all', () async {
      await device.onTheServer('kites', [
        'Shall we fly?',
        'Yes.',
        words,
        'Kit does.',
      ]);
      await pumpEventQueue();
      check(shown()).deepEquals([
        'Shall we fly?',
        'Yes.',
        words,
        'Kit does.',
      ]);
      check(await device.draft()).isEmpty();
    });

    test('is not in another chat, and in the draft of its own once that is '
        'left', () async {
      await device.onTheServer('boats', ['Shall we sail?', 'No.']);
      await device.open('boats');
      check(shown()).deepEquals(['Shall we sail?', 'No.']);
      await device.open('kites');
      await device.onTheServer('kites', ['Shall we fly?', 'Yes.', 'When?', 'At noon.']);
      await pumpEventQueue();
      check(shown()).deepEquals(['Shall we fly?', 'Yes.', 'When?', 'At noon.']);
      check(await device.draft()).contains(words);
    });

    test('is not passed by one that waits behind it', () async {
      final gate = Completer<void>();
      device.fake.beforeAnswer = (request) =>
          _isMessage(request) ? gate.future : Future<void>.value();
      device.app.listen(activeChatDraftQueueProvider, (_, _) {});
      final going = refused();
      await device.untilAsked(2);
      device.app.read(chatDraftQueueProvider.notifier).enqueue('And the tail?');
      gate.complete();
      await going;
      await pumpEventQueue();
      await device.onTheServer('kites', [
        'Shall we fly?',
        'Yes.',
        'When?',
        'At noon.',
      ]);
      await pumpEventQueue();
      check(shown().last).equals('(failed)');
      check(device.app.read(activeChatDraftQueueProvider)!.held).isTrue();
      check(device.asked).equals(2);
    });
  });

  test('a deleted chat, and what was sent in it, leave nothing', () async {
    await device.onTheServer('kites', ['Shall we fly?', 'Yes.']);
    await device.open('kites');
    serverSaysNothing();
    await device.send('Who brings the long rope?');

    await device.startAgain();
    await device.libreChat.composerDraftsDao.deleteChatDraft('kites');

    final rows = await device.libreChat
        .select(device.libreChat.composerDrafts)
        .get();
    check(rows).isEmpty();
  });
}
