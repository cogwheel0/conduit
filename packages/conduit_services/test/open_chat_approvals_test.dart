@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/database_provider.dart'
    show openWebUiCertifiedDatabaseServerProvider;
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show
        HermesDecisionAnswerOutcome,
        chatMessagesProvider,
        durableSend,
        pendingHermesApprovalOf,
        resolveHermesApproval,
        resolveLibreChatPendingAction;
import 'package:conduit_core/features/librechat/models/librechat_tools.dart'
    show LibreChatToolDecision, LibreChatToolDecisionInput;
import 'package:conduit_core/features/direct_connections/models/direct_completion.dart'
    show DirectToolApprovalDecision;
import 'package:conduit_core/features/direct_connections/providers/direct_connection_providers.dart'
    show directModelDiscoveryProvider, directRunRegistryProvider;
import 'package:conduit_core/features/direct_connections/providers/direct_mcp_providers.dart'
    show directMcpServersProvider;
import 'package:conduit_core/features/direct_connections/services/direct_chat_bridge.dart'
    show kDirectMcpApprovalMetadataKey;
import 'package:conduit_core/features/direct_connections/services/direct_model_registry.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart'
    show hermesCapabilitiesProvider;
import 'package:conduit_core/features/librechat/models/librechat_account.dart';
import 'package:conduit_core/features/librechat/models/librechat_session.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart'
    show
        activeLibreChatAccountProvider,
        libreChatDatabaseProvider,
        libreChatRegistryProvider;
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/database/mappers/chat_blob_mapper.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/features/librechat/providers/librechat_sync_providers.dart'
    show libreChatChatLocksProvider;
import 'package:conduit_core/features/librechat/providers/librechat_model_providers.dart'
    show libreChatModelCatalogProvider;
import 'package:conduit_core/providers/app_providers.dart'
    show
        ActiveConversationRemapNamespace,
        activeConversationInPlaceRemapProvider,
        activeConversationProvider,
        isManualModelSelectionProvider,
        modelsProvider,
        selectedModelProvider,
        withChatStorageProvenance;
import 'package:conduit_core/ports/ports.dart'
    show InMemorySecureKeyValueStore, LogLevel, LogSink, NullLogSink;
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/held_back.dart';
import 'support/fake_hermes_server.dart';
import 'support/fake_librechat_chat.dart';
import 'support/fake_openai.dart';
import 'support/fake_owui_auth_server.dart';
import 'support/mcp_fixture.dart';
import 'support/window.dart';

/// Hermes and Direct MCP approvals in the chat the phone app has open, as
/// its native page reads them: a `ui.request` naming the chat, answered with
/// `ui.respond` through what the app's own card runs. Nothing answers one by
/// default; it goes, unanswered, once the app no longer holds it.
void main() {
  late Directory temporary;
  late CoreRuntime runtime;
  late _SaveGate store;
  late EventBus events;
  late UiRequestsService ui;
  late TurnsService turns;
  late List<EventEnvelope> heard;
  late List<(bool Function(EventEnvelope), Completer<EventEnvelope>)> waiting;

  late HoldsBack requests;

  setUp(() async {
    final before = HttpOverrides.current;
    HttpOverrides.global = requests = HoldsBack();
    addTearDown(() => HttpOverrides.global = before);
    heard = <EventEnvelope>[];
    waiting = <(bool Function(EventEnvelope), Completer<EventEnvelope>)>[];
    temporary = Directory.systemTemp.createTempSync('open-chat-approvals');
    addTearDown(() => temporary.deleteSync(recursive: true));
    runtime = await startTestCore(temporary, secureStore: store = _SaveGate());
    addTearDown(runtime.dispose);
    events = EventBus();
    events.attach('window', (envelope) {
      heard.add(envelope);
      waiting.removeWhere((waiter) {
        final (test, done) = waiter;
        if (!test(envelope)) return false;
        done.complete(envelope);
        return true;
      });
    });
    // As the phone's host builds them: one broker for the windows' answers,
    // and turns that follow the app's chat.
    ui = UiRequestsService(events);
    turns = TurnsService(
      runtime.container,
      events,
      uiRequests: ui,
      followsAppChat: true,
    );
    addTearDown(turns.dispose);
  });

  /// The first event the window heard, or hears next, that [test] takes.
  Future<EventEnvelope> hears(bool Function(EventEnvelope) test) {
    final already = heard.where(test).firstOrNull;
    if (already != null) return Future<EventEnvelope>.value(already);
    final done = Completer<EventEnvelope>();
    waiting.add((test, done));
    return done.future;
  }

  Future<UiRequest> asked({String? besides}) async => UiRequest.fromJson(
    (await hears(
      (e) =>
          e.event == ConduitEvents.uiRequest &&
          e.payload['requestId'] != besides,
    )).payload,
  );

  Future<void> settled(String requestId) => hears(
    (e) =>
        e.event == ConduitEvents.uiSettled &&
        e.payload['requestId'] == requestId,
  );

  String? openInApp() => runtime.container.read(activeConversationProvider)?.id;

  /// Ada signs in to an Open WebUI server: another account in charge.
  Future<AccountsService> signInToOpenWebUi() async {
    final owui = await FakeOwuiAuthServer.start(
      users: const {
        'ada@example.com': (id: 'user-ada', name: 'Ada', password: 'pw-ada'),
      },
    );
    addTearDown(owui.close);
    final accounts = AccountsService(
      runtime.container,
      events: events,
      turns: turns,
    );
    addTearDown(accounts.dispose);
    final auth = AuthService(runtime.container);
    addTearDown(auth.dispose);
    await accounts.add(
      AddAccount(
        server: ServerDraft(name: 'Lab', url: owui.url),
        force: true,
      ),
    );
    await auth.loginWithPassword(
      const PasswordLogin(username: 'ada@example.com', password: 'pw-ada'),
    );
    final id = (await accounts.list()).activeAccountId!;
    final certified = Completer<void>();
    final watch = runtime.container.listen<String?>(
      openWebUiCertifiedDatabaseServerProvider,
      (_, next) {
        if (next == id && !certified.isCompleted) certified.complete();
      },
      fireImmediately: true,
    );
    await certified.future;
    watch.close();
    return accounts;
  }

  group('Direct MCP', () {
    late FakeOpenAi provider;
    late McpFixture mcpServer;
    late String toolId;
    late String directModel;

    /// The app's composer on the Direct model, picked by hand.
    Future<void> pickDirectModel() async {
      final discovered = await readSettled(
        runtime.container,
        directModelDiscoveryProvider.future,
      );
      runtime.container.read(isManualModelSelectionProvider.notifier).set(true);
      runtime.container
          .read(selectedModelProvider.notifier)
          .set(
            discovered.models.firstWhere((m) => m.id == directModel),
            allowHidden: true,
          );
    }

    setUp(() async {
      provider = await FakeOpenAi.start();
      addTearDown(provider.close);
      mcpServer = await McpFixture.start(requiredToken: 'mcp-token');
      addTearDown(mcpServer.close);
      final direct = DirectService(runtime.container);
      await direct.setHistory(localOnly: true);
      final saved = await direct.save(
        DirectConnectionEdit(
          name: 'Fake',
          kind: DirectKind.openai,
          baseUrl: provider.baseUrl,
          manualModelIds: const <String>['fake-model'],
        ),
      );
      directModel = DirectModelId.encode(
        saved.connections.single.id,
        'fake-model',
      );
      final servers = await McpService(runtime.container).save(
        McpServerEdit(
          name: 'Fixture',
          endpoint: mcpServer.endpoint.toString(),
          auth: McpAuth.bearer,
          bearerToken: 'mcp-token',
        ),
      );
      toolId = 'local_mcp:${servers.servers.single.id}';
      await pickDirectModel();
    });

    /// The app's chat, open and shown in a window, its next answer (sent
    /// with the MCP tool, as the app's composer sends it) waiting on the
    /// tool's approval: the request the window is asked, and the send.
    Future<({String chatId, UiRequest request, Future<void> send})>
    waitingInApp() async {
      await durableSend(runtime.container, 'Hello', null);
      final chatId = openInApp()!;
      subscribeWindow(events, turns, 'window', <String>[chatId]);
      final send = durableSend(
        runtime.container,
        'Echo hi',
        null,
        toolIds: <String>[toolId],
      );
      return (chatId: chatId, request: await asked(), send: send);
    }

    /// The approval the app's own card would answer now.
    String? appApproval() {
      for (final message in runtime.container.read(chatMessagesProvider)) {
        final approval = message.metadata?[kDirectMcpApprovalMetadataKey];
        if (approval is Map && approval['state'] == 'pending') {
          final id = approval['id'] as String;
          if (runtime.container
              .read(directRunRegistryProvider)
              .hasLiveMcpApproval(id)) {
            return id;
          }
        }
      }
      return null;
    }

    test('is offered naming the chat, and a window\'s allow runs the tool, '
        'once', () async {
      final (:chatId, :request, :send) = await waitingInApp();

      check(request)
        ..has((r) => r.kind, 'kind').equals(UiRequestKind.mcpApproval)
        ..has((r) => r.detail['chatId'], 'chatId').equals(chatId)
        ..has((r) => r.messageArgs['serverName'], 'server').equals('Fixture');
      check(request.detail['arguments'] as String).contains('"value":"hi"');
      check(request.timeoutMs).isNull();

      check(
        ui.respond(UiResponse(requestId: request.requestId, choice: 'allow')),
      ).isTrue();
      await send;
      check(mcpServer.calls).length.equals(1);
      check(
        ui.respond(UiResponse(requestId: request.requestId, choice: 'allow')),
      ).isFalse();
      check(runtime.container.read(chatMessagesProvider).last.content)
          .contains('echoed: hi');
    });

    test('a window\'s "always" is remembered, as the app\'s card remembers '
        'it', () async {
      final (chatId: _, :request, :send) = await waitingInApp();

      ui.respond(
        UiResponse(requestId: request.requestId, choice: 'allowAlways'),
      );
      await send;

      check(mcpServer.calls).length.equals(1);
      final listed = await McpService(runtime.container).list();
      check(listed.servers.single.approvals.map((a) => a.toolName))
          .deepEquals(<String>['echo']);
    });

    test('answered on the app\'s own card, its request goes', () async {
      final (chatId: _, :request, :send) = await waitingInApp();

      check(
        runtime.container
            .read(directRunRegistryProvider)
            .resolveMcpApprovalById(
              appApproval()!,
              DirectToolApprovalDecision.allowOnce,
            ),
      ).isTrue();

      await settled(request.requestId);
      check(
        ui.respond(UiResponse(requestId: request.requestId, choice: 'deny')),
      ).isFalse();
      await send;
      check(mcpServer.calls).length.equals(1);
    });

    test('nothing answers it when the window goes', () async {
      final (chatId: _, :request, :send) = await waitingInApp();

      events.detach('window');
      ui.onWindowsChanged();
      await pumpEventQueue();

      final id = appApproval();
      check(id).isNotNull();
      check(ui.pending.map((r) => r.requestId)).contains(request.requestId);
      check(mcpServer.calls).isEmpty();
      // The run is the app's to end.
      runtime.container
          .read(directRunRegistryProvider)
          .resolveMcpApprovalById(id!, DirectToolApprovalDecision.deny);
      await send;
    });

    test('signing out leaves it to the chat kept on this device: asked '
        'again, and left unanswered it ends with the core', () async {
      final accounts = await signInToOpenWebUi();
      await pickDirectModel();
      final (:chatId, :request, :send) = await waitingInApp();

      await accounts.signOut(const AccountSignOut());

      await settled(request.requestId);
      check(await asked(besides: request.requestId))
        ..has((r) => r.kind, 'kind').equals(UiRequestKind.mcpApproval)
        ..has((r) => r.detail['chatId'], 'chatId').equals(chatId);
      check(mcpServer.calls).isEmpty();
      // Nothing answers it: the core's dispose ends the run as a denial.
      send.ignore();
    });

    test('Stop denies it as the app does, and its request goes', () async {
      final (:chatId, :request, :send) = await waitingInApp();

      await turns.stop(chatId);

      await settled(request.requestId);
      await send.then((_) {}, onError: (Object _) {});
      check(mcpServer.calls).isEmpty();
      check(appApproval()).isNull();
    });

    test('the chat stored under a new id while it waits: the request goes '
        'and comes back naming the new id, and its answer still runs the '
        'tool', () async {
      final (:chatId, :request, :send) = await waitingInApp();
      final chat = runtime.container.read(activeConversationProvider)!;
      final movedId = '$chatId-stored';

      // As the app does when its chat gets its stored id: the chat stays
      // open, under the new id.
      runtime.container
          .read(activeConversationInPlaceRemapProvider.notifier)
          .mark(
            fromId: chatId,
            toId: movedId,
            namespace: ActiveConversationRemapNamespace.direct,
          );
      runtime.container
          .read(activeConversationProvider.notifier)
          .set(chat.copyWith(id: movedId));

      await settled(request.requestId);
      // Taken back, not answered: the approval still waits.
      check(appApproval()).isNotNull();
      check(mcpServer.calls).isEmpty();
      final again = await asked(besides: request.requestId);
      check(again.detail['chatId']).equals(movedId);
      check(ui.pending.map((r) => r.requestId))
          .deepEquals(<String>[again.requestId]);
      // The old request is settled before the new one is put: a window never
      // holds both.
      int at(String event, String requestId) => heard.indexWhere(
        (e) => e.event == event && e.payload['requestId'] == requestId,
      );
      check(at(ConduitEvents.uiSettled, request.requestId))
          .isLessThan(at(ConduitEvents.uiRequest, again.requestId));
      ui.respond(UiResponse(requestId: again.requestId, choice: 'allow'));
      await send;
      check(mcpServer.calls).length.equals(1);
    });

    test('a window\'s "always" refused while the app\'s card\'s "always" '
        'saves is asked again, and answered once that save fails', () async {
      final (chatId: _, :request, :send) = await waitingInApp();
      final id = appApproval()!;
      final save = store.failNextServersWrite = Completer<void>();
      // The app's card answers Always first: its save is held.
      final servers = runtime.container.read(directMcpServersProvider.notifier);
      final card = runtime.container
          .read(directRunRegistryProvider)
          .resolveMcpApprovalAlwaysById(
            id,
            servers.rememberApproval,
            servers.revokeRememberedApproval,
          );
      await store.serversWriteAsked.future;

      ui.respond(
        UiResponse(requestId: request.requestId, choice: 'allowAlways'),
      );

      // Refused while the card's save runs: the window is asked again, with
      // nothing to say about why (no save of its own failed).
      final again = await asked(besides: request.requestId);
      check(again.detail['askedAgain']).isNull();
      check(ui.pending.map((r) => r.requestId))
          .deepEquals(<String>[again.requestId]);
      save.complete();
      await check(card).throws<FileSystemException>();
      check(
        runtime.container
            .read(directRunRegistryProvider)
            .hasLiveMcpApproval(id),
      ).isTrue();
      ui.respond(UiResponse(requestId: again.requestId, choice: 'allow'));
      await send;
      check(mcpServer.calls).length.equals(1);
    });

    test('a window\'s "always" whose save fails is asked again, saying '
        'its save failed, and answered after', () async {
      final (chatId: _, :request, :send) = await waitingInApp();
      final save = store.failNextServersWrite = Completer<void>();

      ui.respond(
        UiResponse(requestId: request.requestId, choice: 'allowAlways'),
      );
      await store.serversWriteAsked.future;
      save.complete();

      final again = await asked(besides: request.requestId);
      check(again.detail['askedAgain']).equals('saveFailed');
      ui.respond(UiResponse(requestId: again.requestId, choice: 'allow'));
      await send;
      check(mcpServer.calls).length.equals(1);
    });

    test('an "always" whose save fails after another account took charge '
        'leaves one request, which goes with the approval', () async {
      final (chatId: _, :request, :send) = await waitingInApp();
      final failed = Completer<void>();
      DebugLogger.sink = _OnRecord('mcp-approval-failed', failed.complete);
      addTearDown(() => DebugLogger.sink = const NullLogSink());
      final save = store.failNextServersWrite = Completer<void>();

      ui.respond(
        UiResponse(requestId: request.requestId, choice: 'allowAlways'),
      );
      await store.serversWriteAsked.future;
      await signInToOpenWebUi();
      // The device's chat stays open: its approval is asked again under the
      // new account while the first answer's save still runs.
      await asked(besides: request.requestId);
      // Signing in moves the account more than once: the request put last
      // is the one that stands.
      final replacement = UiRequest.fromJson(
        heard.lastWhere((e) => e.event == ConduitEvents.uiRequest).payload,
      );
      save.complete();
      await failed.future;

      // The failed save left that request alone, and put no other.
      check(ui.pending.map((r) => r.requestId))
          .deepEquals(<String>[replacement.requestId]);
      check(mcpServer.calls).isEmpty();
      // The app's card denies it: nothing is left waiting.
      runtime.container
          .read(directRunRegistryProvider)
          .resolveMcpApprovalById(
            appApproval()!,
            DirectToolApprovalDecision.deny,
          );
      await settled(replacement.requestId);
      await send;
      check(ui.pending).isEmpty();
    });

    test('leaving the chat takes its request away, unanswered', () async {
      final (chatId: _, :request, :send) = await waitingInApp();
      final id = appApproval()!;

      runtime.container.read(activeConversationProvider.notifier).set(null);

      await settled(request.requestId);
      check(
        ui.respond(UiResponse(requestId: request.requestId, choice: 'allow')),
      ).isFalse();
      // The app's run still waits on its own card.
      final registry = runtime.container.read(directRunRegistryProvider);
      check(registry.hasLiveMcpApproval(id)).isTrue();
      check(mcpServer.calls).isEmpty();
      registry.resolveMcpApprovalById(id, DirectToolApprovalDecision.deny);
      await send;
    });

    test('an account change takes its request away; the window\'s late '
        'answer reaches nothing', () async {
      final (chatId: _, :request, :send) = await waitingInApp();

      await signInToOpenWebUi();

      await settled(request.requestId);
      check(
        ui.respond(UiResponse(requestId: request.requestId, choice: 'allow')),
      ).isFalse();
      check(mcpServer.calls).isEmpty();
      // The chat stays on this device, its run waiting on the app's card.
      runtime.container
          .read(directRunRegistryProvider)
          .resolveMcpApprovalById(
            appApproval()!,
            DirectToolApprovalDecision.deny,
          );
      await send;
    });
  });

  group('Hermes', () {
    late FakeHermesServer hermesServer;

    /// The app's composer on the Hermes agent.
    Future<void> pickAgent() async {
      final models = await readSettled(
        runtime.container,
        modelsProvider.future,
      );
      runtime.container
          .read(selectedModelProvider.notifier)
          .set(models.firstWhere((m) => m.id.startsWith('hermes:agent:')));
    }

    setUp(() async {
      hermesServer = await FakeHermesServer.start();
      addTearDown(hermesServer.close);
      final hermes = HermesService(runtime.container, events: EventBus());
      await hermes.saveSettings(
        HermesSettingsEdit(
          baseUrl: hermesServer.baseUrl,
          apiKey: hermesServer.key,
        ),
      );
      await pickAgent();
    });

    /// The app's new Hermes chat, shown in a window, its answer waiting on
    /// an approval: the request the window is asked, and the send.
    Future<({String chatId, UiRequest request, Future<void> send})>
    waitingInApp() async {
      final opened = Completer<String>();
      final watch = runtime.container.listen(activeConversationProvider, (
        _,
        next,
      ) {
        if (next != null && !opened.isCompleted) opened.complete(next.id);
      });
      final send = durableSend(
        runtime.container,
        'Please approve the cleanup',
        null,
      );
      final chatId = await opened.future;
      watch.close();
      subscribeWindow(events, turns, 'window', <String>[chatId]);
      return (chatId: chatId, request: await asked(), send: send);
    }

    // The fake asks with no choices: the page offers Approve (once) and Deny.
    for (final (choice, reply) in [
      ('once', 'Approved and done.'),
      ('deny', 'Not approved.'),
    ]) {
      test('is offered naming the chat with no choices, and a window\'s '
          '$choice reaches Hermes, once', () async {
        final (:chatId, :request, :send) = await waitingInApp();

        check(request)
          ..has((r) => r.kind, 'kind').equals(UiRequestKind.hermesDecision)
          ..has((r) => r.messageCode, 'code').equals('hermes.approval')
          ..has((r) => r.detail['chatId'], 'chatId').equals(chatId)
          ..has(
            (r) => r.detail['choices'],
            'choices',
          ).isA<List<Object?>>().isEmpty();

        check(
          ui.respond(UiResponse(requestId: request.requestId, choice: choice)),
        ).isTrue();
        await send;
        check(hermesServer.approvals.map((a) => a['choice']))
            .deepEquals(<String>[choice]);
        check(runtime.container.read(chatMessagesProvider).last.content)
            .contains(reply);
      });
    }

    test('an answer Tailscale holds back is asked for again, saying why, '
        'and the next one reaches Hermes', () async {
      final (chatId: _, :request, :send) = await waitingInApp();
      check(request.detail).not((it) => it.containsKey('heldBack'));

      requests.holding = true;
      addTearDown(() => requests.holding = false);
      ui.respond(UiResponse(requestId: request.requestId, choice: 'once'));
      final again = await asked(besides: request.requestId);
      check(again.detail['heldBack']).isA<Map>().deepEquals(heldBackArgs);
      check(hermesServer.approvals).isEmpty();

      requests.holding = false;
      ui.respond(UiResponse(requestId: again.requestId, choice: 'once'));
      await send;
      check(hermesServer.approvals.map((a) => a['choice']))
          .deepEquals(<String>['once']);
    });

    test("the next approval of a run does not say why the last one's answer "
        'was held back', () async {
      final (chatId: _, :request, :send) = await waitingInApp();
      Future<UiRequest> about(String summary) async => UiRequest.fromJson(
        (await hears(
          (e) =>
              e.event == ConduitEvents.uiRequest &&
              (e.payload['messageArgs'] as Map?)?['summary'] == summary,
        )).payload,
      );
      requests.holding = true;
      addTearDown(() => requests.holding = false);
      ui.respond(UiResponse(requestId: request.requestId, choice: 'once'));
      final again = await asked(besides: request.requestId);
      check(again.detail).containsKey('heldBack');

      hermesServer.askNext('Clean the cache folder');
      final next = await about('Clean the cache folder\n\nrm -rf build');
      check(next.detail).not((it) => it.containsKey('heldBack'));
      await settled(again.requestId);

      await pumpEventQueue();
      check(ui.pending.map((r) => r.requestId)).deepEquals([next.requestId]);

      requests.holding = false;
      ui.respond(UiResponse(requestId: next.requestId, choice: 'once'));
      await send;
      check(hermesServer.approvals.map((a) => a['choice']))
          .deepEquals(<String>['once']);
    });

    test('the server no longer taking an approval\'s answer takes its '
        'request away, unanswered', () async {
      final (chatId: _, :request, :send) = await waitingInApp();

      // Hermes's capabilities read again, now without approvals, as the
      // app's card reads them.
      hermesServer.runApprovalResponse = false;
      runtime.container.invalidate(hermesCapabilitiesProvider);

      await settled(request.requestId);
      check(hermesServer.approvals).isEmpty();
      send.ignore();
    });

    test('answered on the app\'s own card, its request goes', () async {
      final (chatId: _, :request, :send) = await waitingInApp();
      final approval = runtime.container
          .read(chatMessagesProvider)
          .map((m) => pendingHermesApprovalOf(runtime.container, m))
          .nonNulls
          .single;

      check(
        await resolveHermesApproval(
          runtime.container,
          approval,
          choice: 'once',
        ),
      ).equals(HermesDecisionAnswerOutcome.answered);

      await settled(request.requestId);
      check(
        ui.respond(UiResponse(requestId: request.requestId, choice: 'deny')),
      ).isFalse();
      await send;
      check(hermesServer.approvals.map((a) => a['choice']))
          .deepEquals(<String>['once']);
    });

    test('Stop takes its request away, unanswered', () async {
      final (:chatId, :request, :send) = await waitingInApp();

      await turns.stop(chatId);

      await settled(request.requestId);
      check(hermesServer.approvals).isEmpty();
      await send.then((_) {}, onError: (Object _) {});
    });

    test('leaving the chat takes its request away, unanswered', () async {
      final (chatId: _, :request, :send) = await waitingInApp();

      runtime.container.read(activeConversationProvider.notifier).set(null);

      await settled(request.requestId);
      check(
        ui.respond(UiResponse(requestId: request.requestId, choice: 'once')),
      ).isFalse();
      check(hermesServer.approvals).isEmpty();
      // The run is the app's, left waiting on its own card.
      send.ignore();
    });

    test('signing out takes its request away', () async {
      final accounts = await signInToOpenWebUi();
      await pickAgent();
      final (chatId: _, :request, :send) = await waitingInApp();

      await accounts.signOut(const AccountSignOut());

      await settled(request.requestId);
      check(hermesServer.approvals).isEmpty();
      // The fake server holds the run until it closes.
      send.ignore();
    });

    test('nothing answers it when the window goes', () async {
      final (chatId: _, :request, :send) = await waitingInApp();

      events.detach('window');
      ui.onWindowsChanged();
      await pumpEventQueue();

      check(ui.pending.map((r) => r.requestId)).contains(request.requestId);
      check(hermesServer.approvals).isEmpty();
      send.ignore();
    });
  });

  group('LibreChat', () {
    late FakeLibreChatChat libreChat;

    setUp(() async {
      libreChat = await FakeLibreChatChat.start();
      addTearDown(libreChat.close);
      libreChat.fake.addUser(email: 'avery@example.com', password: 'pw-avery');
      final accounts = AccountsService(
        runtime.container,
        events: events,
        turns: turns,
      );
      addTearDown(accounts.dispose);
      final signedIn =
          await LibreChatService(
            runtime.container,
            events: events,
            accounts: accounts,
          ).signIn(
            LibreChatSignIn(
              url: libreChat.url,
              email: 'avery@example.com',
              password: 'pw-avery',
            ),
          );
      check(signedIn.outcome).equals(LibreChatSignInOutcome.signedIn);
      await readSettled(
        runtime.container,
        libreChatModelCatalogProvider.future,
      );
      final models = await readSettled(
        runtime.container,
        modelsProvider.future,
      );
      runtime.container
          .read(selectedModelProvider.notifier)
          .set(models.firstWhere((m) => m.id == FakeLibreChatChat.model));
    });

    /// A run paused on one tool call allowing [allowed].
    Map<String, dynamic> toolCall(List<String> allowed) => <String, dynamic>{
      'actionId': 'act-tide',
      'conversationId': 'conv-ridge',
      'payload': <String, dynamic>{
        'type': 'tool_approval',
        'action_requests': <Object>[
          <String, dynamic>{
            'tool_call_id': 'call-tide',
            'name': 'lookup_tide',
            'arguments': <String, dynamic>{'harbour': 'Port Wren'},
          },
        ],
        'review_configs': <Object>[
          <String, dynamic>{
            'tool_call_id': 'call-tide',
            'allowed_decisions': allowed,
          },
        ],
      },
    };

    /// A run paused on one question, its options valued unlike their labels.
    Map<String, dynamic> question({bool multi = false}) => <String, dynamic>{
      'actionId': 'act-pier',
      'conversationId': 'conv-ridge',
      'payload': <String, dynamic>{
        'type': 'ask_user_question',
        'tool_call_id': 'call-pier',
        'question': <String, dynamic>{
          'question': 'Which pier?',
          'multiSelect': multi,
          'options': <Object>[
            <String, dynamic>{'label': 'North pier', 'value': 'north'},
            <String, dynamic>{'label': 'South pier', 'value': 'south'},
          ],
        },
      },
    };

    /// The app's own new LibreChat chat, shown in a window, its reply paused
    /// on [action]: the card the window is asked, and the chat.
    Future<({String chatId, UiRequest request})> pausedInApp(
      Map<String, dynamic> action, {
      bool restored = false,
    }) async {
      final opened = Completer<String>();
      final watch = runtime.container.listen(activeConversationProvider, (
        _,
        next,
      ) {
        if (next?.id == 'conv-ridge' && !opened.isCompleted) {
          opened.complete(next!.id);
        }
      }, fireImmediately: true);
      addTearDown(watch.close);
      durableSend(runtime.container, 'Check the tide', null).ignore();
      await libreChat.streamOpened;
      libreChat
        ..created('question-tide', 'Check the tide')
        ..text('answer-tide', 'Looking');
      final chatId = await opened.future;
      subscribeWindow(events, turns, 'window', <String>[chatId]);
      if (restored) {
        // As a reply followed again after a relaunch: the resumable
        // stream's snapshot holds the pause.
        libreChat.resumed(pause: action);
      } else {
        libreChat.paused(action);
      }
      return (chatId: chatId, request: await asked());
    }

    for (final (decision, text, sent) in <(String, String?, Object)>[
      (
        'approve',
        null,
        <String, dynamic>{'tool_call_id': 'call-tide', 'decision': 'approve'},
      ),
      (
        'reject',
        null,
        <String, dynamic>{'tool_call_id': 'call-tide', 'decision': 'reject'},
      ),
      (
        'edit',
        '{"harbour": "Port Ash"}',
        <String, dynamic>{
          'tool_call_id': 'call-tide',
          'decision': 'edit',
          'editedArguments': <String, dynamic>{'harbour': 'Port Ash'},
        },
      ),
      (
        'respond',
        'High tide at nine',
        <String, dynamic>{
          'tool_call_id': 'call-tide',
          'decision': 'respond',
          'responseText': 'High tide at nine',
        },
      ),
    ]) {
      test('a tool call is offered naming the chat, and "$decision" resumes '
          'the run with it, once', () async {
        final (:chatId, :request) = await pausedInApp(
          toolCall(const ['approve', 'reject', 'edit', 'respond']),
        );
        check(request)
          ..has((r) => r.kind, 'kind').equals(UiRequestKind.libreChatToolCall)
          ..has((r) => r.messageArgs['chatId'], 'chatId').equals(chatId)
          ..has((r) => r.detail['chatId'], 'detail.chatId').equals(chatId)
          ..has((r) => r.messageArgs['title'], 'title').equals('lookup_tide')
          ..has((r) => r.timeoutMs, 'timeoutMs').isNull();
        check(request.detail['allowedDecisions'] as List)
            .deepEquals(<String>['approve', 'reject', 'edit', 'respond']);
        check(
          ui.respond(
            UiResponse(
              requestId: request.requestId,
              choice: decision,
              text: text,
            ),
          ),
        ).isTrue();
        await settled(request.requestId);
        await libreChat.resumesReach(1);
        final body = libreChat.resumes.single as Map;
        check(body['actionId']).equals('act-tide');
        check(body['decisions'] as List).deepEquals(<Object>[sent]);
        check(
          ui.respond(
            UiResponse(requestId: request.requestId, choice: decision),
          ),
        ).isFalse();
      });
    }

    /// The app's reply the pause waits on, as the app's card finds it.
    String pausedAnswer() => runtime.container
        .read(chatMessagesProvider)
        .lastWhere(
          (m) => m.metadata?.containsKey('libreChatPendingAction') ?? false,
        )
        .id;

    test("a question answered with one option resumes the run with the "
        "option's value", () async {
      final (:chatId, :request) = await pausedInApp(question(multi: false));
      check(request)
        ..has((r) => r.kind, 'kind').equals(UiRequestKind.libreChatQuestion)
        ..has((r) => r.detail['chatId'], 'detail.chatId').equals(chatId)
        ..has((r) => r.detail['multiSelect'], 'multiSelect').equals(false);
      check(request.detail['options'] as List).deepEquals(<Object>[
        <String, dynamic>{'label': 'North pier', 'value': 'north'},
        <String, dynamic>{'label': 'South pier', 'value': 'south'},
      ]);
      ui.respond(
        UiResponse(
          requestId: request.requestId,
          choice: 'options',
          text: '[0]',
        ),
      );
      await libreChat.resumesReach(1);
      final body = libreChat.resumes.single as Map;
      check(body['actionId']).equals('act-pier');
      check(body['answer']).equals('north');
    });

    test('several questions come one at a time, numbered, and are sent '
        'together', () async {
      final (:chatId, :request) = await pausedInApp(<String, dynamic>{
        'actionId': 'act-trip',
        'conversationId': 'conv-ridge',
        'payload': <String, dynamic>{
          'type': 'ask_user_question',
          'questions': <Object>[
            <String, dynamic>{
              'id': 'q-pier',
              'question': 'Which pier?',
              'options': <Object>[
                <String, dynamic>{'label': 'North pier', 'value': 'north'},
              ],
            },
            <String, dynamic>{
              'id': 'q-time',
              'question': 'What time?',
              'options': <Object>[],
            },
          ],
        },
      });
      check(request.messageArgs['progress']).equals('1/2');
      ui.respond(
        UiResponse(
          requestId: request.requestId,
          choice: 'options',
          text: '[0]',
        ),
      );
      final second = await asked(besides: request.requestId);
      check(second.messageArgs['progress']).equals('2/2');
      check(second.detail['chatId']).equals(chatId);
      check(libreChat.resumes).isEmpty();
      ui.respond(
        UiResponse(requestId: second.requestId, choice: 'answer', text: 'Nine'),
      );
      await libreChat.resumesReach(1);
      check((libreChat.resumes.single as Map)['answers'] as Map)
          .deepEquals(<String, String>{'q-pier': 'north', 'q-time': 'Nine'});
    });

    test('nothing is sent when the window goes, and the card comes back '
        'when it returns', () async {
      final (:chatId, :request) = await pausedInApp(
        toolCall(const ['approve', 'reject']),
      );

      events.detach('window');
      ui.onWindowsChanged();
      check(libreChat.resumes).isEmpty();

      events.attach('window', (envelope) {
        heard.add(envelope);
        waiting.removeWhere((waiter) {
          final (test, done) = waiter;
          if (!test(envelope)) return false;
          done.complete(envelope);
          return true;
        });
      });
      subscribeWindow(events, turns, 'window', <String>[chatId]);
      final again = await asked(besides: request.requestId);
      check(again.messageArgs['title']).equals('lookup_tide');
      check(libreChat.resumes).isEmpty();
    });

    test('answered on the app\'s own card, its request goes', () async {
      final (chatId: _, :request) = await pausedInApp(
        toolCall(const ['approve', 'reject']),
      );

      await resolveLibreChatPendingAction(
        runtime.container,
        pausedAnswer(), 'act-tide',
        decisions: const {
          'call-tide': LibreChatToolDecisionInput(LibreChatToolDecision.reject),
        },
      );

      await settled(request.requestId);
      check(
        ui.respond(UiResponse(requestId: request.requestId, choice: 'approve')),
      ).isFalse();
      check(libreChat.resumes).length.equals(1);
    });

    test('Stop takes its request away at the press, unanswered', () async {
      final (:chatId, :request) = await pausedInApp(
        toolCall(const ['approve', 'reject']),
      );
      libreChat.abortHold = Completer<void>();

      final stopping = turns.stop(chatId);
      await settled(request.requestId);
      check(
        ui.respond(UiResponse(requestId: request.requestId, choice: 'approve')),
      ).isFalse();
      libreChat.abortHold!.complete();
      await stopping;
      check(libreChat.resumes).isEmpty();
    });

    test('leaving the chat takes its request away, unanswered', () async {
      final (chatId: _, :request) = await pausedInApp(
        toolCall(const ['approve', 'reject']),
      );

      runtime.container.read(activeConversationProvider.notifier).set(null);

      await settled(request.requestId);
      check(
        ui.respond(UiResponse(requestId: request.requestId, choice: 'approve')),
      ).isFalse();
      check(libreChat.resumes).isEmpty();
    });

    test('an answer the server broke on comes back as one that may have '
        'arrived, and the same one is sent again', () async {
      final (:chatId, :request) = await pausedInApp(
        toolCall(const ['approve', 'reject']),
      );
      libreChat.failResumes = 1;

      ui.respond(UiResponse(requestId: request.requestId, choice: 'approve'));
      final again = await asked(besides: request.requestId);
      check(again)
        ..has((r) => r.messageArgs['title'], 'title').equals('lookup_tide')
        ..has(
          (r) => r.detail[UiRequestDetail.unconfirmed],
          'unconfirmed',
        ).equals(UiRequestDetail.again)
        ..has((r) => r.detail[UiRequestDetail.given], 'given').equals('approve')
        ..has((r) => r.detail['chatId'], 'chatId').equals(chatId);
      ui.respond(
        UiResponse(requestId: again.requestId, choice: UiRequestDetail.again),
      );
      await libreChat.resumesReach(2);
    });

    test('a pause the app follows again (its stream resumed with the pause) '
        'is offered too', () async {
      final (:chatId, :request) = await pausedInApp(
        toolCall(const ['approve', 'reject']),
        restored: true,
      );
      check(request.detail['chatId']).equals(chatId);
      ui.respond(UiResponse(requestId: request.requestId, choice: 'approve'));
      await libreChat.resumesReach(1);
    });

    /// Another account of the same server takes the chats over.
    Future<void> switchAccount() => runtime.container
        .read(libreChatRegistryProvider.notifier)
        .save(
          LibreChatAccount.forUser(
            runtime.container.read(activeLibreChatAccountProvider)!.server,
            const LibreChatUser(id: 'user-wren', name: 'Wren'),
          ),
          activate: true,
        );

    test('another LibreChat account taking charge ends its answer as '
        'expired, once', () async {
      final (:chatId, :request) = await pausedInApp(
        toolCall(const ['approve', 'reject']),
      );
      check(turns.isRunning(chatId)).isTrue();

      await switchAccount();
      await settled(request.requestId);
      await hears(
        (e) =>
            e.event == ConduitEvents.chatsOpenChanged &&
            e.payload['chatId'] == null,
      );

      check([
        for (final e in heard)
          if (e.event == ConduitEvents.turnFailed ||
              e.event == ConduitEvents.turnFinished)
            (e.event, e.payload['chatId'], e.payload['code']),
      ]).deepEquals([
        (ConduitEvents.turnFailed, chatId, ConduitErrorCodes.sessionExpired),
        (ConduitEvents.turnFinished, chatId, ConduitErrorCodes.sessionExpired),
      ]);
      check(turns.isRunning(chatId)).isFalse();
    });

    test('a send on its way when another LibreChat account takes charge is '
        'refused as expired', () async {
      const chatId = 'conv-dune';
      final now = DateTime.utc(2026, 12, 24);
      await runtime.container.read(libreChatDatabaseProvider)!.chatsDao
          .upsertServerChat(
            rows: ChatRows(
              chat: ChatRowData(
                id: chatId,
                title: 'Dunes',
                createdAt: 1,
                updatedAt: 1,
              ),
              blobHadTitle: true,
              blobHadHistory: false,
            ),
          );
      runtime.container
          .read(activeConversationProvider.notifier)
          .set(
            withChatStorageProvenance(
              Conversation(
                id: chatId,
                title: 'Dunes',
                createdAt: now,
                updatedAt: now,
              ),
              ChatStorageKind.libreChat,
            ),
          );
      subscribeWindow(events, turns, 'window', <String>[chatId]);

      // The send waits for the chat, which a write still holds.
      final written = Completer<void>();
      final writing = runtime.container
          .read(libreChatChatLocksProvider)
          .runExclusive(chatId, () => written.future);
      final sending = turns.send(SendTurn(chatId: chatId, text: 'And at dusk?'));
      final refused = check(sending).throws<RpcError>(
        (e) =>
            e.has((e) => e.code, 'code').equals(ConduitErrorCodes.sessionExpired),
      );
      await pumpEventQueue();
      await switchAccount();
      await refused;
      written.complete();
      await writing;
    });

    test('another account taking charge takes its request away, and a late '
        'answer sends nothing', () async {
      final (chatId: _, :request) = await pausedInApp(
        toolCall(const ['approve', 'reject']),
      );

      await signInToOpenWebUi();

      await settled(request.requestId);
      check(
        ui.respond(UiResponse(requestId: request.requestId, choice: 'approve')),
      ).isFalse();
      check(libreChat.resumes).isEmpty();
    });
  });
}

/// Secure storage that, while [failNextServersWrite] is set, holds the next
/// write of the Direct MCP servers until it completes and then fails it, as
/// storage that is locked; [serversWriteAsked] completes when it arrives.
final class _SaveGate extends InMemorySecureKeyValueStore {
  Completer<void>? failNextServersWrite;
  final Completer<void> serversWriteAsked = Completer<void>();

  @override
  Future<void> write({required String key, required String? value}) async {
    final gate = failNextServersWrite;
    if (gate == null || key != 'direct_mcp_servers_v1') {
      return super.write(key: key, value: value);
    }
    failNextServersWrite = null;
    serversWriteAsked.complete();
    await gate.future;
    throw const FileSystemException('storage locked');
  }
}

/// Runs [then] once a record naming [message] is written.
final class _OnRecord implements LogSink {
  _OnRecord(this.message, this.then);

  final String message;
  final void Function() then;

  @override
  bool get isVerbose => true;

  @override
  void write(
    LogLevel level,
    String message, {
    String? scope,
    Object? error,
    StackTrace? stackTrace,
  }) {
    if (message.contains(this.message)) then();
  }
}
