@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show chatMessagesProvider;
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
    },
  );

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
}
