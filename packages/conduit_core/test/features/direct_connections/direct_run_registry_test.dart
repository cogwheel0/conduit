import 'dart:async';

import 'package:conduit_core/features/direct_connections/models/direct_completion.dart';
import 'package:conduit_core/features/direct_connections/models/direct_mcp_server.dart';
import 'package:conduit_core/features/direct_connections/services/direct_run_registry.dart';
import 'package:test/test.dart';

void main() {
  const key = (
    ownerConversationId: 'conversation',
    assistantMessageId: 'assistant',
  );
  final server = DirectMcpServer(
    id: 'home',
    name: 'Home server',
    endpoint: 'https://home.example/mcp',
  );
  final definition = DirectToolDefinition(
    name: 'mcp_deadbeef_lookup',
    serverId: 'home',
    serverName: 'Home server',
    remoteName: 'lookup',
    displayName: 'Lookup',
    description: '',
    approvalFingerprint: 'a' * 64,
    inputSchema: const <String, dynamic>{'type': 'object'},
  );

  test('app-data clear barrier rejects and can resume run admission', () {
    final registry = DirectRunRegistry();

    registry.blockAdmissionForAppDataClear();
    expect(() => registry.reserve(key, 'profile'), throwsStateError);

    registry.resumeAdmissionAfterAppDataClearAbort();
    expect(registry.reserve(key, 'profile'), isA<DirectRunReservation>());
  });

  test('a waiting approval ends as a denial when the registry goes', () async {
    final registry = DirectRunRegistry()..synchronizeMcpServers([server]);
    final handle = registry.requestMcpApproval(
      registry.reserve(key, 'profile'),
      callId: 'call-1',
      definition: definition,
      arguments: const {},
      expectedServer: server,
    );
    DirectToolApprovalDecision? decided;
    unawaited(handle.decision.then((decision) => decided = decision));

    registry.dispose();
    await pumpEventQueue();

    expect(decided, DirectToolApprovalDecision.deny);
    expect(registry.hasLiveMcpApproval(handle.request.id), isFalse);
  });

  for (final firstSaves in [true, false]) {
    test(
      'a second always answer while the first is saving is refused, writing '
      'and revoking nothing (first save ${firstSaves ? 'succeeds' : 'fails'})',
      () async {
        final registry = DirectRunRegistry()..synchronizeMcpServers([server]);
        final handle = registry.requestMcpApproval(
          registry.reserve(key, 'profile'),
          callId: 'call-1',
          definition: definition,
          arguments: const {},
          expectedServer: server,
        );
        final writeStarted = Completer<void>();
        final releaseWrite = Completer<void>();
        var writes = 0;
        var revokes = 0;
        Future<List<DirectMcpServer>> save(
          DirectMcpServer expected,
          DirectMcpRememberedApproval approval,
        ) async {
          writes++;
          return [
            expected.copyWith(rememberedApprovals: [approval]),
          ];
        }

        Future<List<DirectMcpServer>> revoke(
          DirectMcpServer expected,
          String _,
        ) async {
          revokes++;
          return [expected.copyWith(rememberedApprovals: const [])];
        }

        final first = registry.resolveMcpApprovalAlwaysById(handle.request.id, (
          expected,
          approval,
        ) async {
          writeStarted.complete();
          await releaseWrite.future;
          if (!firstSaves) throw StateError('write failed');
          return save(expected, approval);
        }, revoke);
        await writeStarted.future;

        expect(
          await registry.resolveMcpApprovalAlwaysById(
            handle.request.id,
            save,
            revoke,
          ),
          isFalse,
        );
        expect(writes, 0);
        releaseWrite.complete();

        if (firstSaves) {
          expect(await first, isTrue);
          expect(writes, 1);
          expect(await handle.decision, DirectToolApprovalDecision.allowAlways);
        } else {
          await expectLater(first, throwsStateError);
          expect(registry.hasLiveMcpApproval(handle.request.id), isTrue);
          // The approval can be answered again once the first save is over.
          expect(
            await registry.resolveMcpApprovalAlwaysById(
              handle.request.id,
              save,
              revoke,
            ),
            isTrue,
          );
          expect(await handle.decision, DirectToolApprovalDecision.allowAlways);
        }
        expect(revokes, 0);
      },
    );
  }
}
