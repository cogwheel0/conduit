@TestOn('vm')
library;

import 'dart:typed_data';

import 'package:clock/clock.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_error_surface.dart';
import 'package:conduit_core/features/hermes/models/hermes_inline_diff.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_backend_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_transport.dart';
import 'package:conduit_core/features/hermes/services/hermes_api_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_run_transport.dart';
import 'package:conduit_core/features/hermes/services/hermes_session_provenance.dart'
    show markNativeHermesConversation;
import 'package:conduit_core/features/tailscale/models/tailscale_models.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_router.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:conduit_services/src/message_blocks.dart';
import 'package:conduit_services/src/tailscale_refusal_error.dart';
import 'package:dio/dio.dart';
import 'package:fake_async/fake_async.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

/// The Hermes agent's cards: what a question the agent waits on becomes for
/// the windows, and what an answer's blocks carry for its cards.
void main() {
  group('questions', () {
    late EventBus events;
    late List<EventEnvelope> seen;
    late UiRequestsService broker;
    late HermesCardsService cards;
    late ProviderContainer container;
    late List<String> held;

    setUp(() {
      events = EventBus();
      seen = <EventEnvelope>[];
      events.attach('w1', seen.add);
      broker = UiRequestsService(events);
      container = ProviderContainer(
        overrides: [
          activeConversationProvider.overrideWith(
            () => _Chat(
              Conversation(
                id: 'c1',
                title: 'Garden shed',
                createdAt: DateTime.utc(2026, 11, 11),
                updatedAt: DateTime.utc(2026, 11, 11),
              ),
            ),
          ),
        ],
      );
      addTearDown(container.dispose);
      held = <String>[];
      cards = HermesCardsService(
        container,
        events,
        hold: (chatId) async {
          held.add(chatId);
          return container;
        },
        release: (chatId) => held.remove(chatId),
        uiRequests: broker,
      );
    });

    ChatMessage answer(Map<String, dynamic> decision) => ChatMessage(
      id: 'answer-1',
      role: 'assistant',
      content: '',
      timestamp: DateTime.utc(2026, 11, 11),
      metadata: <String, dynamic>{
        'transport': kHermesTransport,
        'hermesSessionId': 'session-1',
        kHermesDecisionMeta: <String, dynamic>{
          'requestId': 'srq-1',
          'runtimeId': 'runtime-1',
          'expiresAt': DateTime.now()
              .toUtc()
              .add(const Duration(minutes: 5))
              .toIso8601String(),
          'state': 'pending',
          ...decision,
        },
      },
    );

    List<UiRequest> requests() => <UiRequest>[
      for (final e in seen)
        if (e.event == ConduitEvents.uiRequest) UiRequest.fromJson(e.payload),
    ];

    List<String> settled() => <String>[
      for (final e in seen)
        if (e.event == ConduitEvents.uiSettled)
          UiSettled.fromJson(e.payload).requestId,
    ];

    test('a secret request asks the windows once, for a value', () async {
      final message = answer(<String, dynamic>{
        'kind': 'secret',
        'prompt': 'Enter your Demo Weather API key',
      });
      cards.project('local:hermes_session-1', container, 'c1', message);
      // The same answer projected again asks nothing more.
      cards.project('local:hermes_session-1', container, 'c1', message);
      await pumpEventQueue();

      final asked = requests();
      expect(asked, hasLength(1));
      expect(asked.single.kind, UiRequestKind.hermesSecret);
      expect(
        asked.single.messageArgs['prompt'],
        'Enter your Demo Weather API key',
      );
      expect(asked.single.detail['chatId'], 'local:hermes_session-1');
      // It waits as long as Hermes does, no longer.
      expect(asked.single.timeoutMs, inInclusiveRange(1, 300000));
      // The chat's scope is held while the question waits.
      expect(held, <String>['local:hermes_session-1']);
    });

    test('a clarify form carries its questions, choices bare', () async {
      cards.project(
        'local:hermes_session-1',
        container,
        'c1',
        answer(<String, dynamic>{
          'kind': 'clarification',
          'questions': <Object>[
            <String, Object>{
              'qid': 'q0',
              'question': 'Which cuisine should the demo menu use?',
              'choices': <String>['Mediterranean (Recommended)', 'Japanese'],
            },
            <String, Object>{
              'qid': 'q1',
              'question': 'Which courses?',
              'choices': <String>['Starter', 'Main'],
              'multi_select': true,
            },
          ],
        }),
      );
      await pumpEventQueue();

      final request = requests().single;
      expect(request.kind, UiRequestKind.hermesClarify);
      final questions = (request.detail['questions'] as List).cast<Map>();
      expect(questions.map((q) => q['id']), <String>['q0', 'q1']);
      final first = (questions.first['choices'] as List).cast<Map>().first;
      expect(first['label'], 'Mediterranean');
      expect(first['value'], 'Mediterranean');
      expect(first['recommended'], isTrue);
      expect(questions.last['multiSelect'], isTrue);
    });

    test(
      'a question replayed under a new runtime keeps its card, answered anew',
      () async {
        // Reading a chat resumes its session, which replays the questions it
        // still waits on under the resumed runtime: the same question, new
        // ids. The card the user may be typing into stays.
        for (final kind in <String>['secret', 'sudo', 'clarification']) {
          seen.clear();
          final first = answer(<String, dynamic>{
            'kind': kind,
            'prompt': 'Enter your Demo Weather API key',
            'requestId': 'srq-$kind',
          });
          cards.project('local:hermes_session-1', container, 'c1', first);
          await pumpEventQueue();
          final request = requests().single;

          final replayed = first.copyWith(
            metadata: <String, dynamic>{
              ...first.metadata!,
              kHermesDecisionMeta: <String, dynamic>{
                ...(first.metadata![kHermesDecisionMeta] as Map)
                    .cast<String, dynamic>(),
                'requestId': 'srq-$kind-replayed',
                'runtimeId': 'runtime-2',
              },
            },
          );
          cards.project('local:hermes_session-1', container, 'c1', replayed);
          await pumpEventQueue();
          expect(settled(), isEmpty, reason: kind);
          expect(requests(), hasLength(1), reason: kind);

          // A different question is another card.
          final other = replayed.copyWith(
            metadata: <String, dynamic>{
              ...replayed.metadata!,
              kHermesDecisionMeta: <String, dynamic>{
                ...(replayed.metadata![kHermesDecisionMeta] as Map)
                    .cast<String, dynamic>(),
                'requestId': 'srq-$kind-other',
                'prompt': 'Enter your Demo Maps API key',
              },
            },
          );
          cards.project('local:hermes_session-1', container, 'c1', other);
          await pumpEventQueue();
          expect(settled(), <String>[request.requestId], reason: kind);
          expect(requests(), hasLength(2), reason: kind);
          cards.project(
            'local:hermes_session-1',
            container,
            'c1',
            other.copyWith(metadata: <String, dynamic>{}),
          );
          await pumpEventQueue();
        }
      },
    );

    // A replay stamps the question with Hermes's deadline as it stands
    // now: a later one keeps the card, under the same request, until then.
    test('a replay that gives a question longer keeps its card until then; '
        'one that does not keeps the first deadline', () {
      fakeAsync((async) {
        final start = clock.now().toUtc();
        ChatMessage asked(String requestId, Duration left) =>
            answer(<String, dynamic>{
              'kind': 'secret',
              'prompt': 'Enter your Demo Weather API key',
              'requestId': requestId,
              'runtimeId': 'runtime-$requestId',
              'expiresAt': clock.now().toUtc().add(left).toIso8601String(),
            });
        cards.project(
          'local:hermes_session-1',
          container,
          'c1',
          asked('srq-1', const Duration(minutes: 1)),
        );
        async.flushMicrotasks();
        final request = requests().single;

        cards.project(
          'local:hermes_session-1',
          container,
          'c1',
          asked('srq-2', const Duration(minutes: 10)),
        );
        async.elapse(const Duration(minutes: 2));
        expect(settled(), isEmpty);
        expect(broker.pending.map((r) => r.requestId), <String>[
          request.requestId,
        ]);

        // Asked again with less time than it has: nothing changes.
        cards.project(
          'local:hermes_session-1',
          container,
          'c1',
          asked('srq-3', const Duration(minutes: 1)),
        );
        async.elapse(const Duration(minutes: 7));
        expect(settled(), isEmpty);
        async.elapse(
          start
              .add(const Duration(minutes: 10, seconds: 1))
              .difference(clock.now().toUtc()),
        );
        expect(settled(), <String>[request.requestId]);
        expect(requests(), hasLength(1));
      });
    });

    // Hermes keeps a form's request while another surface locks its
    // questions, or replays it under new ids with the locks it has now.
    for (final (name, requestId, runtimeId) in [
      ('the same ids', 'srq-1', 'runtime-1'),
      ('new ids', 'srq-2', 'runtime-2'),
    ]) {
      test('a question locked elsewhere under $name is put again as the same '
          'request, read only, until its first deadline', () {
        fakeAsync((async) {
          final start = clock.now().toUtc();
          ChatMessage form({required bool locked, String id = 'srq-1'}) =>
              answer(<String, dynamic>{
                'kind': 'clarification',
                'requestId': id,
                'runtimeId': id == 'srq-1' ? 'runtime-1' : runtimeId,
                'expiresAt': start
                    .add(const Duration(minutes: 5))
                    .toIso8601String(),
                'questions': <Object>[
                  <String, Object>{
                    'qid': 'q1',
                    'question': 'Which pots?',
                    'choices': <String>['Clay', 'Plastic'],
                    if (locked) 'locked': true,
                    if (locked) 'answer': 'Clay',
                  },
                  <String, Object>{'qid': 'q2', 'question': 'Which paint?'},
                ],
              });
          cards.project(
            'local:hermes_session-1',
            container,
            'c1',
            form(locked: false),
          );
          async.flushMicrotasks();
          final first = requests().single;

          final lockedForm = form(locked: true, id: requestId);
          cards.project('local:hermes_session-1', container, 'c1', lockedForm);
          // Shown again as it stands: nothing new to say.
          cards.project('local:hermes_session-1', container, 'c1', lockedForm);
          async.flushMicrotasks();

          expect(settled(), isEmpty);
          expect(requests().map((r) => r.requestId), <String>[
            first.requestId,
            first.requestId,
          ]);
          Map<dynamic, dynamic> q1(UiRequest request) =>
              ((request.detail['questions'] as List).first as Map);
          expect(q1(requests().last)['locked'], isTrue);
          expect(q1(requests().last)['lockedAnswer'], 'Clay');
          // A window that subscribes now is sent it with the lock.
          expect(q1(broker.pending.single)['locked'], isTrue);

          async.elapse(
            start
                .add(const Duration(minutes: 5, seconds: 1))
                .difference(clock.now().toUtc()),
          );
          expect(settled(), <String>[first.requestId]);
        });
      });
    }

    test('a card that is asked again while its answer waits for the reply can be '
        'answered', () async {
      final runs = _Runs();
      final chat = ProviderContainer(
        overrides: [
          hermesApiServiceProvider.overrideWithValue(runs),
          activeConversationProvider.overrideWith(
            () => _Chat(
              Conversation(
                id: 'c1',
                title: 'Garden shed',
                createdAt: DateTime.utc(2026, 11, 11),
                updatedAt: DateTime.utc(2026, 11, 11),
              ),
            ),
          ),
        ],
      );
      addTearDown(chat.dispose);
      void ask(String requestId) => cards.project(
        'local:hermes_session-1',
        chat,
        'c1',
        answer(<String, dynamic>{
          'kind': 'clarification',
          'requestId': requestId,
          'executionGeneration': 1,
          'questions': <Object>[
            <String, Object>{'qid': 'q1', 'question': 'Which paint?'},
          ],
        }),
      );
      ask('srq-1');
      await pumpEventQueue();
      final card = HermesDecisionAnswer(
        requestId: requests().single.requestId,
        answers: const [HermesClarifyAnswer(questionId: 'q1', answer: 'White')],
      );
      runs.asItAnswers = () => ask('srq-2');

      final first = await cards.answer(card);
      expect(runs.answered, <String>['srq-1']);
      expect(first.status, HermesDecisionStatus.failed);
      expect(settled(), isEmpty);

      runs.asItAnswers = null;
      final second = await cards.answer(card);
      expect(runs.answered, <String>['srq-1', 'srq-2']);
      expect(second.status, HermesDecisionStatus.answered);
      expect(settled(), <String>[card.requestId]);
    });

    test('a question answered elsewhere settles its card', () async {
      final waiting = answer(<String, dynamic>{'kind': 'sudo'});
      cards.project('local:hermes_session-1', container, 'c1', waiting);
      await pumpEventQueue();
      final request = requests().single;
      expect(request.kind, UiRequestKind.hermesSudo);

      final resolved = waiting.copyWith(
        metadata: <String, dynamic>{
          ...waiting.metadata!,
          kHermesDecisionMeta: <String, dynamic>{
            ...(waiting.metadata![kHermesDecisionMeta] as Map)
                .cast<String, dynamic>(),
            'state': 'resolved',
          },
        },
      );
      cards.project('local:hermes_session-1', container, 'c1', resolved);
      await pumpEventQueue();

      expect(settled(), <String>[request.requestId]);
      expect(held, isEmpty);
      // An answer arriving after it went away is told so.
      final late = await cards.answer(
        HermesDecisionAnswer(requestId: request.requestId, value: 'x'),
      );
      expect(late.status, HermesDecisionStatus.settled);
    });

    // A password typed for one gateway never goes to another: once the
    // connection changed, the card closes and nothing is sent.
    test(
      'a password asked by one connection is not sent to the next',
      () async {
        final connects = <String>[];
        HermesDesktopApiService gateway(String host) {
          final service = HermesDesktopApiService(
            config: HermesConfig(
              enabled: true,
              baseUrl: 'https://$host',
              mode: HermesBackendMode.desktopGateway,
              desktopAuthKind: HermesDesktopAuthKind.legacyToken,
              desktopCredentials: HermesDesktopCredentials(
                legacyToken: 'token',
              ),
            ),
            rpc: HermesDesktopRpcClient(
              channelFactory: (uri, _, {httpClient}) {
                connects.add(uri.host);
                throw StateError('No gateway in this test.');
              },
            ),
          );
          addTearDown(service.close);
          return service;
        }

        HermesBackendService current = gateway('hermes-a.example');
        final chat = ProviderContainer(
          overrides: [
            hermesApiServiceProvider.overrideWith((ref) => current),
            activeConversationProvider.overrideWith(
              () => _Chat(
                Conversation(
                  id: 'c1',
                  title: 'Garden shed',
                  createdAt: DateTime.utc(2026, 11, 11),
                  updatedAt: DateTime.utc(2026, 11, 11),
                  metadata: const <String, dynamic>{
                    'hermesSessionId': 'session-1',
                  },
                ),
              ),
            ),
          ],
        );
        addTearDown(chat.dispose);
        chat.read(hermesApiServiceProvider);
        cards.project(
          'local:hermes_session-1',
          chat,
          'c1',
          answer(<String, dynamic>{'kind': 'sudo'}),
        );
        await pumpEventQueue();
        final request = requests().single;

        current = gateway('hermes-b.example');
        chat.invalidate(hermesApiServiceProvider);
        final result = await cards.answer(
          HermesDecisionAnswer(requestId: request.requestId, value: 'hunter2'),
        );

        expect(connects, isNot(contains('hermes-b.example')));
        expect(result.status, HermesDecisionStatus.settled);
        expect(settled(), <String>[request.requestId]);
      },
    );

    test('an answer refused for a server set to Always says so, while one '
        'that fails otherwise is a failed answer', () async {
      final router = TailscaleRouter.instance
        ..updateState(
          config: const TailscaleConfig(enabled: true),
          status: const TailscaleStatus(
            state: TailscaleConnectionState.needsLogin,
          ),
        );
      addTearDown(router.reset);
      var always = true;
      final dio = Dio()
        // Each request asks the router for its route, as dart:io does.
        ..httpClientAdapter = _Refusing((uri) {
          router.setServerOverrides([
            (
              url: 'https://hermes-a.example',
              routing: always
                  ? ServerTailscaleRouting.always
                  : ServerTailscaleRouting.auto,
            ),
          ]);
          router.findProxyForUri(uri);
        });
      final service = HermesApiService(
        config: HermesConfig(
          enabled: true,
          baseUrl: 'https://hermes-a.example',
          apiKey: 'key',
          mode: HermesBackendMode.responsesApi,
        ),
        dio: dio,
      );
      final chat = ProviderContainer(
        overrides: [
          hermesApiServiceProvider.overrideWith((ref) => service),
          activeConversationProvider.overrideWith(
            () => _Chat(
              Conversation(
                id: 'c1',
                title: 'Garden shed',
                createdAt: DateTime.utc(2026, 11, 11),
                updatedAt: DateTime.utc(2026, 11, 11),
                metadata: const <String, dynamic>{
                  'hermesSessionId': 'session-1',
                },
              ),
            ),
          ),
        ],
      );
      addTearDown(chat.dispose);
      chat.read(hermesApiServiceProvider);
      cards.project(
        'local:hermes_session-1',
        chat,
        'c1',
        answer(<String, dynamic>{
          'kind': 'clarify',
          'question': 'Which bed gets the tomatoes?',
          'executionGeneration': 1,
        }),
      );
      await pumpEventQueue();
      final sent = HermesDecisionAnswer(
        requestId: requests().single.requestId,
        value: 'The east bed',
      );

      await expectLater(
        withTailscaleRefusals(() => cards.answer(sent)),
        throwsA(
          isA<RpcError>()
              .having(
                (e) => e.code,
                'code',
                ConduitErrorCodes.tailscaleNotConnected,
              )
              .having((e) => e.args['routing'], 'routing', 'always'),
        ),
      );
      always = false;
      final failed = await withTailscaleRefusals(() => cards.answer(sent));
      expect(failed.status, HermesDecisionStatus.failed);
    });

    // A replay keeps a card only for the connection that asked: asked again
    // by the next one, the card closes, a new one asks, and nothing typed
    // for the first goes to the next.
    test('a question replayed by the next connection is a new card', () async {
      final connects = <String>[];
      HermesDesktopApiService gateway(String host) {
        final service = HermesDesktopApiService(
          config: HermesConfig(
            enabled: true,
            baseUrl: 'https://$host',
            mode: HermesBackendMode.desktopGateway,
            desktopAuthKind: HermesDesktopAuthKind.legacyToken,
            desktopCredentials: HermesDesktopCredentials(legacyToken: 'token'),
          ),
          rpc: HermesDesktopRpcClient(
            channelFactory: (uri, _, {httpClient}) {
              connects.add(uri.host);
              throw StateError('No gateway in this test.');
            },
          ),
        );
        addTearDown(service.close);
        return service;
      }

      HermesBackendService current = gateway('hermes-a.example');
      final chat = ProviderContainer(
        overrides: [
          hermesApiServiceProvider.overrideWith((ref) => current),
          activeConversationProvider.overrideWith(
            () => _Chat(
              Conversation(
                id: 'c1',
                title: 'Garden shed',
                createdAt: DateTime.utc(2026, 11, 11),
                updatedAt: DateTime.utc(2026, 11, 11),
                metadata: const <String, dynamic>{
                  'hermesSessionId': 'session-1',
                },
              ),
            ),
          ),
        ],
      );
      addTearDown(chat.dispose);
      chat.read(hermesApiServiceProvider);
      final first = answer(<String, dynamic>{'kind': 'sudo'});
      cards.project('local:hermes_session-1', chat, 'c1', first);
      await pumpEventQueue();
      final request = requests().single;

      current = gateway('hermes-b.example');
      chat.invalidate(hermesApiServiceProvider);
      cards.project(
        'local:hermes_session-1',
        chat,
        'c1',
        first.copyWith(
          metadata: <String, dynamic>{
            ...first.metadata!,
            kHermesDecisionMeta: <String, dynamic>{
              ...(first.metadata![kHermesDecisionMeta] as Map)
                  .cast<String, dynamic>(),
              'requestId': 'srq-1-replayed',
              'runtimeId': 'runtime-2',
            },
          },
        ),
      );
      await pumpEventQueue();
      expect(settled(), <String>[request.requestId]);
      expect(requests(), hasLength(2));

      final result = await cards.answer(
        HermesDecisionAnswer(requestId: request.requestId, value: 'hunter2'),
      );
      expect(result.status, HermesDecisionStatus.settled);
      expect(connects, isNot(contains('hermes-b.example')));
    });

    test('an MCP set-up asks as a Hermes decision', () async {
      cards.project(
        'local:hermes_session-1',
        container,
        'c1',
        answer(<String, dynamic>{
          'kind': 'mcpSetup',
          'mcpServer': 'demo_shop',
          'mcpAction': 'Install',
        }),
      );
      await pumpEventQueue();
      final request = requests().single;
      expect(request.kind, UiRequestKind.hermesDecision);
      expect(request.messageCode, 'hermes.mcpSetup');
      expect(request.messageArgs['server'], 'demo_shop');
    });

    test('nothing is asked once the question has expired', () async {
      cards.project(
        'local:hermes_session-1',
        container,
        'c1',
        answer(<String, dynamic>{
          'kind': 'sudo',
          'expiresAt': DateTime.utc(2020).toIso8601String(),
        }),
      );
      await pumpEventQueue();
      expect(requests(), isEmpty);
    });

    test('a watch needs a chat it is told to watch', () async {
      expect(
        () => cards.steer(
          const HermesSteerSubagent(
            chatId: 'local:hermes_session-1',
            subagentId: 'sa-1',
            text: 'Only the north pier',
          ),
        ),
        throwsA(isA<RpcError>()),
      );
    });
  });

  group('blocks', () {
    test('a classified Hermes failure carries its card', () {
      final surface = HermesErrorSurface(
        layer: HermesErrorLayer.provider,
        code: 'rate_limit',
        retryable: true,
        providerLabel: 'Custom',
        model: 'demo-model',
        resetsAt: DateTime.utc(2030),
      );
      final dto = hermesErrorDto(surface, now: DateTime.utc(2029));
      expect(dto.kind, 'rateLimit');
      expect(dto.blocking, isFalse);
      expect(dto.provider, 'Custom');
      expect(dto.resetsAtMs, DateTime.utc(2030).millisecondsSinceEpoch);
      expect(dto.actions.first, 'retry');

      final overflow = hermesErrorDto(
        const HermesErrorSurface(
          layer: HermesErrorLayer.provider,
          code: 'context_overflow',
        ),
      );
      expect(overflow.kind, 'contextOverflow');
      expect(overflow.blocking, isTrue);
      expect(overflow.actions, <String>['compact', 'newChat']);

      final signedOut = hermesErrorDto(
        hermesApiErrorSurface(HermesGatewaySignInRequired())!,
      );
      expect(signedOut.kind, 'gatewaySignIn');
      expect(signedOut.actions, <String>['signInToGateway']);
    });

    test("an answer's edits come as changed files", () {
      final message = ChatMessage(
        id: 'a1',
        role: 'assistant',
        content: 'Done.',
        timestamp: DateTime.utc(2026, 11, 11),
        statusHistory: <ChatStatusUpdate>[
          ChatStatusUpdate(
            action: 'tool',
            done: true,
            items: <ChatStatusItem>[
              hermesInlineDiffItem(
                'a/demo/notes.md → b/demo/notes.md\n'
                '@@ -1,2 +1,2 @@\n'
                ' Line one\n'
                '-Line two\n'
                '+Line two, edited\n',
              ),
            ],
          ),
        ],
      );
      final blocks = MessageBlocks().forMessage(message);
      final changed = blocks.singleWhere(
        (b) => b.kind == MessageBlockKind.changedFiles,
      );
      final file = changed.changedFiles!.single;
      expect(file.path, 'demo/notes.md');
      expect((file.added, file.removed), (1, 1));
      expect(file.lines.map((l) => l.kind), contains(DiffLineKind.hunk));
    });
  });
}

final class _Chat extends ActiveConversationNotifier {
  _Chat(this.conversation);

  final Conversation conversation;

  @override
  Conversation? build() => markNativeHermesConversation(conversation);
}

/// Takes every answer to a run's question.
final class _Runs extends HermesApiService {
  _Runs()
    : super(
        config: const HermesConfig(
          enabled: true,
          baseUrl: 'https://hermes.example',
          apiKey: 'key',
        ),
      );

  final answered = <String>[];
  void Function()? asItAnswers;

  @override
  Future<void> answerClarify(
    String runId, {
    required String promptId,
    required int executionGeneration,
    required String answer,
  }) async {
    answered.add(promptId);
    asItAnswers?.call();
  }
}

/// Asks [route] for each request's route, then fails it: the server is down.
final class _Refusing implements HttpClientAdapter {
  _Refusing(this.route);

  final void Function(Uri uri) route;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    route(options.uri);
    throw StateError('the server is down');
  }

  @override
  void close({bool force = false}) {}
}
