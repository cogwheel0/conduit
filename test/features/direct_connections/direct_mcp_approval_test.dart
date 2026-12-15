import 'dart:async';

import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/services/secure_credential_storage.dart';
import 'package:conduit_core/features/direct_connections/models/direct_completion.dart';
import 'package:conduit_core/features/direct_connections/models/direct_mcp_server.dart';
import 'package:conduit_core/features/direct_connections/providers/direct_connection_providers.dart';
import 'package:conduit_core/features/direct_connections/providers/direct_mcp_providers.dart';
import 'package:conduit_core/features/direct_connections/services/direct_chat_bridge.dart';
import 'package:conduit_core/features/direct_connections/services/direct_mcp_client.dart';
import 'package:conduit_core/features/direct_connections/services/direct_mcp_server_store.dart';
import 'package:conduit_core/features/direct_connections/services/direct_run_registry.dart';
import 'package:conduit/features/direct_connections/widgets/direct_mcp_message_interactions.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' as material_ui;
import 'package:conduit_core/conduit_core.dart';

void main() {
  const key = (
    ownerConversationId: 'direct-local:chat',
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

  test('selects the newest live-shaped Direct MCP composer prompt', () {
    ChatMessage message(String id, String state, {bool archived = false}) =>
        ChatMessage(
          id: id,
          role: 'assistant',
          content: '',
          timestamp: DateTime(2026),
          metadata: {
            if (archived) 'archivedVariant': true,
            kDirectMcpApprovalMetadataKey: {
              'id': 'approval-$id',
              'serverName': 'Home server',
              'toolName': 'Lookup',
              'state': state,
            },
          },
        );

    final olderPending = message('older-pending', 'pending');
    final newerPending = message('newer-pending', 'pending');
    expect(
      findPendingDirectMcpComposerPrompt([
        olderPending,
        message('resolved', 'denied'),
        newerPending,
        message('archived', 'pending', archived: true),
      ]),
      same(newerPending),
    );
    expect(
      findPendingDirectMcpComposerPrompt([
        olderPending,
        newerPending,
      ], isLive: (id) => id == 'approval-older-pending'),
      same(olderPending),
    );
    expect(
      findPendingDirectMcpComposerPrompt([message('resolved', 'allowed')]),
      isNull,
    );
  });

  test(
    'fingerprint canonicalizes maps but binds ordered schema and identity',
    () {
      final first = directMcpApprovalFingerprint(
        serverId: 'home',
        serverEndpoint: 'https://example.test/mcp',
        remoteToolName: 'lookup',
        inputSchema: const {
          'required': ['city', 'unit'],
          'type': 'object',
        },
      );
      expect(
        directMcpApprovalFingerprint(
          serverId: 'home',
          serverEndpoint: 'https://example.test/other-mcp',
          remoteToolName: 'lookup',
          inputSchema: const {
            'required': ['city', 'unit'],
            'type': 'object',
          },
        ),
        isNot(first),
      );
      expect(
        directMcpApprovalFingerprint(
          serverId: 'home',
          serverEndpoint: 'https://example.test/mcp',
          remoteToolName: 'lookup',
          inputSchema: const {
            'type': 'object',
            'required': ['city', 'unit'],
          },
        ),
        first,
      );
      for (final changed in [
        (
          serverId: 'home',
          endpoint: 'https://example.test/mcp',
          tool: 'lookup',
          required: ['unit', 'city'],
        ),
        (
          serverId: 'other',
          endpoint: 'https://example.test/mcp',
          tool: 'lookup',
          required: ['city', 'unit'],
        ),
        (
          serverId: 'home',
          endpoint: 'https://other.test/mcp',
          tool: 'lookup',
          required: ['city', 'unit'],
        ),
        (
          serverId: 'home',
          endpoint: 'https://example.test/mcp',
          tool: 'other',
          required: ['city', 'unit'],
        ),
      ]) {
        expect(
          directMcpApprovalFingerprint(
            serverId: changed.serverId,
            serverEndpoint: changed.endpoint,
            remoteToolName: changed.tool,
            inputSchema: {'type': 'object', 'required': changed.required},
          ),
          isNot(first),
        );
      }
    },
  );

  test('fingerprint rejects unsafe schema values and complexity', () {
    String fingerprint(Map<String, dynamic> schema) =>
        directMcpApprovalFingerprint(
          serverId: 'home',
          serverEndpoint: 'https://example.test/mcp',
          remoteToolName: 'lookup',
          inputSchema: schema,
        );

    expect(() => fingerprint({'value': double.nan}), throwsFormatException);
    Object nested = 'leaf';
    for (
      var index = 0;
      index <= kDirectMcpApprovalFingerprintMaxDepth;
      index++
    ) {
      nested = [nested];
    }
    expect(() => fingerprint({'value': nested}), throwsFormatException);
    expect(
      () => fingerprint({
        'values': List.filled(kDirectMcpApprovalFingerprintMaxNodes, null),
      }),
      throwsFormatException,
    );
  });

  test(
    'approval is owned by one exact reservation and resolves once',
    () async {
      final registry = DirectRunRegistry();
      final reservation = registry.reserve(key, 'profile');
      final handle = registry.requestMcpApproval(
        reservation,
        callId: 'call-1',
        definition: definition,
        arguments: const {'query': 'weather'},
        expectedServer: server,
      );

      expect(
        registry.resolveMcpApproval(
          key: key,
          approvalId: handle.request.id,
          decision: DirectToolApprovalDecision.allowOnce,
        ),
        isTrue,
      );
      expect(await handle.decision, DirectToolApprovalDecision.allowOnce);
      expect(
        registry.resolveMcpApproval(
          key: key,
          approvalId: handle.request.id,
          decision: DirectToolApprovalDecision.deny,
        ),
        isFalse,
      );
    },
  );

  test('approval identities are not reused across registries', () {
    String requestId(DirectRunRegistry registry) => registry
        .requestMcpApproval(
          registry.reserve(key, 'profile'),
          callId: 'call-1',
          definition: definition,
          arguments: const {},
          expectedServer: server,
        )
        .request
        .id;

    expect(
      requestId(DirectRunRegistry()),
      isNot(requestId(DirectRunRegistry())),
    );
  });

  test('current MCP server ownership rejects disabled or changed servers', () {
    final registry = DirectRunRegistry()..synchronizeMcpServers([server]);

    expect(registry.isMcpServerCurrent(server), isTrue);
    registry.synchronizeMcpServers([server.copyWith(enabled: false)]);
    expect(registry.isMcpServerCurrent(server), isFalse);
    registry.synchronizeMcpServers(const []);
    expect(registry.isMcpServerCurrent(server), isFalse);
  });

  test('replacement and profile cancellation deny pending approvals', () async {
    final registry = DirectRunRegistry();
    final replaced = registry.reserve(key, 'profile');
    final first = registry.requestMcpApproval(
      replaced,
      callId: 'call-1',
      definition: definition,
      arguments: const {},
      expectedServer: server,
    );
    registry.reserve(key, 'profile');
    expect(await first.decision, DirectToolApprovalDecision.deny);
    expect(
      registry.resolveMcpApprovalById(
        first.request.id,
        DirectToolApprovalDecision.allowOnce,
      ),
      isFalse,
    );

    final otherKey = (
      ownerConversationId: 'direct-local:other',
      assistantMessageId: 'assistant-2',
    );
    final pending = registry.reserve(otherKey, 'profile');
    final second = registry.requestMcpApproval(
      pending,
      callId: 'call-2',
      definition: definition,
      arguments: const {},
      expectedServer: server,
    );
    registry.cancelProfile('profile');
    expect(await second.decision, DirectToolApprovalDecision.deny);
  });

  test('stop and sign-out deny pending approvals', () async {
    final registry = DirectRunRegistry();
    final stopped = registry.reserve(key, 'profile');
    final stoppedApproval = registry.requestMcpApproval(
      stopped,
      callId: 'call-stop',
      definition: definition,
      arguments: const {},
      expectedServer: server,
    );
    await registry.cancel(key);
    expect(await stoppedApproval.decision, DirectToolApprovalDecision.deny);
    expect(
      registry.resolveMcpApprovalById(
        stoppedApproval.request.id,
        DirectToolApprovalDecision.allowOnce,
      ),
      isFalse,
    );

    final otherKey = (
      ownerConversationId: 'direct-local:other',
      assistantMessageId: 'assistant-2',
    );
    final signedOut = registry.reserve(otherKey, 'profile');
    final signedOutApproval = registry.requestMcpApproval(
      signedOut,
      callId: 'call-sign-out',
      definition: definition,
      arguments: const {},
      expectedServer: server,
    );
    await Future.wait(registry.cancelAll());
    expect(await signedOutApproval.decision, DirectToolApprovalDecision.deny);
    expect(
      registry.resolveMcpApprovalById(
        signedOutApproval.request.id,
        DirectToolApprovalDecision.allowOnce,
      ),
      isFalse,
    );
  });

  test('oversized approval arguments are rejected instead of truncated', () {
    final registry = DirectRunRegistry();
    final reservation = registry.reserve(key, 'profile');

    expect(
      () => registry.requestMcpApproval(
        reservation,
        callId: 'call-1',
        definition: definition,
        arguments: {
          'value': List.filled(
            kMaxDirectMcpApprovalArgumentCharacters * 2,
            'x',
          ).join(),
        },
        expectedServer: server,
      ),
      throwsA(isA<DirectProviderException>()),
    );
  });

  test(
    'session approval is reused across chats and cleared on change',
    () async {
      final registry = DirectRunRegistry()..synchronizeMcpServers([server]);
      final first = registry.requestMcpApproval(
        registry.reserve(key, 'profile'),
        callId: 'call-1',
        definition: definition,
        arguments: const {'secret': 'one'},
        expectedServer: server,
      );
      expect(
        registry.resolveMcpApprovalById(
          first.request.id,
          DirectToolApprovalDecision.allowSession,
        ),
        isTrue,
      );
      expect(await first.decision, DirectToolApprovalDecision.allowSession);
      await Future.wait(registry.cancelAll());
      registry.resumeAdmissionAfterAppDataClearAbort();

      final second = registry.requestMcpApproval(
        registry.reserve((
          ownerConversationId: 'direct-local:second',
          assistantMessageId: 'assistant-2',
        ), 'profile'),
        callId: 'call-2',
        definition: definition,
        arguments: const {'secret': 'two'},
        expectedServer: server,
      );
      expect(second.requiresUserDecision, isFalse);
      expect(second.request.argumentsJson, '{}');
      expect(await second.decision, DirectToolApprovalDecision.allowSession);

      registry.synchronizeMcpServers([server.copyWith(name: 'Changed')]);
      final third = registry.requestMcpApproval(
        registry.reserve((
          ownerConversationId: 'direct-local:third',
          assistantMessageId: 'assistant-3',
        ), 'profile'),
        callId: 'call-3',
        definition: definition,
        arguments: const {},
        expectedServer: server.copyWith(name: 'Changed'),
      );
      expect(third.requiresUserDecision, isTrue);
      expect(
        registry.resolveMcpApprovalById(
          third.request.id,
          DirectToolApprovalDecision.allowSession,
        ),
        isTrue,
      );
      registry.blockAdmissionForAppDataClear();
      await Future.wait(registry.cancelAll());
      registry.commitAppDataClear();
      registry.resumeAdmissionAfterAppDataClearAbort();
      final changedServer = server.copyWith(name: 'Changed');
      registry.synchronizeMcpServers([changedServer]);
      final afterSignOut = registry.requestMcpApproval(
        registry.reserve((
          ownerConversationId: 'direct-local:fourth',
          assistantMessageId: 'assistant-4',
        ), 'profile'),
        callId: 'call-4',
        definition: definition,
        arguments: const {},
        expectedServer: changedServer,
      );
      expect(afterSignOut.requiresUserDecision, isTrue);
    },
  );

  test('app-data clear denies pending approvals immediately', () async {
    final registry = DirectRunRegistry()..synchronizeMcpServers([server]);
    final handle = registry.requestMcpApproval(
      registry.reserve(key, 'profile'),
      callId: 'call-1',
      definition: definition,
      arguments: const {},
      expectedServer: server,
    );

    registry.blockAdmissionForAppDataClear();

    expect(await handle.decision, DirectToolApprovalDecision.deny);
    expect(registry.hasLiveMcpApproval(handle.request.id), isFalse);
    expect(
      registry.resolveMcpApprovalById(
        handle.request.id,
        DirectToolApprovalDecision.allowOnce,
      ),
      isFalse,
    );
  });

  test('aborted app-data clear restores cached approvals', () async {
    final rememberedDefinition = DirectToolDefinition(
      name: 'mcp_server_remembered',
      serverId: server.id,
      serverName: server.name,
      remoteName: 'remembered',
      displayName: 'Remembered',
      description: '',
      approvalFingerprint: 'b' * 64,
      inputSchema: const {'type': 'object'},
    );
    final rememberedServer = server.copyWith(
      rememberedApprovals: [
        DirectMcpRememberedApproval(
          digest: rememberedDefinition.approvalFingerprint,
          remoteToolName: rememberedDefinition.remoteName,
          displayName: rememberedDefinition.displayName,
          createdAt: DateTime.utc(2026),
        ),
      ],
    );
    final registry = DirectRunRegistry()
      ..synchronizeMcpServers([rememberedServer]);
    final first = registry.requestMcpApproval(
      registry.reserve(key, 'profile'),
      callId: 'call-1',
      definition: definition,
      arguments: const {},
      expectedServer: rememberedServer,
    );
    expect(
      registry.resolveMcpApprovalById(
        first.request.id,
        DirectToolApprovalDecision.allowSession,
      ),
      isTrue,
    );
    expect(await first.decision, DirectToolApprovalDecision.allowSession);

    registry.blockAdmissionForAppDataClear();
    registry.resumeAdmissionAfterAppDataClearAbort();

    final session = registry.requestMcpApproval(
      registry.reserve((
        ownerConversationId: 'direct-local:session',
        assistantMessageId: 'assistant-2',
      ), 'profile'),
      callId: 'call-2',
      definition: definition,
      arguments: const {},
      expectedServer: rememberedServer,
    );
    final remembered = registry.requestMcpApproval(
      registry.reserve((
        ownerConversationId: 'direct-local:remembered',
        assistantMessageId: 'assistant-3',
      ), 'profile'),
      callId: 'call-3',
      definition: rememberedDefinition,
      arguments: const {},
      expectedServer: rememberedServer,
    );

    expect(session.requiresUserDecision, isFalse);
    expect(await session.decision, DirectToolApprovalDecision.allowSession);
    expect(remembered.requiresUserDecision, isFalse);
    expect(await remembered.decision, DirectToolApprovalDecision.allowAlways);
  });

  test('fingerprint-backed remembered approval omits call arguments', () async {
    final remembered = server.copyWith(
      rememberedApprovals: [
        DirectMcpRememberedApproval(
          digest: definition.approvalFingerprint,
          remoteToolName: definition.remoteName,
          displayName: definition.displayName,
          createdAt: DateTime.utc(2026),
        ),
      ],
    );
    final registry = DirectRunRegistry()..synchronizeMcpServers([remembered]);
    final handle = registry.requestMcpApproval(
      registry.reserve(key, 'profile'),
      callId: 'call-1',
      definition: definition,
      arguments: const {'private': 'argument'},
      expectedServer: remembered,
    );

    expect(handle.requiresUserDecision, isFalse);
    expect(handle.request.argumentsJson, '{}');
    expect(await handle.decision, DirectToolApprovalDecision.allowAlways);
  });

  test(
    'always approval settles only after a successful secure write',
    () async {
      final registry = DirectRunRegistry()..synchronizeMcpServers([server]);
      final handle = registry.requestMcpApproval(
        registry.reserve(key, 'profile'),
        callId: 'call-1',
        definition: definition,
        arguments: const {},
        expectedServer: server,
      );

      await expectLater(
        registry.resolveMcpApprovalAlwaysById(
          handle.request.id,
          (_, _) => Future.error(StateError('write failed')),
          (expected, _) async => [expected],
        ),
        throwsStateError,
      );
      expect(registry.hasLiveMcpApproval(handle.request.id), isTrue);
      await expectLater(
        registry.resolveMcpApprovalAlwaysById(
          handle.request.id,
          (expected, _) async => [expected],
          (expected, _) async => [expected],
        ),
        throwsStateError,
      );
      expect(registry.hasLiveMcpApproval(handle.request.id), isTrue);

      expect(
        await registry.resolveMcpApprovalAlwaysById(
          handle.request.id,
          (expected, approval) async => [
            expected.copyWith(rememberedApprovals: [approval]),
          ],
          (expected, _) async => [expected],
        ),
        isTrue,
      );
      expect(await handle.decision, DirectToolApprovalDecision.allowAlways);
    },
  );

  test(
    'always approval rolls back when ownership expires during write',
    () async {
      final registry = DirectRunRegistry()..synchronizeMcpServers([server]);
      final reservation = registry.reserve(key, 'profile');
      final handle = registry.requestMcpApproval(
        reservation,
        callId: 'call-1',
        definition: definition,
        arguments: const {},
        expectedServer: server,
      );
      final writeStarted = Completer<void>();
      final releaseWrite = Completer<void>();
      var rolledBack = false;

      final resolve = registry.resolveMcpApprovalAlwaysById(
        handle.request.id,
        (expected, approval) async {
          writeStarted.complete();
          await releaseWrite.future;
          return [
            expected.copyWith(rememberedApprovals: [approval]),
          ];
        },
        (expected, digest) async {
          rolledBack = expected.rememberedApprovals.any(
            (approval) => approval.digest == digest,
          );
          return [expected.copyWith(rememberedApprovals: const [])];
        },
      );
      await writeStarted.future;
      registry.resolveMcpApprovalById(
        handle.request.id,
        DirectToolApprovalDecision.deny,
      );
      releaseWrite.complete();

      expect(await resolve, isFalse);
      expect(await handle.decision, DirectToolApprovalDecision.deny);
      expect(rolledBack, isTrue);
    },
  );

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

  testWidgets('live approval can be denied and restored approval expires', (
    tester,
  ) async {
    final registry = DirectRunRegistry();
    final reservation = registry.reserve(key, 'profile');
    final handle = registry.requestMcpApproval(
      reservation,
      callId: 'call-1',
      definition: definition,
      arguments: const {'query': 'weather'},
      expectedServer: server,
    );
    final message = ChatMessage(
      id: key.assistantMessageId,
      role: 'assistant',
      content: '',
      timestamp: DateTime(2026),
      metadata: {
        kDirectMcpApprovalMetadataKey: handle.request.toMetadata('pending'),
      },
    );

    await tester.pumpWidget(
      ProviderScope(
        overrides: [directRunRegistryProvider.overrideWithValue(registry)],
        child: MaterialApp(
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: DirectMcpComposerPromptOverlay(message: message),
          ),
        ),
      ),
    );
    expect(find.text('Home server · Lookup'), findsOneWidget);
    expect(find.text('Allow Once'), findsOneWidget);
    expect(find.text('Allow for Session'), findsOneWidget);
    expect(find.text('Always Allow'), findsOneWidget);
    expect(find.text('Deny'), findsOneWidget);
    expect(
      find.byKey(const ValueKey('direct-mcp-approval-overlay')),
      findsOneWidget,
    );
    await tester.tap(find.text('Always Allow'));
    await tester.pumpAndSettle();
    expect(find.text('Always allow this tool?'), findsOneWidget);
    expect(find.textContaining('Home server'), findsWidgets);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(registry.hasLiveMcpApproval(handle.request.id), isTrue);
    await tester.tap(find.text('Deny'));
    expect(await handle.decision, DirectToolApprovalDecision.deny);
    await tester.pump();
    expect(
      find.byKey(const ValueKey('direct-mcp-approval-overlay')),
      findsNothing,
    );
    expect(find.text('Allow Once'), findsNothing);

    await tester.pumpWidget(
      ProviderScope(
        key: UniqueKey(),
        child: MaterialApp(
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: DirectMcpComposerPromptOverlay(message: message),
          ),
        ),
      ),
    );
    await tester.pump();
    expect(
      find.byKey(const ValueKey('direct-mcp-approval-overlay')),
      findsNothing,
    );
    expect(find.text('Allow Once'), findsNothing);
  });

  testWidgets('failed always write stays pending with a safe error', (
    tester,
  ) async {
    final registry = DirectRunRegistry()..synchronizeMcpServers([server]);
    final handle = registry.requestMcpApproval(
      registry.reserve(key, 'profile'),
      callId: 'call-1',
      definition: definition,
      arguments: const {},
      expectedServer: server,
    );
    final message = ChatMessage(
      id: key.assistantMessageId,
      role: 'assistant',
      content: '',
      timestamp: DateTime(2026),
      metadata: {
        kDirectMcpApprovalMetadataKey: handle.request.toMetadata('pending'),
      },
    );
    final store = DirectMcpServerStore(
      SecureCredentialStorage(
        instance: _FailingMcpSecureStorage(
          DirectMcpServersDocument([server]).encode(),
        ),
      ),
    );

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          directRunRegistryProvider.overrideWithValue(registry),
          directMcpServerStoreProvider.overrideWithValue(store),
        ],
        child: MaterialApp(
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: DirectMcpComposerPromptOverlay(message: message),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Always Allow'));
    await tester.pumpAndSettle();
    await tester.tap(
      find.descendant(
        of: find.byType(material_ui.AlertDialog),
        matching: find.text('Always Allow'),
      ),
    );
    await tester.pumpAndSettle();

    expect(
      find.text(
        'Could not remember this approval. You can retry or choose another option.',
      ),
      findsOneWidget,
    );
    expect(registry.hasLiveMcpApproval(handle.request.id), isTrue);
    expect(find.text('Allow Once'), findsOneWidget);
  });

  testWidgets('cancellation removes a mounted composer approval', (
    tester,
  ) async {
    final registry = DirectRunRegistry();
    final handle = registry.requestMcpApproval(
      registry.reserve(key, 'profile'),
      callId: 'call-1',
      definition: definition,
      arguments: const {},
      expectedServer: server,
    );
    final message = ChatMessage(
      id: key.assistantMessageId,
      role: 'assistant',
      content: '',
      timestamp: DateTime(2026),
      metadata: {
        kDirectMcpApprovalMetadataKey: handle.request.toMetadata('pending'),
      },
    );

    await tester.pumpWidget(
      ProviderScope(
        overrides: [directRunRegistryProvider.overrideWithValue(registry)],
        child: MaterialApp(
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: DirectMcpComposerPromptOverlay(message: message),
          ),
        ),
      ),
    );
    expect(
      find.byKey(const ValueKey('direct-mcp-approval-overlay')),
      findsOneWidget,
    );

    await registry.cancel(key);
    await tester.pump();

    expect(await handle.decision, DirectToolApprovalDecision.deny);
    expect(
      find.byKey(const ValueKey('direct-mcp-approval-overlay')),
      findsNothing,
    );
  });
}

final class _FailingMcpSecureStorage implements SecureKeyValueStore {
  _FailingMcpSecureStorage(this.source);

  final String source;

  @override
  dynamic noSuchMethod(Invocation invocation) {
    if (invocation.memberName == #read) return Future<String?>.value(source);
    if (invocation.memberName == #write) {
      return Future<void>.error(StateError('write failed'));
    }
    return super.noSuchMethod(invocation);
  }
}
