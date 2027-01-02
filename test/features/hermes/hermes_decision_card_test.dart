import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:clock/clock.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_run_event.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_transport.dart';
import 'package:conduit_core/features/hermes/services/hermes_run_transport.dart';
import 'package:conduit_core/features/hermes/services/hermes_session_provenance.dart'
    show markNativeHermesConversation;
import 'package:conduit/features/hermes/widgets/hermes_decision_card.dart';
import 'package:conduit/features/hermes/widgets/hermes_message_interactions.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:conduit/shared/widgets/conduit_components.dart';
import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:dio/dio.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

class _DecisionConversation extends ActiveConversationNotifier {
  @override
  Conversation? build() => markNativeHermesConversation(Conversation(
    id: 'conversation',
    title: 'Conversation',
    createdAt: DateTime(2026),
    updatedAt: DateTime(2026),
    metadata: const {'hermesSessionId': 'session'},
  ));
}

class _DecisionMessages extends ChatMessagesNotifier {
  _DecisionMessages(this.messages);

  final List<ChatMessage> messages;

  @override
  List<ChatMessage> build() => messages;
}

final class _MockWebSocketChannel extends Mock implements WebSocketChannel {}

final class _MockWebSocketSink extends Mock implements WebSocketSink {}

final class _StatusAdapter implements HttpClientAdapter {
  @override
  void close({bool force = false}) {}

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async => ResponseBody.fromString(
    jsonEncode({'auth_required': false, 'gateway_running': true}),
    200,
    headers: {
      Headers.contentTypeHeader: [Headers.jsonContentType],
    },
  );
}

/// A Desktop Gateway that notes each answer, and refuses those while
/// [refuses].
final class _Gateway {
  _Gateway() {
    when(() => _channel.ready).thenAnswer((_) async {});
    when(() => _channel.stream).thenAnswer((_) {
      scheduleMicrotask(
        () => _send({
          'method': 'event',
          'params': {'type': 'gateway.ready', 'payload': <String, Object?>{}},
        }),
      );
      return _incoming.stream;
    });
    when(() => _channel.sink).thenReturn(_sink);
    when(() => _sink.close()).thenAnswer((_) async {});
    when(() => _sink.add(any())).thenAnswer((invocation) {
      final frame =
          jsonDecode(invocation.positionalArguments.single as String) as Map;
      final id = frame['id'];
      if (id == null) return;
      if (frame['method'] == 'request.answer') {
        answers.add((frame['params'] as Map)['result']);
        if (refuses) {
          scheduleMicrotask(
            () => _send({
              'id': id,
              'error': {'code': -32000, 'message': 'synthetic refusal'},
            }),
          );
          return;
        }
      }
      scheduleMicrotask(
        () => _send({
          'id': id,
          'result': frame['method'] == 'session.resume'
              ? {
                  'session_id': 'runtime',
                  'stored_session_id': 'session',
                  'running': true,
                }
              : {'status': 'ok'},
        }),
      );
    });
  }

  final _channel = _MockWebSocketChannel();
  final _sink = _MockWebSocketSink();
  final _incoming = StreamController<dynamic>.broadcast();
  final answers = <Object?>[];
  bool refuses = false;

  void _send(Map<String, Object?> frame) =>
      _incoming.add(jsonEncode({'jsonrpc': '2.0', ...frame}));

  late final service = HermesDesktopApiService(
    config: HermesConfig(
      enabled: true,
      baseUrl: 'https://hermes.example',
      mode: HermesBackendMode.desktopGateway,
      desktopCredentials: HermesDesktopCredentials(legacyToken: 'token'),
    ),
    dio: Dio()..httpClientAdapter = _StatusAdapter(),
    rpc: HermesDesktopRpcClient(
      channelFactory: (_, _, {httpClient}) => _channel,
    ),
  );
}

void main() {
  test('selects the newest unresolved Hermes composer prompt', () {
    final approval = ChatMessage(
      id: 'approval',
      role: 'assistant',
      content: '',
      timestamp: DateTime(2026),
      metadata: const {
        'transport': kHermesTransport,
        kHermesApprovalMeta: {
          'state': 'resolving',
          'runId': 'run',
          'approvalId': 'approval',
        },
      },
    );
    final decision = ChatMessage(
      id: 'decision',
      role: 'assistant',
      content: '',
      timestamp: DateTime(2026),
      metadata: {
        'transport': kHermesTransport,
        kHermesDecisionMeta: {
          'state': 'pending',
          'requestId': 'request',
          'runtimeId': 'runtime',
          'storedSessionId': 'session',
          'expiresAt': DateTime.now()
              .add(const Duration(hours: 1))
              .toUtc()
              .toIso8601String(),
        },
      },
    );

    expect(
      findPendingHermesComposerPrompt([approval, decision]),
      same(decision),
    );
  });

  test('skips incomplete and archived newer Hermes prompts', () {
    final older = ChatMessage(
      id: 'older',
      role: 'assistant',
      content: '',
      timestamp: DateTime(2026),
      metadata: const {
        'transport': kHermesTransport,
        kHermesApprovalMeta: {
          'state': 'pending',
          'runId': 'run',
          'approvalId': 'approval',
        },
      },
    );
    final incomplete = ChatMessage(
      id: 'incomplete',
      role: 'assistant',
      content: '',
      timestamp: DateTime(2026),
      metadata: const {
        'transport': kHermesTransport,
        kHermesApprovalMeta: {'state': 'pending'},
      },
    );
    final archived = ChatMessage(
      id: 'archived',
      role: 'assistant',
      content: '',
      timestamp: DateTime(2026),
      metadata: const {
        'transport': kHermesTransport,
        'archivedVariant': true,
        kHermesApprovalMeta: {
          'state': 'pending',
          'runId': 'archived-run',
          'approvalId': 'archived-approval',
        },
      },
    );

    expect(
      findPendingHermesComposerPrompt([older, incomplete, archived]),
      same(older),
    );
  });

  test('ignores resolved and expired Hermes prompts', () {
    ChatMessage message(String id, Map<String, dynamic> metadata) =>
        ChatMessage(
          id: id,
          role: 'assistant',
          content: '',
          timestamp: DateTime(2026),
          metadata: {'transport': kHermesTransport, ...metadata},
        );

    ChatMessage approval(String state) => message('approval', {
      kHermesApprovalMeta: {
        'state': state,
        'runId': 'run',
        'approvalId': 'approval',
      },
    });
    ChatMessage decision(Duration expiresIn) => message('decision', {
      kHermesDecisionMeta: {
        'state': 'pending',
        'requestId': 'request',
        'runtimeId': 'runtime',
        'storedSessionId': 'session',
        'expiresAt': clock.now().add(expiresIn).toUtc().toIso8601String(),
      },
    });

    expect(
      findPendingHermesComposerPrompt([
        approval('approved'),
        decision(const Duration(minutes: -1)),
      ]),
      isNull,
    );
    // Otherwise complete, so only the state and the expiry reject them.
    expect(findPendingHermesComposerPrompt([approval('pending')]), isNotNull);
    expect(
      findPendingHermesComposerPrompt([decision(const Duration(minutes: 1))]),
      isNotNull,
    );
  });

  testWidgets('an unrenderable approval cannot hide a pending decision', (
    tester,
  ) async {
    final message = ChatMessage(
      id: 'decision',
      role: 'assistant',
      content: '',
      timestamp: DateTime(2026),
      metadata: {
        'transport': kHermesTransport,
        kHermesApprovalMeta: const {
          'state': 'pending',
          'runId': 'missing-run',
          'approvalId': 'approval',
        },
        kHermesDecisionMeta: {
          'state': 'pending',
          'kind': HermesDecisionKind.clarification.name,
          'requestId': 'request',
          'runtimeId': 'runtime',
          'storedSessionId': 'session',
          'expiresAt': DateTime.now()
              .add(const Duration(hours: 1))
              .toUtc()
              .toIso8601String(),
        },
      },
    );

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          activeConversationProvider.overrideWith(_DecisionConversation.new),
        ],
        child: CupertinoApp(
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Theme(
            data: AppTheme.light(TweakcnThemes.t3Chat),
            child: HermesComposerPromptOverlay(message: message),
          ),
        ),
      ),
    );

    expect(find.text('Hermes Needs Clarification'), findsOneWidget);
    expect(find.text('Approve'), findsNothing);
  });

  testWidgets('an empty-id decision cannot hide an older valid prompt', (
    tester,
  ) async {
    ChatMessage decisionMessage({
      required String id,
      required String prompt,
      required String requestId,
      required String runtimeId,
      required String storedSessionId,
    }) => ChatMessage(
      id: id,
      role: 'assistant',
      content: '',
      timestamp: DateTime(2026),
      metadata: {
        'transport': kHermesTransport,
        kHermesDecisionMeta: {
          'state': 'pending',
          'kind': HermesDecisionKind.clarification.name,
          'prompt': prompt,
          'requestId': requestId,
          'runtimeId': runtimeId,
          'storedSessionId': storedSessionId,
          'expiresAt': DateTime.now()
              .add(const Duration(hours: 1))
              .toUtc()
              .toIso8601String(),
        },
      },
    );
    final older = decisionMessage(
      id: 'older',
      prompt: 'Older valid prompt',
      requestId: 'request',
      runtimeId: 'runtime',
      storedSessionId: 'session',
    );
    final invalid = decisionMessage(
      id: 'invalid',
      prompt: 'Invalid newer prompt',
      requestId: '',
      runtimeId: '',
      storedSessionId: '',
    );
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          activeConversationProvider.overrideWith(_DecisionConversation.new),
          chatMessagesProvider.overrideWith(
            () => _DecisionMessages([older, invalid]),
          ),
        ],
        child: CupertinoApp(
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Theme(
            data: AppTheme.light(TweakcnThemes.t3Chat),
            child: HermesComposerPromptOverlay(message: older),
          ),
        ),
      ),
    );

    expect(find.text('Older valid prompt'), findsOneWidget);
    expect(find.text('Invalid newer prompt'), findsNothing);
  });

  testWidgets('a decision disappears when its wall-clock expiry passes', (
    tester,
  ) async {
    final message = ChatMessage(
      id: 'expiring',
      role: 'assistant',
      content: '',
      timestamp: DateTime(2026),
      metadata: {
        'transport': kHermesTransport,
        kHermesDecisionMeta: {
          'state': 'pending',
          'kind': HermesDecisionKind.clarification.name,
          'prompt': 'Short-lived prompt',
          'requestId': 'request',
          'runtimeId': 'runtime',
          'storedSessionId': 'session',
          'expiresAt': clock
              .now()
              .add(const Duration(minutes: 1))
              .toUtc()
              .toIso8601String(),
        },
      },
    );

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          activeConversationProvider.overrideWith(_DecisionConversation.new),
          chatMessagesProvider.overrideWith(() => _DecisionMessages(const [])),
        ],
        child: CupertinoApp(
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Theme(
            data: AppTheme.light(TweakcnThemes.t3Chat),
            child: HermesComposerPromptOverlay(message: message),
          ),
        ),
      ),
    );
    expect(find.text('Short-lived prompt'), findsOneWidget);

    await tester.pump(const Duration(seconds: 59));
    expect(find.text('Short-lived prompt'), findsOneWidget);

    await tester.pump(const Duration(seconds: 1));
    expect(find.text('Short-lived prompt'), findsNothing);
  });

  testWidgets('words sent by the keyboard are what the folded card shows, over '
      'a choice picked before', (tester) async {
    final sent = <String>[];
    await tester.pumpWidget(
      CupertinoApp(
        localizationsDelegates: conduitLocalizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Theme(
          data: AppTheme.light(TweakcnThemes.t3Chat),
          child: HermesDecisionCard(
            kind: HermesDecisionKind.clarification,
            choices: const ['Teal', 'Amber'],
            onSubmit: (value) async {
              sent.add(value);
              return HermesDecisionAnswerOutcome.unsure;
            },
          ),
        ),
      ),
    );
    await tester.tap(find.text('Teal'));
    await tester.enterText(find.byType(TextField), 'A light grey');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    expect(sent, ['A light grey']);
    expect(find.text('A light grey'), findsOneWidget);
    expect(find.text('Teal'), findsNothing);
  });

  testWidgets('renders its response field in a Cupertino tree', (tester) async {
    await tester.pumpWidget(
      CupertinoApp(
        localizationsDelegates: conduitLocalizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Theme(
          data: AppTheme.light(TweakcnThemes.t3Chat),
          child: HermesDecisionCard(
            kind: HermesDecisionKind.clarification,
            onSubmit: (_) async =>
                HermesDecisionAnswerOutcome.answered,
          ),
        ),
      ),
    );

    expect(find.byType(TextField), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('MCP setup uses explicit setup and decline actions, and an '
      'action the card does not name can only be declined', (tester) async {
    // A named action is set up; one the card does not name (Hermes 1.0.1's
    // remove, say) offers only Not Now.
    for (final (action, label, tap, answer) in [
      ('authorize', 'authorize github', 'Set Up', 'approve'),
      (null, 'github', 'Not Now', 'decline'),
    ]) {
      final answers = <String>[];
      await tester.pumpWidget(
        CupertinoApp(
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Theme(
            data: AppTheme.light(TweakcnThemes.t3Chat),
            child: HermesDecisionCard(
              key: ValueKey(action),
              kind: HermesDecisionKind.mcpSetup,
              mcpServer: 'github',
              mcpAction: action,
              onSubmit: (answer) async {
                answers.add(answer);
                return HermesDecisionAnswerOutcome.answered;
              },
            ),
          ),
        ),
      );

      expect(find.byType(TextField), findsNothing);
      expect(find.text(label), findsOneWidget);
      expect(
        find.text('Set Up'),
        action == null ? findsNothing : findsOneWidget,
      );
      expect(find.text('Not Now'), findsOneWidget);
      await tester.tap(find.text(tap));
      await tester.pump();
      expect(answers, [answer]);
    }
  });

  for (final kind in [HermesDecisionKind.sudo, HermesDecisionKind.secret]) {
    testWidgets('Skip on a ${kind.name} card sends an empty value once, and '
        'the card goes', (tester) async {
      PreferencesStore.debugOverride(InMemoryKeyValueStore());
      addTearDown(PreferencesStore.debugReset);
      final gateway = _Gateway()..refuses = true;
      addTearDown(gateway.service.close);
      final message = ChatMessage(
        id: 'decision',
        role: 'assistant',
        content: '',
        timestamp: DateTime(2026),
        metadata: {
          'transport': kHermesTransport,
          kHermesDecisionMeta: {
            'state': 'pending',
            'kind': kind.name,
            'requestId': 'request',
            'runtimeId': 'runtime',
            'storedSessionId': 'session',
            'expiresAt': DateTime.now()
                .add(const Duration(hours: 1))
                .toUtc()
                .toIso8601String(),
          },
        },
      );
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            activeConversationProvider.overrideWith(_DecisionConversation.new),
            chatMessagesProvider.overrideWith(
              () => _DecisionMessages([message]),
            ),
            hermesApiServiceProvider.overrideWithValue(gateway.service),
          ],
          child: CupertinoApp(
            localizationsDelegates: conduitLocalizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: Theme(
              data: AppTheme.light(TweakcnThemes.t3Chat),
              child: Consumer(
                builder: (context, ref, _) =>
                    switch (findPendingHermesComposerPrompt(
                      ref.watch(chatMessagesProvider),
                    )) {
                      final asked? => HermesComposerPromptOverlay(
                        message: asked,
                      ),
                      null => const SizedBox.shrink(),
                    },
              ),
            ),
          ),
        ),
      );
      // Nothing typed is still no answer.
      await tester.tap(find.text('Send Response'));
      await tester.pump();
      expect(gateway.answers, isEmpty);

      // Hermes can't take it now: the card stays, what was typed is gone.
      await tester.enterText(find.byType(TextField), 'typed by mistake');
      await tester.tap(find.text('Skip'));
      await tester.tap(find.text('Skip'));
      await tester.pumpAndSettle();
      expect(gateway.answers, [
        {'value': ''},
      ]);
      expect(find.text('typed by mistake'), findsNothing);
      expect(find.byType(HermesDecisionCard), findsOneWidget);

      gateway
        ..refuses = false
        ..answers.clear();
      await tester.tap(find.text('Skip'));
      await tester.pumpAndSettle();
      expect(gateway.answers, [
        {'value': ''},
      ]);
      expect(find.byType(HermesDecisionCard), findsNothing);
    });
  }

  for (final (kind, question) in [
    (HermesDecisionKind.clarification, null),
    (HermesDecisionKind.clarification, 'Which colour?'),
    (HermesDecisionKind.secret, null),
    (HermesDecisionKind.sudo, null),
  ]) {
    final kept = kind == HermesDecisionKind.clarification;
    testWidgets('what is typed in a ${kind.name}'
        "${question == null ? '' : "'s form"} is ${kept ? '' : 'not '}there "
        'again once its chat was left', (tester) async {
      PreferencesStore.debugOverride(InMemoryKeyValueStore());
      addTearDown(PreferencesStore.debugReset);
      final gateway = _Gateway()..refuses = true;
      addTearDown(gateway.service.close);
      // A session opened anew asks again under ids of its own.
      ChatMessage asks(String run) => ChatMessage(
        id: 'decision',
        role: 'assistant',
        content: '',
        timestamp: DateTime(2026),
        metadata: {
          'transport': kHermesTransport,
          kHermesDecisionMeta: {
            'state': 'pending',
            'kind': kind.name,
            'prompt': ?question,
            'requestId': 'request-$run',
            'runtimeId': 'runtime-$run',
            'storedSessionId': 'session',
            'expiresAt': DateTime.now()
                .add(const Duration(hours: 1))
                .toUtc()
                .toIso8601String(),
          },
        },
      );
      final shown = ValueNotifier<ChatMessage?>(asks('1'));
      addTearDown(shown.dispose);
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            activeConversationProvider.overrideWith(_DecisionConversation.new),
            chatMessagesProvider.overrideWith(
              () => _DecisionMessages(const []),
            ),
            hermesApiServiceProvider.overrideWithValue(gateway.service),
          ],
          child: CupertinoApp(
            localizationsDelegates: conduitLocalizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: Theme(
              data: AppTheme.light(TweakcnThemes.t3Chat),
              child: ValueListenableBuilder(
                valueListenable: shown,
                builder: (_, message, _) => message == null
                    ? const SizedBox.shrink()
                    : HermesComposerPromptOverlay(message: message),
              ),
            ),
          ),
        ),
      );
      String typed() => tester
          .widget<EditableText>(find.byType(EditableText))
          .controller
          .text;
      await tester.enterText(find.byType(EditableText), 'blue paint');
      await tester.pump();
      shown.value = null;
      await tester.pump();
      shown.value = asks('2');
      await tester.pump();
      expect(typed(), kept ? 'blue paint' : '');
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  testWidgets('a question has no Skip', (tester) async {
    await tester.pumpWidget(
      CupertinoApp(
        localizationsDelegates: conduitLocalizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Theme(
          data: AppTheme.light(TweakcnThemes.t3Chat),
          child: HermesDecisionCard(
            kind: HermesDecisionKind.clarification,
            onSubmit: (_) async =>
                HermesDecisionAnswerOutcome.answered,
          ),
        ),
      ),
    );
    expect(find.text('Send Response'), findsOneWidget);
    expect(find.text('Skip'), findsNothing);
  });

  for (final kind in [
    HermesDecisionKind.clarification,
    HermesDecisionKind.secret,
  ]) {
    testWidgets('folds to a ${kind.name} at once, is back with what was typed '
        'where that failed, and sends only the same again where nobody knows', (
      tester,
    ) async {
      final sent = <String>[];
      late Completer<HermesDecisionAnswerOutcome> answer;
      await tester.pumpWidget(
        CupertinoApp(
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Theme(
            data: AppTheme.light(TweakcnThemes.t3Chat),
            child: HermesDecisionCard(
              kind: kind,
              onSubmit: (value) {
                sent.add(value);
                return (answer = Completer()).future;
              },
            ),
          ),
        ),
      );
      final shown = kind == HermesDecisionKind.secret
          ? findsNothing
          : findsOneWidget;
      Future<void> comes(HermesDecisionAnswerOutcome outcome) async {
        answer.complete(outcome);
        await tester.pump();
        await tester.pump();
      }

      await tester.enterText(find.byType(TextField), 'blue paint');
      await tester.tap(find.text('Send Response'));
      await tester.pump();
      expect(find.text('blue paint'), shown);
      expect(find.text('Sending your answer…'), findsOneWidget);
      expect(find.byType(TextField), findsNothing);
      expect(find.byType(ConduitButton), findsNothing);

      await comes(HermesDecisionAnswerOutcome.failed);
      expect(
        tester.widget<TextField>(find.byType(TextField)).controller!.text,
        'blue paint',
      );

      await tester.tap(find.text('Send Response'));
      await tester.pump();
      await comes(HermesDecisionAnswerOutcome.unsure);
      expect(find.textContaining('may or may not'), findsOneWidget);
      expect(find.byType(TextField), findsNothing);
      await tester.tap(find.byType(ConduitButton));
      await tester.pump();
      expect(find.text('Sending your answer…'), findsOneWidget);
      // That it failed then says nothing of the first.
      await comes(HermesDecisionAnswerOutcome.failed);
      expect(find.textContaining('may or may not'), findsOneWidget);
      expect(find.byType(TextField), findsNothing);
      await tester.tap(find.byType(ConduitButton));
      await tester.pump();
      await comes(HermesDecisionAnswerOutcome.answered);
      expect(sent, List.filled(4, 'blue paint'));
    });
  }

  testWidgets('submits the selected clarification choices', (tester) async {
    String? answer;
    await tester.pumpWidget(
      CupertinoApp(
        localizationsDelegates: conduitLocalizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Theme(
          data: AppTheme.light(TweakcnThemes.t3Chat),
          child: HermesDecisionCard(
            kind: HermesDecisionKind.clarification,
            choices: const ['alpha', 'beta'],
            multiSelect: true,
            onSubmit: (value) async {
              answer = value;
              return HermesDecisionAnswerOutcome.answered;
            },
          ),
        ),
      ),
    );

    await tester.tap(find.text('alpha'));
    await tester.pump();
    await tester.tap(find.text('beta'));
    await tester.pump();
    await tester.tap(find.text('Send Response'));
    await tester.pump();
    expect(answer, '["alpha","beta"]');
  });

  testWidgets('a long question scrolls above the keyboard, its buttons and why '
      'it was not sent in sight', (tester) async {
    tester.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(402, 874)
      ..viewInsets = const FakeViewPadding(bottom: 336);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light(TweakcnThemes.t3Chat),
        localizationsDelegates: conduitLocalizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: SingleChildScrollView(
            child: HermesDecisionCard(
              kind: HermesDecisionKind.clarification,
              prompt: [for (var i = 0; i < 60; i++) 'Berth $i'].join('\n'),
              held: 'Not sent.',
              onSubmit: (_) async => HermesDecisionAnswerOutcome.answered,
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(
      tester.getSize(find.byType(HermesDecisionCard)).height,
      lessThan(874 - 336),
    );
    for (final text in ['Send Response', 'Not sent.']) {
      expect(find.text(text).hitTestable(), findsOneWidget);
    }
    expect(tester.takeException(), isNull);
  });
}
