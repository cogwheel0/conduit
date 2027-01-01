import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show
        HermesDecisionAnswerOutcome,
        ChatMessagesNotifier,
        answerHermesDecision,
        chatMessagesProvider,
        pendingHermesDecisionOf;
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/providers/hermes_sessions_on_screen.dart'
    show hermesConnectionIdentityInUseProvider;
import 'package:conduit_core/features/hermes/services/hermes_api_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_local_document_trust_store.dart'
    show kHermesConnectionIdentityMetadataKey;
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:dio/dio.dart';
import 'package:riverpod/riverpod.dart';
import 'package:conduit_core/features/hermes/models/hermes_run_event.dart';
import 'package:conduit_core/features/hermes/services/hermes_decision_projection.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_transport.dart';
import 'package:conduit_core/features/hermes/services/hermes_pending_decision_store.dart';
import 'package:conduit_core/features/hermes/services/hermes_run_transport.dart'
    show applyHermesRunEventForTest, kHermesDecisionMeta, kHermesTransport;
import 'package:conduit_core/models/chat_message.dart';
import 'package:test/test.dart';

void main() {
  // Hermes 1.0.1 asks to disable or remove a server through the same
  // connection card as a set-up; read as one, approving it removed the
  // server.
  test('a connection target whose action Conduit does not name can only be '
      'declined', () {
    for (final (action, approvable) in [
      ('remove', false),
      ('disable', false),
      ('connect', true),
      ('install', true),
    ]) {
      final card = hermesDesktopConnectionTargetEvent(
        operationId: 'op-1',
        sessionId: 'runtime-1',
        targets: [
          {'name': 'docs', 'kind': 'mcp', 'action': action, 'state': 'pending'},
        ],
      )!;
      check(card.payload['action']).equals(action);
      final message = applyHermesRunEventForTest(
        ChatMessage(
          id: 'assistant-1',
          role: 'assistant',
          content: '',
          timestamp: DateTime.utc(2030),
          metadata: const {
            'transport': kHermesTransport,
            'hermesSessionId': 'stored-1',
          },
        ),
        HermesDecisionRequested(
          kind: HermesDecisionKind.mcpSetup,
          requestId: 'op-1/docs',
          raw: card.payload,
        ),
        runId: 'runtime-1',
      );
      check(
        because: action,
        pendingHermesDecisionOf(message)!.canApprove,
      ).equals(approvable);
    }
  });

  // A window or page that still offers Set Up for such an action: the
  // core's answer refuses it before anything reaches Hermes.
  test('an approve for an action no card names is refused, and nothing is '
      'sent', () async {
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    addTearDown(PreferencesStore.debugReset);
    final reached = <String>[];
    final service = HermesDesktopApiService(
      config: HermesConfig(
        enabled: true,
        baseUrl: 'https://hermes.example',
        mode: HermesBackendMode.desktopGateway,
        desktopCredentials: HermesDesktopCredentials(legacyToken: 'token'),
      ),
      dio: Dio()..httpClientAdapter = _Unreachable(reached),
      rpc: HermesDesktopRpcClient(
        channelFactory: (uri, _, {httpClient}) {
          reached.add('socket');
          throw StateError('No gateway in this test.');
        },
      ),
    );
    addTearDown(service.close);
    final now = DateTime.now().toUtc();
    final chat = Conversation(
      id: 'local:hermes_stored-1',
      title: 'Demo',
      createdAt: now,
      updatedAt: now,
      metadata: const {'backend': 'hermes', 'hermesSessionId': 'stored-1'},
    );
    final container = ProviderContainer(
      overrides: [
        hermesApiServiceProvider.overrideWithValue(service),
        hermesConfigProvider.overrideWith(_DesktopConfig.new),
        activeConversationProvider.overrideWith(() => _Chat(chat)),
      ],
    );
    addTearDown(container.dispose);
    final card = hermesDesktopConnectionTargetEvent(
      operationId: 'op-1',
      sessionId: 'runtime-1',
      targets: [
        {'name': 'docs', 'kind': 'mcp', 'action': 'remove', 'state': 'pending'},
      ],
    )!;
    final decision = pendingHermesDecisionOf(
      applyHermesRunEventForTest(
        ChatMessage(
          id: 'assistant-1',
          role: 'assistant',
          content: '',
          timestamp: now,
          metadata: const {
            'transport': kHermesTransport,
            'hermesSessionId': 'stored-1',
          },
        ),
        HermesDecisionRequested(
          kind: HermesDecisionKind.mcpSetup,
          requestId: 'op-1/docs',
          raw: card.payload,
        ),
        runId: 'runtime-1',
      ),
    )!;

    final outcome = await answerHermesDecision(
      container,
      decision,
      ownerConversationId: chat.id,
      value: 'approve',
    );

    check(outcome).equals(HermesDecisionAnswerOutcome.failed);
    check(reached).isEmpty();
  });

  // The runs API takes an answer by the run's id alone.
  for (final (asked, answers) in [
    ('the one in use', 1),
    ('the one in use, and its chat is left meanwhile', 1),
    ('another', 0),
  ]) {
    test(
      'a run\'s question goes only to the connection that asked: $asked',
      () async {
        PreferencesStore.debugOverride(InMemoryKeyValueStore());
        addTearDown(PreferencesStore.debugReset);
        final service = _Runs();
        final now = DateTime.now().toUtc();
        final chat = Conversation(
          id: 'chat-1',
          title: 'Demo',
          createdAt: now,
          updatedAt: now,
        );
        late ChatMessage message;
        final container = ProviderContainer(
          overrides: [
            hermesApiServiceProvider.overrideWithValue(service),
            hermesConfigProvider.overrideWith(_DesktopConfig.new),
            activeConversationProvider.overrideWith(() => _Chat(chat)),
            chatMessagesProvider.overrideWith(() => _Shown(() => [message])),
          ],
        );
        addTearDown(container.dispose);
        message = ChatMessage(
          id: 'assistant-1',
          role: 'assistant',
          content: '',
          timestamp: now,
          metadata: {
            'transport': kHermesTransport,
            'hermesSessionId': 'stored-1',
            kHermesConnectionIdentityMetadataKey: asked == 'another'
                ? 'another'
                : container.read(hermesConnectionIdentityInUseProvider),
            kHermesDecisionMeta: {
              'state': 'pending',
              'kind': 'clarification',
              'requestId': 'clarify-1',
              'runtimeId': 'run-1',
              'executionGeneration': 1,
              'questions': [
                {'qid': 'q1', 'question': 'Which paint?'},
              ],
              'expiresAt': now.add(const Duration(hours: 1)).toIso8601String(),
            },
          },
        );

        if (asked.endsWith('meanwhile')) {
          service.asItAnswers = () =>
              container.read(activeConversationProvider.notifier).set(null);
        }
        final outcome = await answerHermesDecision(
          container,
          pendingHermesDecisionOf(message)!,
          ownerConversationId: chat.id,
          answers: const {'q1': 'White'},
        );

        check(service.answered).equals(answers);
        check(outcome).equals(
          answers == 1
              ? HermesDecisionAnswerOutcome.answered
              : HermesDecisionAnswerOutcome.settled,
        );
      },
    );
  }

  test('keeps restored decision message IDs stable', () {
    final pending = <HermesPendingDesktopDecision>[
      HermesPendingDesktopDecision(
        origin: 'https://hermes.example',
        storedSessionId: 'stored-1',
        runtimeId: 'runtime-1',
        requestId: 'request-1',
        kind: HermesPendingDesktopDecisionKind.clarification,
        expiresAt: DateTime.utc(2030),
      ),
    ];

    final first = hermesPendingDesktopDecisionMessages(
      pending,
      modelId: 'hermes',
    ).single;
    final second = hermesPendingDesktopDecisionMessages(
      pending,
      modelId: 'hermes',
    ).single;

    check(second.id).equals(first.id);
    check(second.timestamp).equals(first.timestamp);
  });

  test('keeps variable-length decision identity components distinct', () {
    final expiresAt = DateTime.utc(2030);
    final messages = hermesPendingDesktopDecisionMessages([
      HermesPendingDesktopDecision(
        origin: 'https://hermes.example',
        storedSessionId: 'a-b',
        runtimeId: 'runtime',
        requestId: 'c',
        kind: HermesPendingDesktopDecisionKind.clarification,
        expiresAt: expiresAt,
      ),
      HermesPendingDesktopDecision(
        origin: 'https://hermes.example',
        storedSessionId: 'a',
        runtimeId: 'runtime',
        requestId: 'b-c',
        kind: HermesPendingDesktopDecisionKind.clarification,
        expiresAt: expiresAt,
      ),
    ], modelId: 'hermes');

    check(messages.map((message) => message.id).toSet()).length.equals(2);
  });

  test('scopes restored decision IDs to the gateway origin', () {
    final expiresAt = DateTime.utc(2030);
    final messages = hermesPendingDesktopDecisionMessages([
      for (final origin in [
        'https://one.hermes.example',
        'https://two.hermes.example',
      ])
        HermesPendingDesktopDecision(
          origin: origin,
          storedSessionId: 'stored',
          runtimeId: 'runtime',
          requestId: 'request',
          kind: HermesPendingDesktopDecisionKind.clarification,
          expiresAt: expiresAt,
        ),
    ], modelId: 'hermes');

    check(messages.map((message) => message.id).toSet()).length.equals(2);
  });
}

final class _Runs extends HermesApiService {
  _Runs()
    : super(
        config: const HermesConfig(
          enabled: true,
          baseUrl: 'https://hermes.example',
          apiKey: 'test-key',
        ),
      );

  int answered = 0;
  void Function()? asItAnswers;

  @override
  Future<void> answerClarify(
    String runId, {
    required String promptId,
    required int executionGeneration,
    required String answer,
  }) async {
    answered++;
    asItAnswers?.call();
  }
}

final class _Shown extends ChatMessagesNotifier {
  _Shown(this._messages);
  final List<ChatMessage> Function() _messages;

  @override
  List<ChatMessage> build() => _messages();
}

final class _DesktopConfig extends HermesConfigController {
  @override
  HermesConfig build() => const HermesConfig(
    enabled: true,
    baseUrl: 'https://hermes.example',
    mode: HermesBackendMode.desktopGateway,
  );
}

final class _Chat extends ActiveConversationNotifier {
  _Chat(this.conversation);

  final Conversation conversation;

  @override
  Conversation? build() => conversation;
}

/// Records every request; none is answered.
final class _Unreachable implements HttpClientAdapter {
  _Unreachable(this.reached);

  final List<String> reached;

  @override
  void close({bool force = false}) {}

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) {
    reached.add('${options.method} ${options.uri.path}');
    throw StateError('No dashboard in this test.');
  }
}
