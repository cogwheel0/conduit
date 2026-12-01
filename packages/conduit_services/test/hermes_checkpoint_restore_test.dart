@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show chatMessagesProvider;
import 'package:conduit_core/features/chat/services/chat_turn_gate.dart'
    show chatQuietForTurnNow;
import 'package:conduit_core/features/chat/voice_mode/chat_voice_send.dart'
    show chatVoiceSendProvider;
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

  tearDownAll(() async {
    await turns.dispose();
    await gateway.close();
    await runtime.dispose();
    temporary.deleteSync(recursive: true);
  });

  HermesCheckpointRef ref({String? connection}) => HermesCheckpointRef(
    chatId: _chat,
    hash: 'b2c3d4e5f6a7',
    connection: connection ?? hermes.connection.current,
  );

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
    gateway.rest['GET /api/sessions/stored-1/messages'] = (_, _) =>
        (500, {'detail': 'Synthetic failure'});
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
    events.tap((event, _, _) {
      if (event == ConduitEvents.hermesChanged && !told.isCompleted) {
        told.complete();
      }
    });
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

  test('a restore that took turns off shows the chat without them', () async {
    rows = [
      {'id': 11, 'role': 'user', 'content': 'Draft the harbour notice'},
      {'id': 12, 'role': 'assistant', 'content': 'Drafted.'},
      {'id': 13, 'role': 'user', 'content': 'Now add the tide times'},
      {'id': 14, 'role': 'assistant', 'content': 'Added.'},
    ];
    // A window follows the chat's work: its scope stays open.
    final scope = await turns.holdScope(_chat);
    addTearDown(() => turns.releaseScope(_chat));
    expect(scope.read(chatMessagesProvider), hasLength(4));

    gateway.answers['rollback.restore'] = (_) {
      rows = rows.take(2).toList();
      return {
        'success': true,
        'restored_files': ['notice.md'],
        'history_removed': 2,
      };
    };
    final restored = await turns.restoreHermesCheckpoint(ref());

    expect(restored.historyRemoved, 2);
    expect(scope.read(chatMessagesProvider).map((m) => m.content), [
      'Draft the harbour notice',
      'Drafted.',
    ]);
    expect(turns.openMessages(_chat)!.map((m) => m.content), [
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
      gateway.rest['GET /api/sessions/stored-1/messages'] = (_, _) =>
          (500, {'detail': 'Synthetic failure'});
      addTearDown(
        () => gateway.rest['GET /api/sessions/stored-1/messages'] = read,
      );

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
      events.tap((event, _, _) {
        if (event == ConduitEvents.turnFinished && !finished.isCompleted) {
          finished.complete();
        }
      });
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

  /// Ordering: a restore leaves the chat stale; an Edit reads it again
  /// first (the read held here). While that read is out, a queued send
  /// must not be admitted, or the installed read would drop its message:
  /// the chat is not quiet for the core's own sends until the read is in.
  test('nothing is admitted while a stale chat is read again', () async {
    final scope = await staleAfterRestore();
    final read = gateway.holds['GET /api/sessions/stored-1/messages'] = (
      matches: (_) => true,
      arrived: Completer<void>(),
      release: Completer<void>(),
    );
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
    events.tap((event, _, _) {
      if (event == ConduitEvents.turnFinished && !finished.isCompleted) {
        finished.complete();
      }
    });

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

  /// Ordering: an edit is admitted and holds the chat (here while it reads
  /// the stale chat again); a restore asked meanwhile is refused, and never
  /// reaches the gateway, so its reload cannot replace what the edit
  /// writes.
  test('a restore is refused while another request holds the chat', () async {
    await staleAfterRestore();
    final read = gateway.holds['GET /api/sessions/stored-1/messages'] = (
      matches: (_) => true,
      arrived: Completer<void>(),
      release: Completer<void>(),
    );
    final editing = turns.edit(
      const EditTurn(chatId: _chat, messageId: 'gone', text: 'Ferry notice'),
    );
    await read.arrived.future;
    final asked = gateway.calls.where((c) => c.$1 == 'rollback.restore').length;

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

    read.release.complete();
    await expectLater(editing, throwsA(isA<RpcError>()));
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
    final read = gateway.holds['GET /api/sessions/stored-1/messages'] = (
      matches: (_) => true,
      arrived: Completer<void>(),
      release: Completer<void>(),
    );
    final opening = chats.get(_chat);
    await read.arrived.future;

    gateway.answers['rollback.restore'] = (_) {
      rows = rows.take(1).toList();
      return {'success': true, 'history_removed': 1};
    };
    final serve = gateway.rest['GET /api/sessions/stored-1/messages']!;
    gateway.rest['GET /api/sessions/stored-1/messages'] = (_, _) =>
        (500, {'detail': 'Synthetic failure'});
    final second = await turns.restoreHermesCheckpoint(ref());
    expect(second.refreshed, isFalse);
    // The first read answers with what the gateway held before.
    gateway.rest['GET /api/sessions/stored-1/messages'] = (_, _) =>
        (200, {'messages': beforeSecond});
    addTearDown(
      () => gateway.rest['GET /api/sessions/stored-1/messages'] = serve,
    );
    read.release.complete();
    await opening;

    expect(scope.read(chatMessagesProvider), isEmpty);
    expect(turns.openMessages(_chat), isNull);
  });

  /// Ordering: the restore lands on the gateway, then the chat's
  /// transcript is read again (held here); a window's Undo or send arrives
  /// while that read is out. It must be refused, or the reload would
  /// replace the turn it starts with the older transcript.
  test('nothing else changes the chat while a restore reloads it', () async {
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
    final reload = gateway.holds['GET /api/sessions/stored-1/messages'] = (
      matches: (_) => true,
      arrived: Completer<void>(),
      release: Completer<void>(),
    );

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
    expect(gateway.paramsOf('session.undo'), isEmpty);
  });

  test('a restore is refused without the connection it was confirmed for, '
      'and once that connection is another', () async {
    gateway.calls.clear();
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
    await hermes.saveSettings(
      HermesSettingsEdit(
        baseUrl: gateway.baseUrl,
        mode: 'desktop',
        legacyToken: 'another-token',
      ),
    );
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
    expect(gateway.paramsOf('rollback.restore'), isEmpty);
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
    events.tap((event, _, payload) {
      if (event == ConduitEvents.chatsChanged) {
        told.add(ChatsChanged.fromJson(payload).chatId);
      }
    });
    gateway.answers['rollback.restore'] = (_) async {
      await hermes.saveSettings(
        HermesSettingsEdit(
          baseUrl: gateway.baseUrl,
          mode: 'desktop',
          legacyToken: 'third-token',
        ),
      );
      return {'success': true, 'history_removed': 2};
    };
    final before = gateway.restCalls.length;

    await expectLater(turns.restoreHermesCheckpoint(ref()), throwsA(anything));

    expect([
      for (final (_, uri, _) in gateway.restCalls.skip(before))
        if (uri.path.endsWith('/messages')) uri.path,
    ], isEmpty);
    expect(told, isNot(contains(_chat)));
  });
}
