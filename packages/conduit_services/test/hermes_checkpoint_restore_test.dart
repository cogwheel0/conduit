@TestOn('vm')
library;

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
