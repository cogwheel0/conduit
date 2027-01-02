@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/database_provider.dart'
    show openWebUiCertifiedDatabaseServerProvider;
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show
        answerHermesDecision,
        chatMessagesProvider,
        HermesDecisionAnswerOutcome,
        closeHermesDecision,
        pendingHermesApprovalOf,
        pendingHermesDecisionOf,
        resolveHermesApproval;
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart'
    show hermesSyntheticModel, kHermesDefaultModelId;
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_decision_projection.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart';
import 'package:conduit_core/features/hermes/providers/hermes_sessions_on_screen.dart'
    show hermesConnectionIdentityInUseProvider;
import 'package:conduit_core/features/hermes/services/hermes_local_document_trust_store.dart'
    show kHermesConnectionIdentityMetadataKey;
import 'package:conduit_core/features/hermes/services/hermes_message_mapper.dart'
    show restoreHermesDesktopRunningMessage;
import 'package:conduit_core/features/hermes/services/hermes_pending_decision_store.dart';
import 'package:conduit_core/features/hermes/services/hermes_run_transport.dart'
    show kHermesApprovalMeta, kHermesDecisionMeta, kHermesTransport;
import 'package:conduit_core/features/hermes/services/hermes_session_provenance.dart'
    show kHermesSessionConversationIdPrefix, markNativeHermesConversation;
import 'package:conduit_core/features/notifications/services/waiting_alerts.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/ports.dart'
    show LogLevel, LogSink, NullLogSink;
import 'package:conduit_core/providers/app_providers.dart'
    show
        activeConversationProvider,
        selectedModelProvider,
        loadConversationProvider,
        socketServiceProvider;
import 'package:conduit_core/sync/sync_engine.dart' show syncEngineProvider;
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:json_rpc_2/json_rpc_2.dart' as json_rpc;
import 'package:riverpod/riverpod.dart' show Notifier, NotifierProvider;
import 'package:stream_channel/stream_channel.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_hermes_gateway.dart';
import 'support/fake_owui_auth_server.dart';
import 'support/window.dart';

/// Hermes's approvals and questions in the chat the phone app has open, over
/// a Desktop Gateway, as its native page reads them
/// (`open_chat_approvals_test.dart` has the rest): an answer Hermes's
/// connection refuses leaves an approval to be answered again, and a
/// question waits for the page's answer, which goes through the root and
/// nowhere else.
/// Whether the test's chat is an Open WebUI account's.
var _inAccountChat = false;

void main() {
  late Directory temporary;
  late FakeHermesGateway gateway;
  late CoreRuntime runtime;
  late EventBus events;
  late List<EventEnvelope> heard;
  late List<(bool Function(EventEnvelope), Completer<void>)> waiting;
  late UiRequestsService ui;
  late TurnsService turns;
  late HermesCardsService cards;
  late Conversation chat;
  final now = DateTime.utc(2026, 12, 15);

  HermesDesktopApiService serviceOf(FakeHermesGateway gateway) {
    final service = HermesDesktopApiService(
      config: HermesConfig(
        enabled: true,
        baseUrl: gateway.baseUrl,
        mode: HermesBackendMode.desktopGateway,
        desktopAuthKind: HermesDesktopAuthKind.legacyToken,
        desktopCredentials: HermesDesktopCredentials(legacyToken: 'token'),
      ),
    );
    addTearDown(service.close);
    return service;
  }

  setUp(() async {
    temporary = Directory.systemTemp.createTempSync('approvals-gateway');
    addTearDown(() => temporary.deleteSync(recursive: true));
    gateway = await FakeHermesGateway.start();
    addTearDown(gateway.close);
    final service = serviceOf(gateway);
    runtime = await startTestCore(
      temporary,
      overrides: [
        if (_inAccountChat) socketServiceProvider.overrideWithValue(null),
        _inUse.overrideWith(() => _InUse(service)),
        hermesApiServiceProvider.overrideWith((ref) => ref.watch(_inUse)),
        hermesConfigProvider.overrideWith(
          () => _ChangingConfig(gateway.baseUrl),
        ),
      ],
    );
    addTearDown(runtime.dispose);
    events = EventBus();
    heard = <EventEnvelope>[];
    waiting = <(bool Function(EventEnvelope), Completer<void>)>[];
    events.attach('window', (envelope) {
      heard.add(envelope);
      waiting.removeWhere((waiter) {
        if (!waiter.$1(envelope)) return false;
        waiter.$2.complete();
        return true;
      });
    });
    // The phone host's wiring.
    ui = UiRequestsService(events);
    turns = TurnsService(
      runtime.container,
      events,
      uiRequests: ui,
      followsAppChat: true,
    );
    addTearDown(turns.dispose);
    cards = HermesCardsService(
      runtime.container,
      events,
      hold: turns.holdScope,
      release: turns.releaseScope,
      uiRequests: ui,
    );
    addTearDown(cards.dispose);
    turns.hermesCards = cards;
    chat = markNativeHermesConversation(
      Conversation(
        id: '${kHermesSessionConversationIdPrefix}stored-1',
        title: 'Garden shed',
        createdAt: now,
        updatedAt: now,
        metadata: const <String, dynamic>{
          'backend': 'hermes',
          'hermesSessionId': 'stored-1',
        },
      ),
    );
    runtime.container.read(activeConversationProvider.notifier).set(chat);
  });

  /// Signs in to an Open WebUI server and opens Ada's chat there.
  Future<Conversation> openAccountChat() async {
    final container = runtime.container;
    final owui = await FakeOwuiAuthServer.start(
      users: const {
        'ada@example.com': (id: 'user-ada', name: 'Ada', password: 'pw-ada'),
      },
    );
    addTearDown(owui.close);
    owui
      ..models = const ['kettle-model']
      ..chats.seed('chat-of-ada', userId: 'user-ada', title: 'Garden shed');
    final accounts = AccountsService(container, events: events);
    addTearDown(accounts.dispose);
    final auth = AuthService(container);
    addTearDown(auth.dispose);
    final added = await accounts.add(
      AddAccount(
        server: ServerDraft(name: 'Lab', url: owui.url),
        force: true,
      ),
    );
    await auth.loginWithPassword(
      const PasswordLogin(username: 'ada@example.com', password: 'pw-ada'),
    );
    final certified = Completer<void>();
    final watch = container.listen<String?>(
      openWebUiCertifiedDatabaseServerProvider,
      (_, next) {
        if (next == added.accounts.activeAccountId && !certified.isCompleted) {
          certified.complete();
        }
      },
      fireImmediately: true,
    );
    await certified.future;
    watch.close();
    await container
        .read(syncEngineProvider.notifier)
        .pullChatNow('chat-of-ada');
    final opened = await container.read(
      loadConversationProvider('chat-of-ada').future,
    );
    container.read(activeConversationProvider.notifier).set(opened);
    await pumpEventQueue();
    check(container.read(activeConversationProvider)?.id).equals('chat-of-ada');
    heard.clear();
    return opened;
  }

  Future<void> hears(bool Function(EventEnvelope) test) {
    if (heard.any(test)) return Future<void>.value();
    final done = Completer<void>();
    waiting.add((test, done));
    return done.future;
  }

  List<UiRequest> asked() => <UiRequest>[
    for (final e in heard)
      if (e.event == ConduitEvents.uiRequest) UiRequest.fromJson(e.payload),
  ];
  UiRequest request(int index) => asked()[index];
  bool requests(EventEnvelope e, int count) =>
      e.event == ConduitEvents.uiRequest && asked().length >= count;
  Future<void> settled(String requestId) => hears(
    (e) =>
        e.event == ConduitEvents.uiSettled &&
        e.payload['requestId'] == requestId,
  );

  test('a folder approval the gateway restored is put to the page with its '
      'kind and access, and no session answer; an answer refused while '
      'Hermes\'s connection changes is asked again, and the next answer '
      'reaches the gateway', () async {
    // The gateway restored, on reopening the chat, the approval its agent
    // still waits on: a folder it asks to reach.
    runtime.container.read(chatMessagesProvider.notifier).setMessages(
      <ChatMessage>[
        ChatMessage(
          id: 'answer-1',
          role: 'assistant',
          content: 'I will tidy the shed.',
          timestamp: now,
          metadata: const <String, dynamic>{
            'transport': kHermesTransport,
            'restoredDesktopDecision': true,
            kHermesApprovalMeta: <String, dynamic>{
              'approvalId': 'approval-1',
              'runId': 'run-1',
              'state': 'pending',
              'storedSessionId': 'stored-1',
              'summary': '/srv/[REDACTED]/shed',
              'summaryHidden': 4321,
              'approvalKind': 'access',
              'access': 'read_write',
              'choices': <String>['once', 'session', 'always', 'deny'],
            },
          },
        ),
      ],
    );
    subscribeWindow(events, turns, 'window', <String>[chat.id]);
    await hears((e) => requests(e, 1));
    final first = request(0);
    check(first.detail['chatId']).equals(chat.id);
    check(first.messageArgs['summary']).equals('/srv/[REDACTED]/shed');
    check(first.detail['summaryHidden']).equals(4321);
    check(first.detail['summaryPartHidden']).equals(true);
    check(first.detail['approvalKind']).equals('access');
    check(first.detail['access']).equals('read_write');
    check(first.detail['choices'])
        .isA<List>()
        .deepEquals(<String>['once', 'always', 'deny']);

    // A connection change is under way when the window answers: the core
    // refuses the answer, and sends nothing.
    final config = runtime.container.read(
      hermesConfigProvider.notifier,
    ) as _ChangingConfig;
    config.changing = true;
    check(ui.respond(UiResponse(requestId: first.requestId, choice: 'once')))
        .isTrue();

    await hears((e) => requests(e, 2));
    final again = request(1);
    check(again.requestId).not((it) => it.equals(first.requestId));
    check(again.detail['chatId']).equals(chat.id);
    check(again.detail['approvalKind']).equals('access');
    check(ui.pending.map((r) => r.requestId))
        .deepEquals(<String>[again.requestId]);
    check(gateway.calls.map((c) => c.$1))
        .not((it) => it.contains('request.answer'));

    // Once it has settled, the person's next answer goes through.
    config.changing = false;
    ui.respond(UiResponse(requestId: again.requestId, choice: 'once'));
    await hears(
      (e) =>
          e.event == ConduitEvents.uiSettled &&
          e.payload['requestId'] == again.requestId,
    );
    final answered = Completer<void>();
    final watch = runtime.container.listen<List<ChatMessage>>(
      chatMessagesProvider,
      (_, next) {
        final state =
            (next.single.metadata![kHermesApprovalMeta] as Map)['state'];
        if (state == 'approved' && !answered.isCompleted) answered.complete();
      },
    );
    addTearDown(watch.close);
    await answered.future;
    final answer = gateway.calls.singleWhere((c) => c.$1 == 'request.answer');
    check(answer.$2['id']).equals('approval-1');
    check((answer.$2['result'] as Map)['choice']).equals('once');
  });

  // An Open WebUI chat names no session: Hermes's answer in it does.
  for (final account in [false, true]) {
    group(account ? 'a question in an Open WebUI chat' : 'a question', () {
      setUpAll(() => _inAccountChat = account);
      tearDownAll(() => _inAccountChat = false);
      setUp(() async {
        if (account) chat = await openAccountChat();
      });

      /// The app's answer, waiting on [decision] (Hermes's `hermesDecision`
      /// metadata, as the run transport writes it).
      ChatMessage waitingOn(
        Map<String, Object?> decision, {
        Map<String, Object?> also = const <String, Object?>{},
      }) => ChatMessage(
        id: 'answer-1',
        role: 'assistant',
        content: 'Before I tidy the shed:',
        timestamp: now,
        metadata: <String, dynamic>{
          'transport': kHermesTransport,
          'hermesSessionId': 'stored-1',
          kHermesConnectionIdentityMetadataKey: runtime.container.read(
            hermesConnectionIdentityInUseProvider,
          ),
          ...also,
          kHermesDecisionMeta: <String, Object?>{
            'requestId': 'srq-1',
            'runtimeId': 'rt-stored-1',
            'storedSessionId': 'stored-1',
            'state': 'pending',
            // Hermes waits on its own clock, not the test's.
            'expiresAt': DateTime.now()
                .toUtc()
                .add(const Duration(minutes: 5))
                .toIso8601String(),
            ...decision,
          },
        },
      );

      void show(ChatMessage message) => runtime.container
          .read(chatMessagesProvider.notifier)
          .setMessages(<ChatMessage>[message]);

      /// The app shows [message]'s question, and the page subscribes.
      Future<UiRequest> askedOf(ChatMessage message) async {
        show(message);
        subscribeWindow(events, turns, 'window', <String>[chat.id]);
        await pumpEventQueue();
        check(asked()).length.equals(1);
        return asked().single;
      }

      List<Map<String, dynamic>> answersSent() => <Map<String, dynamic>>[
        for (final (method, params) in gateway.calls)
          if (method == 'request.answer') params,
      ];

      /// The server request method of a question card's kind.
      String method(UiRequestKind kind) => switch (kind) {
        UiRequestKind.hermesSudo => 'sudo',
        UiRequestKind.hermesSecret => 'secret',
        _ => 'clarify',
      };

      /// Another of the person's chats.
      final other = markNativeHermesConversation(
        Conversation(
          id: '${kHermesSessionConversationIdPrefix}stored-2',
          title: 'Window boxes',
          createdAt: now,
          updatedAt: now,
          metadata: const <String, dynamic>{
            'backend': 'hermes',
            'hermesSessionId': 'stored-2',
          },
        ),
      );

      String? stateOf() =>
          (runtime.container
                      .read(chatMessagesProvider)
                      .single
                      .metadata![kHermesDecisionMeta]
                  as Map)['state']
              as String?;

      for (final (name, decision, kind, code, answer, result) in [
        (
          'sudo password',
          <String, Object?>{
            'kind': 'sudo',
            'prompt': 'Password for the demo box',
          },
          UiRequestKind.hermesSudo,
          'hermes.sudo',
          const HermesDecisionAnswer(requestId: '', value: 'demo-pass-41'),
          <String, Object?>{'value': 'demo-pass-41'},
        ),
        (
          'secret',
          <String, Object?>{
            'kind': 'secret',
            'prompt': 'Enter your Demo Weather API key',
          },
          UiRequestKind.hermesSecret,
          'hermes.secret',
          const HermesDecisionAnswer(requestId: '', value: 'demo-secret-7f'),
          <String, Object?>{'value': 'demo-secret-7f'},
        ),
        // Skip, as the Mac's card skips: an empty value, which Hermes reads
        // as none given.
        (
          'secret, skipped',
          <String, Object?>{
            'kind': 'secret',
            'prompt': 'Enter your Demo Weather API key',
          },
          UiRequestKind.hermesSecret,
          'hermes.secret',
          const HermesDecisionAnswer(requestId: '', value: ''),
          <String, Object?>{'value': ''},
        ),
        (
          'reply',
          <String, Object?>{
            'kind': 'clarification',
            'prompt': 'Which shelf first?',
            'choices': <String>['Top', 'Bottom'],
          },
          UiRequestKind.hermesClarify,
          'hermes.clarify',
          const HermesDecisionAnswer(
            requestId: '',
            answers: <HermesClarifyAnswer>[
              HermesClarifyAnswer(questionId: 'q0', answer: 'Top'),
            ],
          ),
          <String, Object?>{
            'answers': <String, Object?>{'q0': 'Top'},
            'outcome': 'submitted',
          },
        ),
        (
          'clarify form',
          <String, Object?>{
            'kind': 'clarification',
            'questions': <Object>[
              <String, Object>{
                'qid': 'q1',
                'question': 'Which pots?',
                'choices': <String>['Clay', 'Plastic'],
                'multi_select': true,
              },
              <String, Object>{'qid': 'q2', 'question': 'Which paint?'},
            ],
          },
          UiRequestKind.hermesClarify,
          'hermes.clarify',
          const HermesDecisionAnswer(
            requestId: '',
            answers: <HermesClarifyAnswer>[
              HermesClarifyAnswer(questionId: 'q1', answer: '["Clay"]'),
              HermesClarifyAnswer(questionId: 'q2'),
            ],
          ),
          <String, Object?>{
            'answers': <String, Object?>{'q1': '["Clay"]', 'q2': null},
            'outcome': 'submitted',
          },
        ),
      ]) {
        test('a $name waiting in the app\'s chat is put to the page naming '
            'it, with no default, and the page\'s answer reaches Hermes '
            'through the app', () async {
          final put = await askedOf(waitingOn(decision));
          check(put)
            ..has((r) => r.kind, 'kind').equals(kind)
            ..has((r) => r.messageCode, 'code').equals(code)
            ..has((r) => r.detail['chatId'], 'chatId').equals(chat.id)
            ..has((r) => r.defaultChoice, 'default').equals('none')
            ..has((r) => r.timeoutMs, 'timeout').isNotNull().isLessOrEqual(
              const Duration(minutes: 5).inMilliseconds,
            );
          if (kind == UiRequestKind.hermesClarify) {
            check(put.detail['questions']).isA<List<Object?>>().isNotEmpty();
          }

          gateway.answers['request.answer'] = (_) => {'status': 'ok'};
          final took = await cards.answer(
            answer.copyWith(requestId: put.requestId),
          );
          check(took.status).equals(HermesDecisionStatus.answered);
          await settled(put.requestId);
          check(answersSent()).length.equals(1);
          check(answersSent().single['id']).equals('srq-1');
          check(answersSent().single['result'])
              .isA<Map<Object?, Object?>>()
              .deepEquals(result);
          // The app's own card goes with it.
          check(stateOf()).equals('resolved');
        });

        // Answered elsewhere first, or expired: Hermes took nothing, which
        // read as "Response sent".
        test('a $name Hermes had already settled closes as settled, not '
            'answered', () async {
          final put = await askedOf(waitingOn(decision));
          gateway.answers['request.answer'] = (_) => {'status': 'expired'};

          final took = await cards.answer(
            answer.copyWith(requestId: put.requestId),
          );

          check(took.status).equals(HermesDecisionStatus.settled);
          await settled(put.requestId);
          check(answersSent()).length.equals(1);
          check(stateOf()).equals('resolved');
        });

        // The answer was checked against the open chat only before and after
        // the service's waits, so it still went once the chat had changed.
        test('a $name whose chat is left while Hermes\'s session resumes is '
            'not sent', () async {
          final put = await askedOf(waitingOn(decision));
          final arrived = Completer<void>();
          final held = Completer<void>();
          gateway.answers['session.resume'] = (params) {
            if (!arrived.isCompleted) arrived.complete();
            return held.future.then(
              (_) => <String, Object?>{
                'session_id': 'rt-${params['session_id']}',
                'stored_session_id': params['session_id'],
                'running': false,
                'info': <String, Object?>{'desktop_contract': gateway.contract},
              },
            );
          };

          final taking = cards.answer(
            answer.copyWith(requestId: put.requestId),
          );
          await arrived.future;
          runtime.container
              .read(activeConversationProvider.notifier)
              .set(other);
          held.complete();
          final took = await taking;

          check(took.status)
              .not((it) => it.equals(HermesDecisionStatus.answered));
          check(answersSent()).isEmpty();
        });

        // Sent and taken, but the chat changed before the answer's result
        // came back: the question stayed open in its turn, shown again on
        // return.
        test('a $name Hermes takes after its chat was left is settled in its '
            'turn', () async {
          final put = await askedOf(waitingOn(decision));
          final service = runtime.container.read(
            hermesApiServiceProvider,
          ) as HermesDesktopApiService;
          final closed = <String>[];
          final listening = service.rpc.events.listen(
            (e) => closed.add('${e.type} ${e.payload['request_id']}'),
          );
          addTearDown(listening.cancel);
          final arrived = Completer<void>();
          final held = Completer<void>();
          gateway.answers['request.answer'] = (_) {
            arrived.complete();
            return held.future.then((_) => <String, Object?>{'status': 'ok'});
          };

          final taking = cards.answer(
            answer.copyWith(requestId: put.requestId),
          );
          await arrived.future;
          runtime.container
              .read(activeConversationProvider.notifier)
              .set(other);
          held.complete();
          await taking;

          await pumpEventQueue();
          check(closed).contains('${method(kind)}.expire srq-1');
          check(answersSent()).length.equals(1);
        });
      }

      // The settled event an answer sent once Hermes took it reached a turn
      // still running, which closed the question while the answer was being
      // confirmed: an ordinary answer came back as settled elsewhere.
      if (!account) {
        test(
          'a password a running turn asks, answered on the page with its '
          'chat open, comes back answered, and is no longer waiting',
          () async {
            final prompts = <WaitingPromptChange>[];
            final watching = runtime.container
                .read(waitingPromptChangesProvider)
                .stream
                .listen(prompts.add);
            addTearDown(watching.cancel);
            // The saved question's write takes a turn of the event loop, as a
            // platform write does: the turn hears what the answer sends meanwhile.
            PreferencesStore.debugOverride(
              PreferencesStore.instance,
              writeInterceptor: (_, key, _) async {
                if (key == PreferenceKeys.hermesPendingDesktopDecisions) {
                  await Future<void>(() {});
                }
                return null;
              },
            );
            gateway.answers['config.get'] = (_) => <String, Object?>{
              'value': 'medium',
            };
            final submitted = Completer<void>();
            gateway.answers['prompt.submit'] = (_) {
              if (!submitted.isCompleted) submitted.complete();
              return <String, Object?>{'status': 'streaming'};
            };
            gateway.answers['request.answer'] = (_) => <String, Object?>{
              'status': 'ok',
            };
            subscribeWindow(events, turns, 'window', <String>[chat.id]);
            await turns.send(SendTurn(chatId: chat.id, text: 'Tidy the shed'));
            await submitted.future;
            await pumpEventQueue();
            gateway
              ..event('rt-stored-1', 'message.start', const <String, Object?>{})
              ..serverRequest('srq-9', 'sudo', const <String, Object?>{
                'session_id': 'rt-stored-1',
                'command': 'Password for the demo box',
              });
            await hears((e) => requests(e, 1));

            final took = await cards.answer(
              HermesDecisionAnswer(
                requestId: asked().single.requestId,
                value: 'demo-pass-41',
              ),
            );

            check(took.status).equals(HermesDecisionStatus.answered);
            check(answersSent()).length.equals(1);
            // Settled now, while the turn runs on: not at its end.
            final opened = prompts.whereType<WaitingPromptOpened>().single;
            check(prompts.last)
                .isA<WaitingPromptSettled>()
                .has((it) => it.key, 'key')
                .equals(opened.key);
          },
        );
      }

      // Reopened while its turn waits: the question as saved, its own row,
      // then the running turn's, which asks it again. Closing it on the saved
      // row settles the running turn's prompt.
      if (!account) {
        test('a password asked again on reopening, closed on its saved row, is '
            'no longer waiting', () async {
          final prompts = <WaitingPromptChange>[];
          // The gateway's request comes over its socket.
          final opening = Completer<WaitingPromptOpened>();
          final watching = runtime.container
              .read(waitingPromptChangesProvider)
              .stream
              .listen((change) {
                prompts.add(change);
                if (change is WaitingPromptOpened && !opening.isCompleted) {
                  opening.complete(change);
                }
              });
          addTearDown(watching.cancel);
          gateway.answers['config.get'] = (_) => <String, Object?>{
            'value': 'medium',
          };
          final submitted = Completer<void>();
          gateway.answers['prompt.submit'] = (_) {
            if (!submitted.isCompleted) submitted.complete();
            return <String, Object?>{'status': 'streaming'};
          };
          await turns.send(SendTurn(chatId: chat.id, text: 'Tidy the shed'));
          await submitted.future;
          await pumpEventQueue();
          final shown = runtime.container.read(chatMessagesProvider);
          final saved = hermesPendingDesktopDecisionMessages(
            <HermesPendingDesktopDecision>[
              HermesPendingDesktopDecision(
                origin: gateway.baseUrl,
                storedSessionId: 'stored-1',
                runtimeId: 'rt-stored-1',
                requestId: 'srq-9',
                kind: HermesPendingDesktopDecisionKind.sudo,
                expiresAt: DateTime.now().toUtc().add(
                  const Duration(minutes: 5),
                ),
                prompt: 'Password for the demo box',
              ),
            ],
            modelId: 'hermes:agent:demo',
          ).single;
          runtime.container.read(chatMessagesProvider.notifier).setMessages([
            ...shown.take(shown.length - 1),
            saved,
            shown.last,
          ]);
          gateway
            ..event('rt-stored-1', 'message.start', const <String, Object?>{})
            ..serverRequest('srq-9', 'sudo', const <String, Object?>{
              'session_id': 'rt-stored-1',
              'command': 'Password for the demo box',
            });
          final opened = await opening.future;

          closeHermesDecision(runtime.container, saved.id, 'srq-9');

          check(prompts.last)
              .isA<WaitingPromptSettled>()
              .has((it) => it.key, 'key')
              .equals(opened.key);
        });
      }

      test('an MCP set-up waiting in the app\'s chat is put to the page as a '
          'Hermes decision naming it', () async {
        final put = await askedOf(
          waitingOn(<String, Object?>{
            'kind': 'mcpSetup',
            'mcpServer': 'Demo Notes',
            'mcpAction': 'Connect',
          }),
        );
        check(put)
          ..has((r) => r.kind, 'kind').equals(UiRequestKind.hermesDecision)
          ..has((r) => r.messageCode, 'code').equals('hermes.mcpSetup')
          ..has((r) => r.messageArgs['server'], 'server').equals('Demo Notes')
          ..has((r) => r.detail['chatId'], 'chatId').equals(chat.id)
          ..has((r) => r.defaultChoice, 'default').equals('none');
      });

      test(
        'one of another session than its answer\'s is not answered',
        () async {
          final put = await askedOf(
            waitingOn(<String, Object?>{
              'kind': 'sudo',
              'prompt': 'Password',
              'storedSessionId': 'stored-2',
            }),
          );
          final took = await cards.answer(
            HermesDecisionAnswer(
              requestId: put.requestId,
              value: 'demo-pass-41',
            ),
          );
          check(took.status).equals(HermesDecisionStatus.failed);
          check(answersSent()).isEmpty();
        },
      );

      test('an MCP server\'s removal takes Not Now, and no approval', () async {
        final put = await askedOf(
          waitingOn(<String, Object?>{
            'requestId': 'op-1/docs',
            'kind': 'mcpSetup',
            'mcpServer': 'docs',
            'mcpAction': 'remove',
          }),
        );
        for (final (value, status) in [
          ('approve', HermesDecisionStatus.failed),
          ('decline', HermesDecisionStatus.answered),
        ]) {
          final took = await cards.answer(
            HermesDecisionAnswer(requestId: put.requestId, value: value),
          );
          check(because: value, took.status).equals(status);
        }
        check(stateOf()).equals('resolved');
      });

      const waitsForYes = <String, Object?>{
        'restoredDesktopDecision': true,
        kHermesApprovalMeta: <String, dynamic>{
          'approvalId': 'approval-1',
          'runId': 'run-1',
          'state': 'pending',
          'storedSessionId': 'stored-1',
          'summary': 'rm -r shed/old',
          'choices': <String>['once', 'deny'],
        },
      };
      String? approvalState() =>
          (runtime.container
                      .read(chatMessagesProvider)
                      .single
                      .metadata![kHermesApprovalMeta]
                  as Map)['state']
              as String?;

      if (account) {
        for (final (what, decision, also)
            in <(String, Map<String, Object?>, Map<String, Object?>)>[
              ('a password', {'kind': 'sudo', 'prompt': 'Password'}, const {}),
              (
                'a form',
                {
                  'kind': 'clarification',
                  'questions': [
                    {'qid': 'q1', 'question': 'Which paint?'},
                  ],
                },
                const {},
              ),
              ('an approval', const {'state': 'resolved'}, waitsForYes),
            ]) {
          test('$what another connection asked is not answered through the one '
              'in use, though it knows the session', () async {
            final container = runtime.container;
            final message = waitingOn(decision, also: also);
            final put = await askedOf(message);
            final question = pendingHermesDecisionOf(message);
            final approval = pendingHermesApprovalOf(container, message);

            final other = await FakeHermesGateway.start();
            addTearDown(other.close);
            for (final each in [gateway, other]) {
              each.answers['request.answer'] = (_) => {'status': 'ok'};
            }
            (container.read(hermesConfigProvider.notifier) as _ChangingConfig)
                .change();
            container.read(_inUse.notifier).change(serviceOf(other));

            if (question != null) {
              final outcome = await answerHermesDecision(
                container,
                question,
                ownerConversationId: chat.id,
                value: 'demo-pass-41',
                answers: const {'q1': 'White'},
              );
              // As one whose time is over.
              check(outcome).equals(HermesDecisionAnswerOutcome.settled);
            }
            if (approval != null) {
              check(
                await resolveHermesApproval(
                  container,
                  approval,
                  choice: 'once',
                ),
              ).equals(HermesDecisionAnswerOutcome.failed);
              check(pendingHermesApprovalOf(container, message)).isNull();
            }
            await pumpEventQueue();
            for (final each in [gateway, other]) {
              check(each.calls.map((c) => c.$1).toList())
                ..not((it) => it.contains('request.answer'))
                ..not((it) => it.contains('session.resume'));
            }
            await settled(put.requestId);
          });
        }
      }

      for (final (what, leaves, outcome) in [
        ('whose chat is left', true, HermesDecisionAnswerOutcome.failed),
        ('whose card goes', false, HermesDecisionAnswerOutcome.failed),
        ('Hermes settled', null, HermesDecisionAnswerOutcome.settled),
      ]) {
        test('an approval $what while its session resumes is not given', () async {
          final container = runtime.container;
          final message = waitingOn(const {
            'state': 'resolved',
          }, also: waitsForYes);
          show(message);
          final arrived = Completer<void>();
          final held = Completer<void>();
          gateway.answers['session.resume'] = (params) {
            if (!arrived.isCompleted) arrived.complete();
            return held.future.then(
              (_) => <String, Object?>{
                'session_id': 'rt-${params['session_id']}',
                'stored_session_id': params['session_id'],
                'running': false,
                'info': <String, Object?>{'desktop_contract': gateway.contract},
              },
            );
          };
          gateway.answers['request.answer'] = (_) => {'status': 'expired'};
          var there = true;
          final taking = resolveHermesApproval(
            container,
            pendingHermesApprovalOf(container, message)!,
            choice: 'once',
            isCurrent: () => there,
          );
          await arrived.future;
          check(approvalState()).equals('resolving');
          if (leaves ?? false) {
            container.read(activeConversationProvider.notifier).set(other);
          } else {
            there = leaves == null;
          }
          held.complete();
          check(await taking).equals(outcome);
          check(answersSent()).length.equals(there && leaves == null ? 1 : 0);
          if (leaves == false) check(approvalState()).equals('pending');
          if (leaves == null) check(approvalState()).equals('settled');
        });
      }

      // From the send to the answer, in a chat that names no session.
      if (account) {
        /// A turn in the chat, until Hermes asks [method]; [submitted] hears each
        /// message Hermes gets.
        Future<UiRequest> asksInATurn(
          String method, {
          void Function()? submitted,
        }) async {
          gateway.answers['config.get'] = (_) => {'value': 'medium'};
          gateway.answers['session.create'] = (_) => {
            'session_id': 'rt-stored-9',
            'stored_session_id': 'stored-9',
            'info': {'desktop_contract': gateway.contract},
          };
          final began = Completer<void>();
          gateway.answers['prompt.submit'] = (_) {
            began.isCompleted ? submitted?.call() : began.complete();
            return {'status': 'streaming'};
          };
          runtime.container
              .read(selectedModelProvider.notifier)
              .set(hermesSyntheticModel());
          subscribeWindow(events, turns, 'window', <String>[chat.id]);
          unawaited(
            turns
                .send(
                  SendTurn(
                    chatId: chat.id,
                    model: kHermesDefaultModelId,
                    text: 'Tidy the shed',
                  ),
                )
                .then((_) {}),
          );
          await began.future;
          await pumpEventQueue();
          gateway
            ..event('rt-stored-9', 'message.start', const {})
            ..serverRequest('srq-9', method, const {
              'session_id': 'rt-stored-9',
              'command': 'Clear the top shelf',
            });
          await hears((e) => requests(e, 1));
          return asked().single;
        }

        void endTurn(String words) => gateway
          ..event('rt-stored-9', 'message.complete', {'text': words})
          ..event('rt-stored-9', 'session.info', {'running': false});

        test('a message typed while Hermes asks is queued, and goes to it once '
            'the turn has ended', () async {
          final again = Completer<void>();
          final put = await asksInATurn('sudo', submitted: again.complete);
          gateway.answers['request.answer'] = (_) => {'status': 'ok'};

          final queued = await turns.queueAddStored(
            QueueAdd(chatId: chat.id, text: 'And the lower one?'),
          );
          check(queued.drafts.map((d) => d.text))
              .deepEquals(['And the lower one?']);
          check(queued.hermes).equals(QueueHermes.none);
          await cards.answer(
            HermesDecisionAnswer(
              requestId: put.requestId,
              value: 'demo-pass-41',
            ),
          );
          await pumpEventQueue();
          check(gateway.paramsOf('prompt.submit')).length.equals(1);

          endTurn('Cleared.');
          await again.future;
          final [first, second] = gateway.paramsOf('prompt.submit');
          check(jsonEncode(first)).contains('Tidy the shed');
          check(jsonEncode(second)).contains('And the lower one?');
          check(gateway.paramsOf('session.create')).length.equals(1);
          await pumpEventQueue();
          check(turns.queueGet(chat.id).drafts).isEmpty();
          gateway.event('rt-stored-9', 'message.start', const {});
          endTurn('That too.');
          await hears(
            (_) =>
                heard
                    .where((e) => e.event == ConduitEvents.turnFinished)
                    .length ==
                2,
          );
        });

        for (final (method, choice, result) in [
          ('sudo', 'demo-pass-41', {'value': 'demo-pass-41'}),
          ('approval', 'once', {'choice': 'once'}),
          ('approval', 'deny', {'choice': 'deny'}),
        ]) {
          test(
            'what a running turn asks reaches Hermes: $method, $choice',
            () async {
              final put = await asksInATurn(method);
              final answered = Completer<void>();
              gateway.answers['request.answer'] = (_) {
                answered.complete();
                return {'status': 'ok'};
              };
              if (method == 'approval') {
                ui.respond(
                  UiResponse(requestId: put.requestId, choice: choice),
                );
              } else {
                await cards.answer(
                  HermesDecisionAnswer(requestId: put.requestId, value: choice),
                );
              }
              await answered.future;
              await settled(put.requestId);
              check(answersSent().single['id']).equals('srq-9');
              check(answersSent().single['result'])
                  .isA<Map<Object?, Object?>>()
                  .deepEquals(result);
              endTurn('Cleared.');
              await hears((e) => e.event == ConduitEvents.turnFinished);
            },
          );
        }
      }

      test('nothing answers it: the page going leaves it waiting, and the app '
          'leaving the chat takes it back unanswered', () async {
        final put = await askedOf(
          waitingOn(<String, Object?>{'kind': 'sudo', 'prompt': 'Password'}),
        );

        events.detach('window');
        ui.onWindowsChanged();
        await pumpEventQueue();
        check(ui.pending.map((r) => r.requestId)).contains(put.requestId);

        events.attach('window', heard.add);
        runtime.container.read(activeConversationProvider.notifier).set(null);
        await settled(put.requestId);
        check(ui.pending).isEmpty();
        // An answer that comes after is not sent.
        final late = await cards.answer(
          HermesDecisionAnswer(requestId: put.requestId, value: 'too-late'),
        );
        check(late.status)
            .not((it) => it.equals(HermesDecisionStatus.answered));
        check(answersSent()).isEmpty();
      });

      test('answered on the app\'s own card, its request goes', () async {
        final message = waitingOn(<String, Object?>{
          'kind': 'secret',
          'prompt': 'Enter your Demo Weather API key',
        });
        final put = await askedOf(message);

        final outcome = await answerHermesDecision(
          runtime.container,
          pendingHermesDecisionOf(message)!,
          ownerConversationId: chat.id,
          value: 'demo-secret-7f',
        );
        check(outcome.name).equals('answered');

        await settled(put.requestId);
        check(ui.pending).isEmpty();
        check(answersSent()).length.equals(1);
      });

      test(
        'asked again under new ids (a resumed session), it keeps its '
        'request, and the answer goes to the question as asked now',
        () async {
          final first = waitingOn(<String, Object?>{
            'kind': 'secret',
            'prompt': 'Enter your Demo Weather API key',
          });
          final put = await askedOf(first);

          show(
            waitingOn(<String, Object?>{
              'kind': 'secret',
              'prompt': 'Enter your Demo Weather API key',
              'requestId': 'srq-2',
              'runtimeId': 'rt-2',
            }),
          );
          await pumpEventQueue();
          check(asked()).length.equals(1);
          check(ui.pending.map((r) => r.requestId))
              .deepEquals(<String>[put.requestId]);

          final took = await cards.answer(
            HermesDecisionAnswer(
              requestId: put.requestId,
              value: 'demo-secret-7f',
            ),
          );
          check(took.status).equals(HermesDecisionStatus.answered);
          check(answersSent().single['id']).equals('srq-2');
        },
      );

      // A resumed session replays the form with the answers another surface
      // locked meanwhile: under new ids, or under the same ones (Hermes keeps
      // a request's id while its locks change, and the core reads a replay
      // with more locked as news).
      for (final (name, requestId, runtimeId) in [
        ('new ids', 'srq-2', 'rt-2'),
        ('the same ids', 'srq-1', 'rt-stored-1'),
      ]) {
        test('a form asked again under $name with a question locked elsewhere '
            'sends no answer for that question, so the lock stands', () async {
          List<Map<String, Object?>> questions({required bool locked}) => [
            <String, Object?>{
              'qid': 'q1',
              'question': 'Which pots?',
              'choices': <String>['Clay', 'Plastic'],
              'multi_select': true,
              if (locked) 'locked': true,
              if (locked) 'answer': '["Clay"]',
            },
            <String, Object?>{'qid': 'q2', 'question': 'Which paint?'},
          ];
          final put = await askedOf(
            waitingOn(<String, Object?>{
              'kind': 'clarification',
              'questions': questions(locked: false),
            }),
          );

          // The same card, the same request, put again with the lock.
          show(
            waitingOn(<String, Object?>{
              'kind': 'clarification',
              'questions': questions(locked: true),
              'requestId': requestId,
              'runtimeId': runtimeId,
            }),
          );
          await pumpEventQueue();
          check(asked().map((r) => r.requestId))
              .deepEquals(<String>[put.requestId, put.requestId]);
          check(
            ((asked().last.detail['questions'] as List).first as Map)['locked'],
          ).equals(true);
          check(
            ((ui.pending.single.detail['questions'] as List).first
                as Map)['locked'],
          ).equals(true);

          // A page that has not drawn the lock yet still answers it.
          final took = await cards.answer(
            HermesDecisionAnswer(
              requestId: put.requestId,
              answers: const <HermesClarifyAnswer>[
                HermesClarifyAnswer(questionId: 'q1', answer: '["Plastic"]'),
                HermesClarifyAnswer(questionId: 'q2', answer: 'Teal'),
              ],
            ),
          );
          check(took.status).equals(HermesDecisionStatus.answered);
          check(answersSent().single['id']).equals(requestId);
          check(answersSent().single['result'])
              .isA<Map<Object?, Object?>>()
              .deepEquals(<String, Object?>{
                'answers': <String, Object?>{'q2': 'Teal'},
                'outcome': 'submitted',
              });
        });
      }

      test('an approval on the same answer shows first, as on the app\'s '
          'card; the question follows once it is answered', () async {
        final put = await askedOf(
          waitingOn(
            <String, Object?>{'kind': 'sudo', 'prompt': 'Password'},
            also: <String, Object?>{
              'restoredDesktopDecision': true,
              kHermesApprovalMeta: <String, dynamic>{
                'approvalId': 'approval-1',
                'runId': 'run-1',
                'state': 'pending',
                'storedSessionId': 'stored-1',
                'summary': 'rm -r shed/old',
                'choices': <String>['once', 'deny'],
              },
            },
          ),
        );
        check(put.messageCode).equals('hermes.approval');

        ui.respond(UiResponse(requestId: put.requestId, choice: 'once'));
        await hears((e) => requests(e, 2));
        check(request(1).messageCode).equals('hermes.sudo');
      });

      // The app reopens a Hermes chat whose turn still waits on a secret: the
      // transcript, then the question as saved (its own row), then the
      // running turn's row, onto which the resume replays the same question.
      for (final value in account ? const <String>[] : ['', 'demo-secret-7f']) {
        test('a question asked again on reopening, and answered there '
            '(${value.isEmpty ? 'skipped' : 'typed'}), leaves nothing waiting', () async {
          final expires = DateTime.now().toUtc().add(
            const Duration(minutes: 5),
          );
          var messages = <ChatMessage>[
            ChatMessage(
              id: 'answer-0',
              role: 'assistant',
              content: 'Here is the forecast plan.',
              timestamp: now,
              metadata: const <String, dynamic>{
                'transport': kHermesTransport,
                'hermesSessionId': 'stored-1',
              },
            ),
            ...hermesPendingDesktopDecisionMessages(
              <HermesPendingDesktopDecision>[
                HermesPendingDesktopDecision(
                  origin: gateway.baseUrl,
                  storedSessionId: 'stored-1',
                  runtimeId: 'rt-stored-1',
                  requestId: 'srq-1',
                  kind: HermesPendingDesktopDecisionKind.secret,
                  expiresAt: expires,
                  prompt: 'Enter your Demo Weather API key',
                ),
              ],
              modelId: 'hermes:agent:demo',
            ),
          ];
          messages = restoreHermesDesktopRunningMessage(
            messages,
            sessionId: 'stored-1',
            modelId: 'hermes:agent:demo',
            isRunning: true,
          );
          final running = messages.last;
          messages[messages.length - 1] = running.copyWith(
            metadata: <String, dynamic>{
              ...?running.metadata,
              'transport': kHermesTransport,
              'hermesSessionId': 'stored-1',
              kHermesDecisionMeta: <String, Object?>{
                'state': 'pending',
                'kind': 'secret',
                'requestId': 'srq-1',
                'runtimeId': 'rt-stored-1',
                'storedSessionId': 'stored-1',
                'prompt': 'Enter your Demo Weather API key',
                'expiresAt': expires.toIso8601String(),
              },
            },
          );
          runtime.container
              .read(chatMessagesProvider.notifier)
              .setMessages(messages);
          subscribeWindow(events, turns, 'window', <String>[chat.id]);
          await pumpEventQueue();
          final put = asked().single;

          final took = await cards.answer(
            HermesDecisionAnswer(requestId: put.requestId, value: value),
          );
          check(took.status).equals(HermesDecisionStatus.answered);
          await settled(put.requestId);
          await pumpEventQueue();
          check(answersSent()).length.equals(1);
          check(answersSent().single['result'] as Map)
              .deepEquals(<String, Object?>{'value': value});
          // Hermes took it: nothing waits on either row, so neither page shows
          // the question again.
          check(
            runtime.container
                .read(chatMessagesProvider)
                .map(pendingHermesDecisionOf)
                .nonNulls,
          ).isEmpty();
          check(asked()).length.equals(1);
        });
      }

      test('a password or secret goes only into the answer: never a log, an '
          'event, a request put again, or anything saved', () async {
        const secret = 'demo-secret-7f';
        final records = <String>[];
        DebugLogger.sink = _Records(records);
        addTearDown(() => DebugLogger.sink = const NullLogSink());
        final put = await askedOf(
          waitingOn(<String, Object?>{
            'kind': 'secret',
            'prompt': 'Enter your Demo Weather API key',
          }),
        );

        // Hermes refuses the first answer; the page sends it again.
        gateway.answers['request.answer'] = (_) =>
            const FakeRpcRefusal(5000, 'Not now');
        final failed = await cards.answer(
          HermesDecisionAnswer(requestId: put.requestId, value: secret),
        );
        check(failed.status).equals(HermesDecisionStatus.failed);

        // A page connecting meanwhile, over the protocol, is sent the request
        // again as it subscribes; it answers that one. Everything the host
        // writes to it is kept.
        final pipe = StreamChannelController<String>(sync: true);
        final page = RpcSession(
          sessionId: 'page',
          channel: pipe.local,
          system: SystemService(
            paths: testDaemonPaths,
            platform: 'ios',
            daemonVersion: '0.0.0-test',
            requestStop: (_) => fail('nothing here stops the host'),
          ),
          events: events,
          services: () =>
              CoreServices(turns: turns, uiRequests: ui, hermesCards: cards),
        );
        unawaited(page.listen());
        final written = <String>[];
        final client = json_rpc.Peer(
          pipe.foreign.changeStream(
            (frames) => frames.map((frame) => (written..add(frame)).last),
          ),
        );
        final replayed = <UiRequest>[];
        registerEventSink(
          client,
          onEvent: (envelope) {
            if (envelope.event == ConduitEvents.uiRequest) {
              replayed.add(UiRequest.fromJson(envelope.payload));
            }
          },
        );
        unawaited(client.listen());
        addTearDown(() async {
          await client.close();
          await page.close();
        });
        await client.sendRequest(
          ConduitMethods.systemHandshake,
          HandshakeRequest(
            protocolVersion: kConduitProtocolVersion,
            clientName: 'test',
            clientVersion: '0.0.0',
            windowKind: WindowKind.headless,
            locale: 'en',
          ).toJson(),
        );
        await client.sendRequest(
          ConduitMethods.eventsSubscribe,
          EventSubscription(scopes: <String>[chat.id]).toJson(),
        );
        check(replayed.map((r) => r.requestId))
            .deepEquals(<String>[put.requestId]);
        check(replayed.single.kind).equals(UiRequestKind.hermesSecret);

        gateway.answers.remove('request.answer');
        final took = HermesDecisionResult.fromJson(
          ((await client.sendRequest(
            ConduitMethods.hermesDecisionsAnswer,
            HermesDecisionAnswer(
              requestId: replayed.single.requestId,
              value: secret,
            ).toJson(),
          )) as Map).cast<String, dynamic>(),
        );
        check(took.status).equals(HermesDecisionStatus.answered);
        await settled(put.requestId);
        await pumpEventQueue();

        check(answersSent()).length.equals(2);
        check(records.where((r) => r.contains(secret))).isEmpty();
        check(
          heard
              .map((e) => jsonEncode(e.payload))
              .where((p) => p.contains(secret)),
        ).isEmpty();
        check(written).isNotEmpty();
        check(written.where((frame) => frame.contains(secret))).isEmpty();
        check(jsonEncode(runtime.container.read(chatMessagesProvider)))
            .not((it) => it.contains(secret));
        await runtime.dispose();
        final saved = <String>[
          for (final file in temporary.listSync(recursive: true))
            if (file is File && file.readAsBytesSync().containsText(secret))
              file.path,
        ];
        check(saved).isEmpty();
      });
    });
  }
}

/// A Desktop Gateway connection whose settings are being changed while
/// [changing] says so: no session action is admitted meanwhile.
/// The gateway's service in use.
final _inUse = NotifierProvider<_InUse, HermesDesktopApiService>(
  () => throw StateError('overridden by the test'),
);

final class _InUse extends Notifier<HermesDesktopApiService> {
  _InUse(this._first);
  final HermesDesktopApiService _first;

  @override
  HermesDesktopApiService build() => _first;
  void change(HermesDesktopApiService service) => state = service;
}

final class _ChangingConfig extends HermesConfigController {
  _ChangingConfig(this._baseUrl);
  final String _baseUrl;
  bool changing = false;

  /// Another connection comes into use.
  void change() => state = state.copyWith(
    baseUrl: 'https://other-hermes.example',
    connectionId: 'conn-other',
  );

  @override
  HermesConfig build() => HermesConfig(
    enabled: true,
    baseUrl: _baseUrl,
    mode: HermesBackendMode.desktopGateway,
    connectionId: 'conn-demo',
  );

  @override
  int? captureSessionActionAdmission() =>
      changing ? null : super.captureSessionActionAdmission();
}

/// Every log record, as its message and error text.
final class _Records implements LogSink {
  _Records(this.records);

  final List<String> records;

  @override
  bool get isVerbose => true;

  @override
  void write(
    LogLevel level,
    String message, {
    String? scope,
    Object? error,
    StackTrace? stackTrace,
  }) => records.add('$message $error');
}

extension on List<int> {
  bool containsText(String text) =>
      latin1.decode(this, allowInvalid: true).contains(text);
}
