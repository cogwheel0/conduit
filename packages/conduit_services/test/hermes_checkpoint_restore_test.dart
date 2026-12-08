@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show chatMessagesProvider;
import 'package:conduit_core/features/chat/services/chat_turn_gate.dart'
    show chatQuietForTurnNow;
import 'package:conduit_core/features/chat/services/chat_draft_queue.dart'
    show chatDraftQueueSendProvider;
import 'package:conduit_core/features/chat/voice_mode/chat_voice_send.dart'
    show chatVoiceSendProvider;
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart'
    show hermesActiveSessionProvider;
import 'package:conduit_core/features/hermes/services/hermes_session_provenance.dart'
    show markNativeHermesConversation;
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show activeConversationProvider, openWebUiAuthSessionEpochProvider;
import 'package:conduit_core/features/hermes/services/hermes_desktop_transport.dart'
    show HermesDesktopRpcException;
import 'package:riverpod/riverpod.dart' show ProviderContainer;
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_hermes_gateway.dart';

const _chat = 'local:hermes_stored-1';

/// Restoring a Hermes checkpoint: bound to the connection it was confirmed
/// for, and an open chat shows the turns the restore took off as gone.
void main() {
  late Directory temporary;
  late CoreRuntime runtime;
  late FakeHermesGateway gateway;
  late EventBus events;
  late HermesService hermes;
  late TurnsService turns;

  /// The session's stored rows: two turns, then one after the restore.
  var rows = <Map<String, Object?>>[];

  setUpAll(() async {
    temporary = Directory.systemTemp.createTempSync('hermes-restore-test');
    runtime = await startTestCore(temporary);
    gateway = await FakeHermesGateway.start();
    gateway.rest['GET /api/sessions/stored-1/messages'] = (uri, _) => (
      200,
      {'messages': uri.queryParameters['offset'] == '0' ? rows : <Object?>[]},
    );
    events = EventBus();
    hermes = HermesService(runtime.container, events: events);
    turns = TurnsService(runtime.container, events, hermes: hermes);
    await hermes.saveSettings(
      HermesSettingsEdit(
        baseUrl: gateway.baseUrl,
        mode: 'desktop',
        legacyToken: 'token',
      ),
    );
  });

  // Each test's answers and routes on the shared gateway go with it.
  setUp(() {
    final answers = Map.of(gateway.answers);
    final rest = Map.of(gateway.rest);
    addTearDown(() {
      gateway.answers
        ..clear()
        ..addAll(answers);
      gateway.rest
        ..clear()
        ..addAll(rest);
    });
  });

  tearDownAll(() async {
    await turns.dispose();
    await gateway.close();
    await runtime.dispose();
    temporary.deleteSync(recursive: true);
  });

  HermesCheckpointRef ref({String? connection, String chatId = _chat}) =>
      HermesCheckpointRef(
        chatId: chatId,
        hash: 'b2c3d4e5f6a7',
        connection: connection ?? hermes.connection.current,
      );

  /// Puts [edit] in use, and the test's own connection back in teardown.
  /// Other credentials are the same gateway; another profile is another.
  Future<void> useConnection({
    String legacyToken = 'token',
    String desktopProfile = 'default',
  }) {
    addTearDown(
      () => hermes.saveSettings(
        HermesSettingsEdit(
          baseUrl: gateway.baseUrl,
          mode: 'desktop',
          legacyToken: 'token',
        ),
      ),
    );
    return hermes.saveSettings(
      HermesSettingsEdit(
        baseUrl: gateway.baseUrl,
        mode: 'desktop',
        legacyToken: legacyToken,
        desktopProfile: desktopProfile,
      ),
    );
  }

  /// Holds the next request for the session's messages; released in
  /// teardown too, so a failed check never leaves a request hanging.
  ({
    bool Function(Object? body) matches,
    Completer<void> arrived,
    Completer<void> release,
  })
  holdMessages() {
    final hold = gateway.holds['GET /api/sessions/stored-1/messages'] = (
      matches: (_) => true,
      arrived: Completer<void>(),
      release: Completer<void>(),
    );
    addTearDown(() {
      gateway.holds.remove('GET /api/sessions/stored-1/messages');
      if (!hold.release.isCompleted) hold.release.complete();
    });
    return hold;
  }

  /// Makes reading the session's messages fail until [serve] is put back;
  /// put back in teardown too.
  void failMessages() {
    final serve = gateway.rest['GET /api/sessions/stored-1/messages']!;
    addTearDown(
      () => gateway.rest['GET /api/sessions/stored-1/messages'] = serve,
    );
    gateway.rest['GET /api/sessions/stored-1/messages'] = (_, _) =>
        (500, {'detail': 'Synthetic failure'});
  }

  /// The chat's held scope after a restore that took two turns off and
  /// could not read the chat again: stale.
  Future<ProviderContainer> staleAfterRestore() async {
    rows = [
      {'id': 11, 'role': 'user', 'content': 'Draft the harbour notice'},
      {'id': 12, 'role': 'assistant', 'content': 'Drafted.'},
      {'id': 13, 'role': 'user', 'content': 'Now add the tide times'},
      {'id': 14, 'role': 'assistant', 'content': 'Added.'},
    ];
    final scope = await turns.holdScope(_chat);
    addTearDown(() => turns.releaseScope(_chat));
    scope
        .read(chatMessagesProvider.notifier)
        .setMessages(await hermes.transcript('stored-1', reload: true));
    gateway.answers['rollback.restore'] = (_) {
      rows = rows.take(2).toList();
      return {'success': true, 'history_removed': 2};
    };
    final serve = gateway.rest['GET /api/sessions/stored-1/messages']!;
    failMessages();
    final restored = await turns.restoreHermesCheckpoint(ref());
    gateway.rest['GET /api/sessions/stored-1/messages'] = serve;
    expect(restored.refreshed, isFalse);
    return scope;
  }

  /// A session opened past the list's page (a search hit) is listed with
  /// its row kept here; once deleted it is listed no more. Here, not with
  /// the other opened-session tests, as a delete needs the whole core.
  test('a session opened past the list is gone once deleted', () async {
    gateway.rest['GET /api/sessions'] = (uri, _) => (
      200,
      {
        'sessions': uri.queryParameters['archived'] == 'only'
            ? <Object?>[]
            : [
                {'id': 'stored-1', 'title': 'Ferry times'},
              ],
      },
    );
    gateway.rest['GET /api/sessions/stored-9'] = (_, _) =>
        (200, {'id': 'stored-9', 'title': 'Old harbour notes'});
    gateway.rest['DELETE /api/sessions/stored-9'] = (_, _) =>
        (200, {'ok': true});
    await hermes.sessions();
    final told = Completer<void>();
    addTearDown(
      events.tap((event, _, _) {
        if (event == ConduitEvents.hermesChanged && !told.isCompleted) {
          told.complete();
        }
      }),
    );
    hermes.setShown('w1/main', 'local:hermes_stored-9');
    addTearDown(() => hermes.setShown('w1/main', null));
    await told.future;
    Iterable<String> ids(HermesSessions listed) => [
      for (final session in [...listed.sessions, ...listed.archived])
        session.id,
    ];
    expect(ids(await hermes.sessions()), contains('stored-9'));

    expect(ids(await hermes.delete('stored-9')), isNot(contains('stored-9')));
    expect(ids(await hermes.sessions()), isNot(contains('stored-9')));
  });

  /// Deleted from a window's list, the session the app has open is left,
  /// as the phone's own list leaves it: nothing sends on into it.
  test('deleting the session the app has open leaves that chat', () async {
    gateway.rest['GET /api/sessions'] = (uri, _) => (
      200,
      {
        'sessions': uri.queryParameters['archived'] == 'only'
            ? <Object?>[]
            : [
                {'id': 'stored-8', 'title': 'Kite plans'},
              ],
      },
    );
    gateway.rest['DELETE /api/sessions/stored-8'] = (_, _) =>
        (200, {'ok': true});
    final container = runtime.container;
    container
        .read(activeConversationProvider.notifier)
        .set(
          markNativeHermesConversation(
            Conversation(
              id: 'local:hermes_stored-8',
              title: 'Kite plans',
              createdAt: DateTime.utc(2026, 1, 2),
              updatedAt: DateTime.utc(2026, 1, 2),
              metadata: const {
                'backend': 'hermes',
                'hermesSessionId': 'stored-8',
              },
            ),
          ),
        );
    container.read(hermesActiveSessionProvider.notifier).set('stored-8');
    addTearDown(() {
      container.read(activeConversationProvider.notifier).clear();
      container.read(hermesActiveSessionProvider.notifier).set(null);
    });
    await hermes.sessions();

    await hermes.delete('stored-8');

    expect(container.read(hermesActiveSessionProvider), isNull);
    expect(container.read(activeConversationProvider), isNull);
  });

  /// A chat of its own, which no other test here has held: its scope
  /// starts from the gateway's transcript.
  /// Ordering: a session kept past the list is opened, and its row is
  /// read again (held here); the session is deleted meanwhile; then the
  /// read answers with the row from before. It is never put back.
  test('a session deleted while its row is read is not listed again', () async {
    gateway.rest['GET /api/sessions'] = (uri, _) => (
      200,
      {
        'sessions': uri.queryParameters['archived'] == 'only'
            ? <Object?>[]
            : [
                {'id': 'stored-1', 'title': 'Ferry times'},
              ],
      },
    );
    gateway.rest['GET /api/sessions/stored-19'] = (_, _) =>
        (200, {'id': 'stored-19', 'title': 'Old harbour notes'});
    gateway.rest['DELETE /api/sessions/stored-19'] = (_, _) =>
        (200, {'ok': true});
    await hermes.sessions();
    final read = gateway.holds['GET /api/sessions/stored-19'] = (
      matches: (_) => true,
      arrived: Completer<void>(),
      release: Completer<void>(),
    );
    addTearDown(() {
      gateway.holds.remove('GET /api/sessions/stored-19');
      if (!read.release.isCompleted) read.release.complete();
    });
    hermes.setShown('w1/main', 'local:hermes_stored-19');
    addTearDown(() => hermes.setShown('w1/main', null));
    await read.arrived.future;

    // The delete begins while the row is being read; its own list read
    // waits for that read, so the late answer has been dealt with by the
    // time the delete answers.
    final deleted = Completer<void>();
    addTearDown(
      events.tap((event, _, _) {
        if (event == ConduitEvents.hermesChanged && !deleted.isCompleted) {
          deleted.complete();
        }
      }),
    );
    final deleting = hermes.delete('stored-19');
    // Released once the delete has taken the row off: the late answer lands
    // after it.
    await deleted.future;
    read.release.complete();
    final listed = await deleting;

    expect([
      for (final session in [...listed.sessions, ...listed.archived])
        session.id,
    ], isNot(contains('stored-19')));
  });

  test('a restore that took turns off shows the chat without them', () async {
    const chat = 'local:hermes_stored-2';
    var held = <Map<String, Object?>>[
      {'id': 21, 'role': 'user', 'content': 'Draft the harbour notice'},
      {'id': 22, 'role': 'assistant', 'content': 'Drafted.'},
      {'id': 23, 'role': 'user', 'content': 'Now add the tide times'},
      {'id': 24, 'role': 'assistant', 'content': 'Added.'},
    ];
    gateway.rest['GET /api/sessions/stored-2/messages'] = (uri, _) => (
      200,
      {'messages': uri.queryParameters['offset'] == '0' ? held : <Object?>[]},
    );
    addTearDown(
      () => gateway.rest.remove('GET /api/sessions/stored-2/messages'),
    );
    // A window follows the chat's work: its scope stays open.
    final scope = await turns.holdScope(chat);
    addTearDown(() => turns.releaseScope(chat));
    expect(scope.read(chatMessagesProvider), hasLength(4));

    gateway.answers['rollback.restore'] = (_) {
      held = held.take(2).toList();
      return {
        'success': true,
        'restored_files': ['notice.md'],
        'history_removed': 2,
      };
    };
    final restored = await turns.restoreHermesCheckpoint(ref(chatId: chat));

    expect(restored.historyRemoved, 2);
    expect(scope.read(chatMessagesProvider).map((m) => m.content), [
      'Draft the harbour notice',
      'Drafted.',
    ]);
    expect(turns.openMessages(chat)!.map((m) => m.content), [
      'Draft the harbour notice',
      'Drafted.',
    ]);
  });

  /// Ordering: the restore lands on the gateway and takes turns off, then
  /// reading the chat again fails. The restore stands (the result says so,
  /// not refreshed); the held copy, which still shows the removed turns, is
  /// not kept as current, so the chat's next read is the gateway's.
  test(
    'a restore whose reload fails says so and keeps no stale copy',
    () async {
      rows = [
        {'id': 11, 'role': 'user', 'content': 'Draft the harbour notice'},
        {'id': 12, 'role': 'assistant', 'content': 'Drafted.'},
        {'id': 13, 'role': 'user', 'content': 'Now add the tide times'},
        {'id': 14, 'role': 'assistant', 'content': 'Added.'},
      ];
      final scope = await turns.holdScope(_chat);
      addTearDown(() => turns.releaseScope(_chat));
      // The scope an earlier test left shows the gateway's turns again.
      scope
          .read(chatMessagesProvider.notifier)
          .setMessages(await hermes.transcript('stored-1', reload: true));
      expect(scope.read(chatMessagesProvider), hasLength(4));
      gateway.answers['rollback.restore'] = (_) {
        rows = rows.take(2).toList();
        return {'success': true, 'history_removed': 2};
      };
      final read = gateway.rest['GET /api/sessions/stored-1/messages']!;
      failMessages();

      final restored = await turns.restoreHermesCheckpoint(ref());

      expect(restored.success, isTrue);
      expect(restored.historyRemoved, 2);
      expect(restored.refreshed, isFalse);
      expect(scope.read(chatMessagesProvider), isEmpty);

      // Opened again: the gateway answers now. The chat shows the restored
      // conversation, and the turns act on the messages it shows.
      gateway.rest['GET /api/sessions/stored-1/messages'] = read;
      final chats = ChatsService(
        runtime.container,
        events: events,
        hermes: hermes,
      )..turns = turns;
      addTearDown(chats.dispose);
      final shown = await chats.get(_chat);
      expect(shown!.messages.map((m) => m.content), [
        'Draft the harbour notice',
        'Drafted.',
      ]);
      expect(
        scope.read(chatMessagesProvider).map((m) => m.id),
        shown.messages.map((m) => m.id),
      );
      gateway.answers['config.get'] = (_) => {'value': 'medium'};
      final submitted = Completer<Map<String, dynamic>>();
      gateway.answers['prompt.submit'] = (params) {
        if (!submitted.isCompleted) submitted.complete(params);
        return {'status': 'streaming'};
      };
      Object? refused;
      try {
        await turns.edit(
          EditTurn(
            chatId: _chat,
            messageId: shown.messages.first.id,
            text: 'Draft the ferry notice',
          ),
        );
      } on RpcError catch (error) {
        refused = error.code;
      }
      expect(refused, isNull);
      // The edit went to the session, cut before the edited turn.
      final submit = await submitted.future;
      expect(submit['text'], 'Draft the ferry notice');
      // Its answer ends, as Hermes ends a turn.
      final finished = Completer<void>();
      addTearDown(
        events.tap((event, _, _) {
          if (event == ConduitEvents.turnFinished && !finished.isCompleted) {
            finished.complete();
          }
        }),
      );
      for (final (type, payload) in <(String, Map<String, Object?>)>[
        ('message.start', {}),
        ('message.complete', {'text': 'Drafted again.'}),
        ('session.info', {'running': false}),
      ]) {
        gateway.event('rt-stored-1', type, payload);
      }
      await finished.future;
    },
  );

  /// Session [id]'s chat, held, showing the gateway's four messages: a
  /// session of the test's own, which no other test here has read.
  Future<_Held> heldWithFourTurns(String id) async {
    final held = _Held(id);
    gateway.rest['GET /api/sessions/$id/messages'] = (uri, _) => (
      200,
      {
        'messages': uri.queryParameters['offset'] == '0'
            ? held.rows
            : <Object?>[],
      },
    );
    addTearDown(() => gateway.rest.remove('GET /api/sessions/$id/messages'));
    held.scope = await turns.holdScope(held.chat);
    addTearDown(() => turns.releaseScope(held.chat));
    expect(held.scope.read(chatMessagesProvider), hasLength(4));
    return held;
  }

  /// [method]'s answer: the gateway takes [held]'s turns after the first
  /// two off, then its connection drops before it answers.
  void applyThenDrop(String method, _Held held, {void Function()? then}) {
    gateway.answers[method] = (_) {
      held.rows = held.rows.take(2).toList();
      then?.call();
      unawaited(gateway.dropSockets());
      return Completer<Object?>().future;
    };
    addTearDown(() => gateway.answers.remove(method));
  }

  /// [held]'s chat as a window opens it, then an Edit of its first
  /// question: it goes to the session and its answer ends.
  Future<void> openThenEdit(_Held held) async {
    final chats = ChatsService(
      runtime.container,
      events: events,
      hermes: hermes,
    )..turns = turns;
    addTearDown(chats.dispose);
    final shown = await chats.get(held.chat);
    expect(shown!.messages.map((m) => m.content), [
      'Draft the harbour notice',
      'Drafted.',
    ]);
    gateway.answers['config.get'] = (_) => {'value': 'medium'};
    final submitted = Completer<Map<String, dynamic>>();
    gateway.answers['prompt.submit'] = (params) {
      if (!submitted.isCompleted) submitted.complete(params);
      return {'status': 'streaming'};
    };
    final finished = Completer<void>();
    addTearDown(
      events.tap((event, _, _) {
        if (event == ConduitEvents.turnFinished && !finished.isCompleted) {
          finished.complete();
        }
      }),
    );
    await turns.edit(
      EditTurn(
        chatId: held.chat,
        messageId: shown.messages.first.id,
        text: 'Draft the ferry notice',
      ),
    );
    expect((await submitted.future)['text'], 'Draft the ferry notice');
    for (final (type, payload) in <(String, Map<String, Object?>)>[
      ('message.start', {}),
      ('message.complete', {'text': 'Drafted again.'}),
      ('session.info', {'running': false}),
    ]) {
      gateway.event('rt-${held.id}', type, payload);
    }
    await finished.future;
  }

  /// Ordering: a window opens a chat not open yet (its transcript read
  /// held here); a restore of the same chat is asked meanwhile, then the
  /// read ends. The window and the restore act on one scope, so the window
  /// never holds a second copy with the turns the restore took off.
  test(
    'a window and a restore opening the same chat share one scope',
    () async {
      const id = 'stored-34';
      const chat = 'local:hermes_$id';
      final held = _Held(id);
      gateway.rest['GET /api/sessions/$id/messages'] = (uri, _) => (
        200,
        {
          'messages': uri.queryParameters['offset'] == '0'
              ? held.rows
              : <Object?>[],
        },
      );
      addTearDown(() => gateway.rest.remove('GET /api/sessions/$id/messages'));
      final read = gateway.holds['GET /api/sessions/$id/messages'] = (
        matches: (_) => true,
        arrived: Completer<void>(),
        release: Completer<void>(),
      );
      addTearDown(() {
        gateway.holds.remove('GET /api/sessions/$id/messages');
        if (!read.release.isCompleted) read.release.complete();
      });
      gateway.answers['rollback.restore'] = (_) {
        held.rows = held.rows.take(2).toList();
        return {'success': true, 'history_removed': 2};
      };
      addTearDown(() => gateway.answers.remove('rollback.restore'));

      final opening = turns.holdScope(chat);
      addTearDown(() => turns.releaseScope(chat));
      await read.arrived.future;
      final restoring = turns.restoreHermesCheckpoint(ref(chatId: chat));
      read.release.complete();
      final scope = await opening;
      expect((await restoring).historyRemoved, 2);

      expect(turns.scopeOf(chat), same(scope));
      expect(scope.read(chatMessagesProvider).map((m) => m.content), [
        'Draft the harbour notice',
        'Drafted.',
      ]);
    },
  );

  /// Session [id]'s messages, served from [held]'s rows, and its next read
  /// held (released in teardown too).
  ({Completer<void> arrived, Completer<void> release}) serveAndHold(
    String id,
    _Held held,
  ) {
    gateway.rest['GET /api/sessions/$id/messages'] = (uri, _) => (
      200,
      {
        'messages': uri.queryParameters['offset'] == '0'
            ? held.rows
            : <Object?>[],
      },
    );
    final read = gateway.holds['GET /api/sessions/$id/messages'] = (
      matches: (_) => true,
      arrived: Completer<void>(),
      release: Completer<void>(),
    );
    addTearDown(() {
      gateway.holds.remove('GET /api/sessions/$id/messages');
      if (!read.release.isCompleted) read.release.complete();
    });
    return (arrived: read.arrived, release: read.release);
  }

  /// Ordering: a request of one account opens a chat (its transcript read
  /// held); the account in charge changes; a request of the account now in
  /// charge asks for the same chat. It opens the chat for itself, and is
  /// never refused for the other account; the first request is.
  test('a request never inherits another account\'s open of the same '
      'chat', () async {
    const id = 'stored-35';
    const chat = 'local:hermes_$id';
    final read = serveAndHold(id, _Held(id));
    final first = turns
        .holdScope(chat)
        .then<Object?>((_) => null, onError: (Object error) => error);
    await read.arrived.future;

    runtime.container.invalidate(openWebUiAuthSessionEpochProvider);
    final second = turns.holdScope(chat);
    addTearDown(() => turns.releaseScope(chat));
    read.release.complete();

    final scope = await second;
    expect(turns.scopeOf(chat), same(scope));
    expect(
      await first,
      isA<RpcError>().having(
        (e) => e.code,
        'code',
        ConduitErrorCodes.sessionExpired,
      ),
    );
  });

  /// A shared open that fails for the chat itself (its transcript could
  /// not be read) fails every request that joined it, and leaves nothing
  /// open: the next request opens the chat afresh.
  test('a shared open that fails leaves nothing, and the next opens '
      'afresh', () async {
    const id = 'stored-36';
    const chat = 'local:hermes_$id';
    final held = _Held(id);
    final read = serveAndHold(id, held);
    final failing = gateway.rest['GET /api/sessions/$id/messages']!;
    gateway.rest['GET /api/sessions/$id/messages'] = (_, _) =>
        (500, {'detail': 'Synthetic failure'});
    final first = turns
        .holdScope(chat)
        .then<Object?>((_) => null, onError: (Object error) => error);
    await read.arrived.future;
    final second = turns
        .holdScope(chat)
        .then<Object?>((_) => null, onError: (Object error) => error);
    read.release.complete();

    expect(await first, isNotNull);
    expect(await second, isNotNull);
    expect(turns.scopeOf(chat), isNull);

    gateway.rest['GET /api/sessions/$id/messages'] = failing;
    final scope = await turns.holdScope(chat);
    addTearDown(() => turns.releaseScope(chat));
    expect(scope.read(chatMessagesProvider), hasLength(4));
  });

  /// Refused as an outcome not known: the window says it may have been
  /// made, not that it failed.
  Matcher cutOff({bool refreshed = true}) => throwsA(
    isA<RpcError>()
        .having((e) => e.args['reason'], 'reason', 'outcomeUnknown')
        .having((e) => e.args['refreshed'], 'refreshed', '$refreshed'),
  );

  /// What makes [held]'s transcript unreadable ([fail]) and readable again
  /// ([back], in teardown too).
  ({void Function() fail, void Function() back}) readsOf(_Held held) {
    final key = 'GET /api/sessions/${held.id}/messages';
    final serve = gateway.rest[key]!;
    void back() => gateway.rest[key] = serve;
    addTearDown(back);
    return (
      fail: () =>
          gateway.rest[key] = (_, _) => (500, {'detail': 'Synthetic failure'}),
      back: back,
    );
  }

  /// [held]'s chat as a window asks for it: refused while it cannot be
  /// read, showing nothing of what it held before.
  Future<void> expectNotShown(_Held held) async {
    final chats = ChatsService(
      runtime.container,
      events: events,
      hermes: hermes,
    )..turns = turns;
    addTearDown(chats.dispose);
    await expectLater(
      chats.get(held.chat),
      throwsA(
        isA<RpcError>().having(
          (e) => e.args['reason'],
          'reason',
          'staleNotRead',
        ),
      ),
    );
  }

  /// Ordering: the gateway applies the restore, taking two turns off, and
  /// its connection drops before it answers. Here it is not known whether
  /// the restore was made: the failure is reported, the held copy is no
  /// longer current, the chat's next read is the gateway's, and an Edit
  /// acts on the messages that read shows.
  test('a restore cut off after the gateway applied it shows the chat as '
      'the gateway has it', () async {
    final held = await heldWithFourTurns('stored-31');
    applyThenDrop('rollback.restore', held);

    await expectLater(
      turns.restoreHermesCheckpoint(ref(chatId: held.chat)),
      cutOff(),
    );

    expect(held.scope.read(chatMessagesProvider).map((m) => m.content), [
      'Draft the harbour notice',
      'Drafted.',
    ]);
    await openThenEdit(held);
  });

  /// As above, and the chat cannot be read again then: the window is told
  /// it was not refreshed, the chat shows nothing it held before, and its
  /// next read once the gateway answers is the gateway's.
  test('a restore cut off whose chat cannot be read again is shown as not '
      'refreshed', () async {
    final held = await heldWithFourTurns('stored-37');
    final reads = readsOf(held);
    applyThenDrop('rollback.restore', held, then: reads.fail);

    await expectLater(
      turns.restoreHermesCheckpoint(ref(chatId: held.chat)),
      cutOff(refreshed: false),
    );

    expect(held.scope.read(chatMessagesProvider), isEmpty);
    expect(turns.openMessages(held.chat), isNull);
    await expectNotShown(held);
    reads.back();
    await openThenEdit(held);
  });

  /// A restore the gateway refuses outright changed nothing: the chat
  /// keeps what it shows, current, and is not read again.
  test('a restore the gateway refuses changes nothing', () async {
    final held = await heldWithFourTurns('stored-32');
    gateway.answers['rollback.restore'] = (_) =>
        const FakeRpcRefusal(4009, 'Synthetic refusal');
    addTearDown(() => gateway.answers.remove('rollback.restore'));
    final reads = gateway.restCalls.length;

    await expectLater(
      turns.restoreHermesCheckpoint(ref(chatId: held.chat)),
      throwsA(
        isA<HermesDesktopRpcException>().having(
          (e) => e.deliveryAmbiguous,
          'deliveryAmbiguous',
          isFalse,
        ),
      ),
    );

    expect(held.scope.read(chatMessagesProvider), hasLength(4));
    expect(turns.openMessages(held.chat), hasLength(4));
    expect([
      for (final (_, uri, _) in gateway.restCalls.skip(reads))
        if (uri.path.endsWith('/messages')) uri.path,
    ], isEmpty);
  });

  /// As for a restore: an Undo cut off after the gateway made it leaves
  /// the chat to be read again, not showing the turn it took off.
  test('an undo cut off after the gateway made it shows the chat as the '
      'gateway has it', () async {
    final held = await heldWithFourTurns('stored-33');
    applyThenDrop('session.undo', held);

    await expectLater(turns.undoHermes(ChatRef(id: held.chat)), cutOff());

    expect(held.scope.read(chatMessagesProvider), hasLength(2));
    await openThenEdit(held);
  });

  test('an undo cut off whose chat cannot be read again is shown as not '
      'refreshed', () async {
    final held = await heldWithFourTurns('stored-38');
    final reads = readsOf(held);
    // Unreadable once the undo went out (it reads the chat first itself).
    applyThenDrop('session.undo', held, then: reads.fail);

    await expectLater(
      turns.undoHermes(ChatRef(id: held.chat)),
      cutOff(refreshed: false),
    );

    expect(held.scope.read(chatMessagesProvider), isEmpty);
    expect(turns.openMessages(held.chat), isNull);
    await expectNotShown(held);
    reads.back();
    await openThenEdit(held);
  });

  /// Ordering: an Undo is cut off after the gateway made it, and the chat
  /// is read again (held here); another request for the chat arrives while
  /// that read is out. It is refused, as during a restore's reload, or the
  /// read would replace the turn it starts with the older transcript.
  test('nothing else changes the chat while an undo cut off reloads '
      'it', () async {
    final held = await heldWithFourTurns('stored-39');
    final key = 'GET /api/sessions/${held.id}/messages';
    final reload = (
      matches: (Object? _) => true,
      arrived: Completer<void>(),
      release: Completer<void>(),
    );
    addTearDown(() {
      gateway.holds.remove(key);
      if (!reload.release.isCompleted) reload.release.complete();
    });
    // Held once the undo went out (it reads the chat first itself).
    applyThenDrop(
      'session.undo',
      held,
      then: () => gateway.holds[key] = reload,
    );

    final undoing = expectLater(
      turns.undoHermes(ChatRef(id: held.chat)),
      cutOff(),
    );
    await reload.arrived.future;
    await expectLater(
      turns.edit(
        EditTurn(chatId: held.chat, messageId: 'gone', text: 'Ferry notice'),
      ),
      throwsA(
        isA<RpcError>().having(
          (e) => e.code,
          'code',
          ConduitErrorCodes.conflict,
        ),
      ),
    );
    reload.release.complete();
    await undoing;
    expect(held.scope.read(chatMessagesProvider), hasLength(2));
    await openThenEdit(held);
  });

  /// A stale chat read while Hermes is off is no read. It stays
  /// stale, shows nothing it held, and once Hermes is on again its next
  /// read is the gateway's, and an Edit goes out on it.
  test('a stale chat stays stale while Hermes is off', () async {
    await staleAfterRestore();
    addTearDown(
      () => hermes.saveSettings(
        HermesSettingsEdit(
          baseUrl: gateway.baseUrl,
          mode: 'desktop',
          legacyToken: 'token',
        ),
      ),
    );
    await hermes.saveSettings(
      HermesSettingsEdit(
        enabled: false,
        baseUrl: gateway.baseUrl,
        mode: 'desktop',
        legacyToken: 'token',
      ),
    );
    final chats = ChatsService(
      runtime.container,
      events: events,
      hermes: hermes,
    )..turns = turns;
    addTearDown(chats.dispose);

    await expectLater(
      chats.get(_chat),
      throwsA(
        isA<RpcError>().having(
          (e) => e.args['reason'],
          'reason',
          'staleNotRead',
        ),
      ),
    );
    expect(turns.openMessages(_chat), isNull);

    await hermes.saveSettings(
      HermesSettingsEdit(
        baseUrl: gateway.baseUrl,
        mode: 'desktop',
        legacyToken: 'token',
      ),
    );
    final shown = await chats.get(_chat);
    expect(shown!.messages.map((m) => m.content), [
      'Draft the harbour notice',
      'Drafted.',
    ]);
    expect(turns.openMessages(_chat), hasLength(2));
  });

  /// A queued batch that goes out on a stale chat reads it again first, as
  /// typed words and words said in a call do: it lands after the gateway's
  /// turns, not in an empty chat.
  test('a queued batch reads a stale chat again first', () async {
    final scope = await staleAfterRestore();
    gateway.answers['config.get'] = (_) => {'value': 'medium'};
    final submitted = Completer<void>();
    gateway.answers['prompt.submit'] = (_) {
      if (!submitted.isCompleted) submitted.complete();
      return {'status': 'streaming'};
    };
    final finished = Completer<void>();
    addTearDown(
      events.tap((event, _, _) {
        if (event == ConduitEvents.turnFinished && !finished.isCompleted) {
          finished.complete();
        }
      }),
    );

    final batch = scope.read(chatDraftQueueSendProvider)(
      null,
      'Add the ferry times',
      const <String>[],
      attachmentStates: const [],
    );
    await submitted.future;

    expect(scope.read(chatMessagesProvider).map((m) => m.content).take(3), [
      'Draft the harbour notice',
      'Drafted.',
      'Add the ferry times',
    ]);
    for (final (type, payload) in <(String, Map<String, Object?>)>[
      ('message.start', {}),
      ('message.complete', {'text': 'Added them.'}),
      ('session.info', {'running': false}),
    ]) {
      gateway.event('rt-stored-1', type, payload);
    }
    await batch;
    await finished.future;
  });

  /// A client rebuilt for the same gateway (other credentials): a chat a
  /// restore left stale is still that gateway's. Its next read installs
  /// the gateway's transcript, and an Edit goes out on it.
  test('a stale chat is read again and edited after its client is '
      'rebuilt for the same gateway', () async {
    final scope = await staleAfterRestore();
    await useConnection(legacyToken: 'renewed-token');
    final chats = ChatsService(
      runtime.container,
      events: events,
      hermes: hermes,
    )..turns = turns;
    addTearDown(chats.dispose);

    final shown = await chats.get(_chat);

    expect(shown!.messages.map((m) => m.content), [
      'Draft the harbour notice',
      'Drafted.',
    ]);
    expect(turns.openMessages(_chat), hasLength(2));
    expect(scope.read(chatMessagesProvider), hasLength(2));
    gateway.answers['config.get'] = (_) => {'value': 'medium'};
    final submitted = Completer<Map<String, dynamic>>();
    gateway.answers['prompt.submit'] = (params) {
      if (!submitted.isCompleted) submitted.complete(params);
      return {'status': 'streaming'};
    };
    final finished = Completer<void>();
    addTearDown(
      events.tap((event, _, _) {
        if (event == ConduitEvents.turnFinished && !finished.isCompleted) {
          finished.complete();
        }
      }),
    );
    await turns.edit(
      EditTurn(
        chatId: _chat,
        messageId: shown.messages.first.id,
        text: 'Draft the ferry notice',
      ),
    );
    expect((await submitted.future)['text'], 'Draft the ferry notice');
    for (final (type, payload) in <(String, Map<String, Object?>)>[
      ('message.start', {}),
      ('message.complete', {'text': 'Drafted again.'}),
      ('session.info', {'running': false}),
    ]) {
      gateway.event('rt-stored-1', type, payload);
    }
    await finished.future;
  });

  /// Another gateway in use: the stale chat stays stale, for its own.
  test('another gateway leaves a stale chat stale', () async {
    await staleAfterRestore();
    await useConnection(desktopProfile: 'synthetic-other');
    final chats = ChatsService(
      runtime.container,
      events: events,
      hermes: hermes,
    )..turns = turns;
    addTearDown(chats.dispose);

    await chats.get(_chat);

    expect(turns.openMessages(_chat), isNull);
  });

  /// Ordering: a restore leaves the chat stale; an Edit reads it again
  /// first (the read held here). While that read is out, a queued send
  /// must not be admitted, or the installed read would drop its message:
  /// the chat is not quiet for the core's own sends until the read is in.
  test('nothing is admitted while a stale chat is read again', () async {
    final scope = await staleAfterRestore();
    final read = holdMessages();
    gateway.answers['config.get'] = (_) => {'value': 'medium'};
    final editing = turns.edit(
      const EditTurn(chatId: _chat, messageId: 'gone', text: 'Ferry notice'),
    );
    await read.arrived.future;

    expect(chatQuietForTurnNow(scope), isFalse);

    read.release.complete();
    // The message named is not in the read: refused, as any edit of a
    // message the chat does not hold.
    await expectLater(
      editing,
      throwsA(
        isA<RpcError>().having(
          (e) => e.code,
          'code',
          ConduitErrorCodes.notFound,
        ),
      ),
    );
    expect(scope.read(chatMessagesProvider), hasLength(2));
  });

  /// Ordering: a restore leaves the chat stale; words said in a call go
  /// out. As a typed turn does, they read the chat again first, so they
  /// land after the gateway's turns, not in an empty chat.
  test('words said in a call read a stale chat again first', () async {
    final scope = await staleAfterRestore();
    gateway.answers['config.get'] = (_) => {'value': 'medium'};
    final submitted = Completer<void>();
    gateway.answers['prompt.submit'] = (_) {
      if (!submitted.isCompleted) submitted.complete();
      return {'status': 'streaming'};
    };
    final finished = Completer<void>();
    addTearDown(
      events.tap((event, _, _) {
        if (event == ConduitEvents.turnFinished && !finished.isCompleted) {
          finished.complete();
        }
      }),
    );

    final words = scope.read(chatVoiceSendProvider)(
      null,
      'Add the ferry times',
    );
    await submitted.future;

    expect(scope.read(chatMessagesProvider).map((m) => m.content).take(3), [
      'Draft the harbour notice',
      'Drafted.',
      'Add the ferry times',
    ]);
    for (final (type, payload) in <(String, Map<String, Object?>)>[
      ('message.start', {}),
      ('message.complete', {'text': 'Added them.'}),
      ('session.info', {'running': false}),
    ]) {
      gateway.event('rt-stored-1', type, payload);
    }
    await words;
    await finished.future;
  });

  /// Ordering: words said in a call wait while a stale chat is read again
  /// (held here); Stop comes during that read. The words were stopped:
  /// they never reach the gateway once the read ends.
  test('words stopped while a stale chat is read again are not sent', () async {
    final scope = await staleAfterRestore();
    gateway.answers['config.get'] = (_) => {'value': 'medium'};
    final submits = gateway.calls.where((c) => c.$1 == 'prompt.submit').length;
    final read = holdMessages();

    final words = scope.read(chatVoiceSendProvider)(
      null,
      'Add the ferry times',
    );
    await read.arrived.future;
    // Stop marks the words dropped at once, then waits for their send to
    // settle, which the held read keeps from happening until it ends.
    final stopping = turns.stop(_chat);
    await pumpEventQueue();
    read.release.complete();
    await stopping;

    await expectLater(
      words,
      throwsA(
        isA<RpcError>().having((e) => e.args['reason'], 'reason', 'stopped'),
      ),
    );
    expect(
      gateway.calls.where((c) => c.$1 == 'prompt.submit'),
      hasLength(submits),
    );
  });

  /// Ordering: an edit is admitted and holds the chat (here while it reads
  /// the stale chat again); a restore or an undo asked meanwhile is refused,
  /// and never reaches the gateway, so neither it nor its reload can replace
  /// what the edit writes.
  test('a restore or an undo is refused while another request holds the '
      'chat', () async {
    await staleAfterRestore();
    final read = holdMessages();
    final editing = turns.edit(
      const EditTurn(chatId: _chat, messageId: 'gone', text: 'Ferry notice'),
    );
    await read.arrived.future;
    final asked = gateway.calls.where((c) => c.$1 == 'rollback.restore').length;
    final undos = gateway.paramsOf('session.undo').length;

    await expectLater(
      turns.restoreHermesCheckpoint(ref()),
      throwsA(
        isA<RpcError>().having(
          (e) => e.code,
          'code',
          ConduitErrorCodes.conflict,
        ),
      ),
    );
    expect(
      gateway.calls.where((c) => c.$1 == 'rollback.restore'),
      hasLength(asked),
    );
    await expectLater(
      turns.undoHermes(const ChatRef(id: _chat)),
      throwsA(
        isA<RpcError>().having(
          (e) => e.code,
          'code',
          ConduitErrorCodes.conflict,
        ),
      ),
    );
    expect(gateway.paramsOf('session.undo'), hasLength(undos));

    read.release.complete();
    await expectLater(editing, throwsA(isA<RpcError>()));
  });

  /// Ordering: a window asks for a chat not open here (its transcript read
  /// held); a restore takes turns off and shows the chat without them; then
  /// the first read ends, with the transcript from before the restore. The
  /// window is given the chat as the restore left it.
  test('a read that began before a restore is not what the window is '
      'given', () async {
    const id = 'stored-41';
    final held = _Held(id);
    final read = serveAndHold(id, held);
    final chats = ChatsService(
      runtime.container,
      events: events,
      hermes: hermes,
    )..turns = turns;
    addTearDown(chats.dispose);
    final opening = chats.get(held.chat);
    await read.arrived.future;

    final before = List.of(held.rows);
    gateway.answers['rollback.restore'] = (_) {
      held.rows = held.rows.take(2).toList();
      return {'success': true, 'history_removed': 2};
    };
    final restored = await turns.restoreHermesCheckpoint(
      ref(chatId: held.chat),
    );
    expect(restored.refreshed, isTrue);
    // The first read answers with what the gateway held before.
    var answered = 0;
    gateway.rest['GET /api/sessions/$id/messages'] = (uri, _) => (
      200,
      {
        'messages': uri.queryParameters['offset'] != '0'
            ? <Object?>[]
            : answered++ == 0
            ? before
            : held.rows,
      },
    );
    read.release.complete();

    expect(
      [for (final message in (await opening)!.messages) message.content],
      ['Draft the harbour notice', 'Drafted.'],
    );
  });

  /// Ordering: the chat is stale; a read starts (held here); a second
  /// restore takes more turns off and cannot read the chat again; then the
  /// first read ends, with the transcript from before the second restore.
  /// It must not be installed: the chat stays stale and shows nothing the
  /// gateway took off.
  test('a read that began before a later restore is not installed', () async {
    final scope = await staleAfterRestore();
    final chats = ChatsService(
      runtime.container,
      events: events,
      hermes: hermes,
    )..turns = turns;
    addTearDown(chats.dispose);
    final beforeSecond = List.of(rows);
    final read = holdMessages();
    final opening = chats.get(_chat);
    await read.arrived.future;

    gateway.answers['rollback.restore'] = (_) {
      rows = rows.take(1).toList();
      return {'success': true, 'history_removed': 1};
    };
    failMessages();
    final second = await turns.restoreHermesCheckpoint(ref());
    expect(second.refreshed, isFalse);
    // The first read answers with what the gateway held before; a read
    // after it, with what it holds now.
    var answered = 0;
    gateway.rest['GET /api/sessions/stored-1/messages'] = (uri, _) => (
      200,
      {
        'messages': uri.queryParameters['offset'] != '0'
            ? <Object?>[]
            : answered++ == 0
            ? beforeSecond
            : rows,
      },
    );
    read.release.complete();
    final opened = await opening;

    // Nor is it what the window is given: the chat is read again, as the
    // second restore left it.
    expect(
      [for (final message in opened!.messages) message.content],
      ['Draft the harbour notice'],
    );
    expect(
      [for (final message in scope.read(chatMessagesProvider)) message.content],
      ['Draft the harbour notice'],
    );
  });

  /// Ordering: the restore is out at the gateway when the service shuts
  /// down, which closes the chat's scope; the gateway then answers that it
  /// took turns off. The restore stands, and is reported as made (with no
  /// open chat left to refresh), never as failed.
  test('a restore made while its chat closes is reported as made', () async {
    rows = [
      {'id': 11, 'role': 'user', 'content': 'Draft the harbour notice'},
      {'id': 12, 'role': 'assistant', 'content': 'Drafted.'},
      {'id': 13, 'role': 'user', 'content': 'Now add the tide times'},
      {'id': 14, 'role': 'assistant', 'content': 'Added.'},
    ];
    final closing = TurnsService(runtime.container, events, hermes: hermes);
    addTearDown(closing.dispose);
    await closing.holdScope(_chat);
    gateway.answers['rollback.restore'] = (_) async {
      rows = rows.take(2).toList();
      await closing.dispose();
      return {'success': true, 'history_removed': 2};
    };

    final restored = await closing.restoreHermesCheckpoint(ref());

    expect(closing.scopeOf(_chat), isNull);
    expect(restored.success, isTrue);
    expect(restored.historyRemoved, 2);
    expect(restored.refreshed, isFalse);
  });

  /// Ordering: the restore lands on the gateway, then the chat's
  /// transcript is read again (held here); a window's Undo or send arrives
  /// while that read is out. It must be refused, or the reload would
  /// replace the turn it starts with the older transcript.
  test('nothing else changes the chat while a restore reloads it', () async {
    final undos = gateway.paramsOf('session.undo').length;
    rows = [
      {'id': 11, 'role': 'user', 'content': 'Draft the harbour notice'},
      {'id': 12, 'role': 'assistant', 'content': 'Drafted.'},
      {'id': 13, 'role': 'user', 'content': 'Now add the tide times'},
      {'id': 14, 'role': 'assistant', 'content': 'Added.'},
    ];
    await turns.holdScope(_chat);
    addTearDown(() => turns.releaseScope(_chat));
    gateway.answers['rollback.restore'] = (_) {
      rows = rows.take(2).toList();
      return {'success': true, 'history_removed': 2};
    };
    final reload = holdMessages();

    final restoring = turns.restoreHermesCheckpoint(ref());
    await reload.arrived.future;
    await expectLater(
      turns.undoHermes(const ChatRef(id: _chat)),
      throwsA(
        isA<RpcError>().having(
          (e) => e.code,
          'code',
          ConduitErrorCodes.conflict,
        ),
      ),
    );
    reload.release.complete();
    await restoring;
    expect(gateway.paramsOf('session.undo'), hasLength(undos));
  });

  test('a restore is refused without the connection it was confirmed for, '
      'and once that connection is another', () async {
    final restores = gateway.paramsOf('rollback.restore').length;
    await expectLater(
      hermes.restoreCheckpoint(
        const HermesCheckpointRef(chatId: _chat, hash: 'b2c3d4e5f6a7'),
      ),
      throwsA(
        isA<RpcError>().having(
          (e) => e.code,
          'code',
          ConduitErrorCodes.invalidParams,
        ),
      ),
    );
    final before = hermes.connection.current;
    // Another connection in use: the same address, other credentials.
    await useConnection(legacyToken: 'another-token');
    await expectLater(
      turns.restoreHermesCheckpoint(ref(connection: before)),
      throwsA(
        isA<RpcError>().having(
          (e) => e.code,
          'code',
          ConduitErrorCodes.sessionExpired,
        ),
      ),
    );
    expect(gateway.paramsOf('rollback.restore'), hasLength(restores));
  });

  /// Ordering: the restore is out at the gateway when another connection
  /// comes into use. Here the switch closes the old connection, which cuts
  /// the restore's request off, so its answer never arrives; whatever the
  /// order, nothing of the new connection's is read, forgotten or
  /// announced for this chat.
  test('a connection change during a restore touches nothing of the new '
      'one', () async {
    await turns.holdScope(_chat);
    addTearDown(() => turns.releaseScope(_chat));
    final told = <String?>[];
    addTearDown(
      events.tap((event, _, payload) {
        if (event == ConduitEvents.chatsChanged) {
          told.add(ChatsChanged.fromJson(payload).chatId);
        }
      }),
    );
    // Another gateway: another profile on the same server.
    addTearDown(
      () => hermes.saveSettings(
        HermesSettingsEdit(
          baseUrl: gateway.baseUrl,
          mode: 'desktop',
          legacyToken: 'token',
        ),
      ),
    );
    gateway.answers['rollback.restore'] = (_) async {
      await hermes.saveSettings(
        HermesSettingsEdit(
          baseUrl: gateway.baseUrl,
          mode: 'desktop',
          legacyToken: 'token',
          desktopProfile: 'synthetic-other',
        ),
      );
      return {'success': true, 'history_removed': 2};
    };
    final before = gateway.restCalls.length;
    final connection = hermes.connection.current;
    final asked = gateway.paramsOf('rollback.restore').length;

    // The switch closes the old connection: the restore's request is cut
    // off, its outcome not known, and the chat is not read from another
    // gateway.
    await expectLater(
      turns.restoreHermesCheckpoint(ref()),
      cutOff(refreshed: false),
    );

    // It reached the gateway, and the switch was made while it was out.
    expect(gateway.paramsOf('rollback.restore'), hasLength(asked + 1));
    expect(hermes.connection.current, isNot(connection));
    expect([
      for (final (_, uri, _) in gateway.restCalls.skip(before))
        if (uri.path.endsWith('/messages')) uri.path,
    ], isEmpty);
    expect(told, isNot(contains(_chat)));
  });
}

/// A session of one test's own, and the rows its gateway stores.
final class _Held {
  _Held(this.id);

  final String id;
  String get chat => 'local:hermes_$id';
  late ProviderContainer scope;
  List<Map<String, Object?>> rows = [
    {'id': 11, 'role': 'user', 'content': 'Draft the harbour notice'},
    {'id': 12, 'role': 'assistant', 'content': 'Drafted.'},
    {'id': 13, 'role': 'user', 'content': 'Now add the tide times'},
    {'id': 14, 'role': 'assistant', 'content': 'Added.'},
  ];
}
