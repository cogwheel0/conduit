import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:conduit/features/chat/providers/text_to_speech_provider.dart';
import 'package:conduit/features/chat/widgets/assistant_message_widget.dart';
import 'package:conduit/features/hermes/widgets/hermes_history_actions.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/app_localizations_en.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_session.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_api_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_backend_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_transport.dart';
import 'package:conduit_core/features/hermes/services/hermes_session_provenance.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart'
    show isAuthenticatedProvider2;
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/settings_service.dart'
    show streamingHapticsEnabledProvider;
import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mocktail/mocktail.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

final _l10n = AppLocalizationsEn();

class _QuietSpeech extends TextToSpeechController {
  @override
  TextToSpeechState build() => const TextToSpeechState();
}

class _Seeded extends ActiveConversationNotifier {
  _Seeded(this.initial);

  final Conversation? initial;

  @override
  Conversation? build() => initial;
}

class _Messages extends ChatMessagesNotifier {
  @override
  List<ChatMessage> build() => _chat;

  @override
  void setMessages(List<ChatMessage> messages) => state = messages;
}

final class _Connection extends HermesConfigController {
  @override
  HermesConfig build() => _of('harbour');

  static HermesConfig _of(String name) => HermesConfig(
    enabled: true,
    connectionId: name,
    baseUrl: 'https://$name.example',
    apiKey: 'synthetic-key',
  );

  set now(String name) => state = _of(name);
}

/// Branches only once [gate] opens.
class _HeldBranch extends HermesSessionsController {
  final gate = Completer<void>();

  @override
  Future<List<HermesSessionSummary>> build() async => const [];

  @override
  Future<
    ({HermesSessionSummary session, List<Map<String, dynamic>>? transcript})?
  >
  branchFromMessage({
    required String sessionId,
    required String title,
    required List<ChatMessage> messages,
    required int index,
  }) async {
    await gate.future;
    return (
      session: const HermesSessionSummary(id: 'branch-1', title: 'Branch'),
      transcript: null,
    );
  }
}

ChatMessage _message(String id, String role, String content) => ChatMessage(
  id: id,
  role: role,
  content: content,
  timestamp: DateTime.utc(2026, 11, 7),
);

final _chat = [
  _message('u1', 'user', 'Plan a synthetic picnic'),
  _message('a1', 'assistant', 'Bring sandwiches.'),
  _message('u2', 'user', 'And drinks?'),
  _message('a2', 'assistant', 'Lemonade.'),
];

Conversation _conversation({bool hermes = true}) {
  final conversation = Conversation(
    id: hermes ? 'local:hermes_stored-1' : 'owui-chat',
    title: 'Synthetic picnic',
    createdAt: DateTime.utc(2026, 11, 7),
    updatedAt: DateTime.utc(2026, 11, 7),
    messages: _chat,
    metadata: hermes
        ? const {'backend': 'hermes', 'hermesSessionId': 'stored-1'}
        : const {},
  );
  return hermes ? markNativeHermesConversation(conversation) : conversation;
}

HermesBackendService _desktop() {
  final service = HermesDesktopApiService(
    config: HermesConfig(
      enabled: true,
      baseUrl: 'https://desktop.example',
      mode: HermesBackendMode.desktopGateway,
      desktopAuthKind: HermesDesktopAuthKind.legacyToken,
      desktopCredentials: HermesDesktopCredentials(legacyToken: 'token'),
    ),
    rpc: HermesDesktopRpcClient(
      channelFactory: (_, _, {httpClient}) =>
          throw StateError('no socket in this test'),
    ),
  );
  addTearDown(service.close);
  return service;
}

HermesBackendService _rest() => HermesApiService(
  config: const HermesConfig(
    enabled: true,
    baseUrl: 'https://hermes.example',
    apiKey: 'synthetic-key',
  ),
);

List<Override> _replyOverrides(
  HermesBackendService service, {
  Conversation? conversation,
}) => [
  // No Open WebUI account: these are Hermes chats.
  apiServiceProvider.overrideWithValue(null),
  openWebUiAuthSessionEpochProvider.overrideWithValue(Object()),
  isAuthenticatedProvider2.overrideWithValue(false),
  reviewerModeProvider.overrideWithValue(false),
  socketServiceProvider.overrideWithValue(null),
  textToSpeechControllerProvider.overrideWith(_QuietSpeech.new),
  streamingHapticsEnabledProvider.overrideWithValue(false),
  isChatStreamingProvider.overrideWithValue(false),
  hermesApiServiceProvider.overrideWithValue(service),
  activeConversationProvider.overrideWith(
    () => _Seeded(conversation ?? _conversation()),
  ),
  chatMessagesProvider.overrideWith(_Messages.new),
];

/// [reply] in a chat, shown while [shown] holds.
Widget _replyApp(ChatMessage reply, {ValueNotifier<bool>? shown}) {
  Widget row() => AssistantMessageWidget(
    message: reply,
    isStreaming: false,
    showFollowUps: false,
    animateOnMount: false,
    onCopy: () {},
    onRegenerate: () {},
    onDelete: () {},
  );
  return MaterialApp(
    theme: AppTheme.light(TweakcnThemes.t3Chat),
    localizationsDelegates: conduitLocalizationsDelegates,
    supportedLocales: AppLocalizations.supportedLocales,
    home: Scaffold(
      body: shown == null
          ? row()
          : ValueListenableBuilder<bool>(
              valueListenable: shown,
              builder: (_, visible, _) =>
                  visible ? row() : const SizedBox.shrink(),
            ),
    ),
  );
}

Future<List<String>> _overflowLabels(
  WidgetTester tester, {
  required HermesBackendService service,
  required ChatMessage reply,
  Conversation? conversation,
  Future<void> Function()? beforeOverflow,
}) async {
  await tester.pumpWidget(
    ProviderScope(
      overrides: _replyOverrides(service, conversation: conversation),
      child: _replyApp(reply),
    ),
  );
  await tester.pumpAndSettle();
  await beforeOverflow?.call();
  await tester.tap(
    find.byKey(const ValueKey('assistant-response-overflow-button')),
  );
  await tester.pumpAndSettle();
  return [
    for (final label in [_l10n.hermesBranchFromHere, _l10n.hermesUndoLastTurn])
      if (find.text(label).evaluate().isNotEmpty) label,
  ];
}

final class _MockWebSocketChannel extends Mock implements WebSocketChannel {}

final class _MockWebSocketSink extends Mock implements WebSocketSink {}

/// A legacy gateway socket for `stored-1`, and the stored transcript the
/// chat shows. [holdRead] holds the transcript read, [holdUndo] the undo.
final class _Hermes implements HttpClientAdapter {
  _Hermes() {
    when(() => channel.ready).thenAnswer((_) async {});
    when(() => channel.stream).thenAnswer((_) {
      scheduleMicrotask(
        () => incoming.add(
          jsonEncode({
            'jsonrpc': '2.0',
            'method': 'event',
            'params': {'type': 'gateway.ready', 'payload': {}},
          }),
        ),
      );
      return incoming.stream;
    });
    when(() => channel.sink).thenReturn(sink);
    when(() => sink.close()).thenAnswer((_) async {});
    when(() => sink.add(any())).thenAnswer((invocation) {
      final frame = Map<String, dynamic>.from(
        jsonDecode(invocation.positionalArguments.single as String) as Map,
      );
      final id = frame['id'];
      final method = frame['method'];
      if (id == null || method is! String) return;
      methods.add(method);
      void answer() => incoming.add(
        jsonEncode({
          'jsonrpc': '2.0',
          'id': id,
          'result': switch (method) {
            'session.resume' => {
              'session_id': 'rt-1',
              'stored_session_id': 'stored-1',
              'running': false,
            },
            'session.undo' =>
              undoes ? _undoLastTurn() : const {'removed': 0},
            _ => const <String, Object?>{},
          },
        }),
      );
      if (method == 'session.undo') {
        unawaited(holdUndo.future.then((_) => answer()));
      } else {
        scheduleMicrotask(answer);
      }
    });
  }

  final channel = _MockWebSocketChannel();
  final sink = _MockWebSocketSink();
  final incoming = StreamController<dynamic>.broadcast();
  final methods = <String>[];
  final holdRead = Completer<void>();
  final holdUndo = Completer<void>();
  bool undoes = true;

  /// How many of [_chat]'s rows the session stores.
  int stored = _chat.length;

  Map<String, Object?> _undoLastTurn() {
    final removed = stored - 2;
    stored = 2;
    return {'removed': removed};
  }

  /// Whether the transcript has been asked for, or the undo sent.
  bool reading = false;
  bool get undoing => methods.contains('session.undo');

  @override
  void close({bool force = false}) {}

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final path = options.uri.path;
    Object body = <String, Object?>{};
    if (path == '/api/status') {
      body = {'auth_required': false, 'gateway_running': true};
    } else if (path == '/api/sessions/stored-1/messages') {
      reading = true;
      await holdRead.future;
      final offset = int.parse(options.uri.queryParameters['offset'] ?? '0');
      body = {
        'messages': [
          for (final (index, message) in _chat.take(stored).indexed)
            {
              'id': 11 + index,
              'role': message.role,
              'content': message.content,
            },
        ].skip(offset).toList(),
      };
    }
    return ResponseBody.fromString(
      jsonEncode(body),
      200,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      },
    );
  }

  HermesBackendService service() {
    final service = HermesDesktopApiService(
      config: HermesConfig(
        enabled: true,
        baseUrl: 'https://hermes.example',
        mode: HermesBackendMode.desktopGateway,
        desktopAuthKind: HermesDesktopAuthKind.legacyToken,
        desktopCredentials: HermesDesktopCredentials(
          legacyToken: 'session-token',
        ),
      ),
      dio: Dio()..httpClientAdapter = this,
      rpc: HermesDesktopRpcClient(
        channelFactory: (_, _, {httpClient}) => channel,
      ),
      gatewayStartRetryDelays: const [Duration.zero],
    );
    addTearDown(() async {
      service.close();
      await incoming.close();
    });
    return service;
  }
}

/// Undoes the last turn from its reply. While Hermes holds the transcript
/// read, or with [atUndo] the undo itself, the reply's row leaves the tree,
/// and with [leaveChat] another chat is opened. Returns the container.
Future<ProviderContainer> _undoAway(
  WidgetTester tester, {
  required bool atUndo,
  required bool leaveChat,
  required _Hermes hermes,
}) async {
  // Resuming the session records its pending decisions.
  PreferencesStore.debugOverride(InMemoryKeyValueStore());
  addTearDown(PreferencesStore.debugReset);
  final container = ProviderContainer(
    overrides: _replyOverrides(hermes.service()),
  );
  addTearDown(container.dispose);
  final shown = ValueNotifier(true);
  addTearDown(shown.dispose);
  await tester.pumpWidget(
    UncontrolledProviderScope(
      container: container,
      child: _replyApp(_chat[3], shown: shown),
    ),
  );
  await tester.pumpAndSettle();
  await tester.tap(
    find.byKey(const ValueKey('assistant-response-overflow-button')),
  );
  await tester.pumpAndSettle();
  await tester.tap(find.text(_l10n.hermesUndoLastTurn));
  if (atUndo) hermes.holdRead.complete();
  bool held() => atUndo ? hermes.undoing : hermes.reading;
  await _pumpUntil(tester, held);
  expect(held(), isTrue);

  shown.value = false;
  if (leaveChat) {
    container.read(activeConversationProvider.notifier).set(_other);
    container.read(chatMessagesProvider.notifier).setMessages(_other.messages);
  }
  await tester.pump();
  if (!atUndo) hermes.holdRead.complete();
  hermes.holdUndo.complete();
  await _pumpUntil(
    tester,
    () => find.text(_l10n.hermesUndoLastTurnDone).evaluate().isNotEmpty,
  );
  return container;
}

/// Pumps the test's clock until [reached], for a second of it at most.
Future<void> _pumpUntil(WidgetTester tester, bool Function() reached) async {
  for (var i = 0; i < 50 && !reached(); i++) {
    await tester.pump(const Duration(milliseconds: 20));
  }
}

/// Lets the report go, and stops what the chat opened meanwhile started.
Future<void> _end(WidgetTester tester, ProviderContainer container) async {
  await tester.pump(const Duration(seconds: 4));
  await tester.pumpWidget(const SizedBox.shrink());
  container.dispose();
}

final _other = markNativeHermesConversation(
  Conversation(
    id: 'local:hermes_stored-2',
    title: 'Synthetic garden',
    createdAt: DateTime.utc(2026, 11, 7),
    updatedAt: DateTime.utc(2026, 11, 7),
    messages: [
      _message('g1', 'user', 'Which seeds first?'),
      _message('g2', 'assistant', 'Radishes.'),
    ],
    metadata: const {'backend': 'hermes', 'hermesSessionId': 'stored-2'},
  ),
);

void main() {
  testWidgets('a Desktop chat offers both on its last reply', (tester) async {
    expect(
      await _overflowLabels(tester, service: _desktop(), reply: _chat[3]),
      [_l10n.hermesBranchFromHere, _l10n.hermesUndoLastTurn],
    );
  });

  testWidgets('an earlier reply only branches', (tester) async {
    expect(
      await _overflowLabels(tester, service: _desktop(), reply: _chat[1]),
      [_l10n.hermesBranchFromHere],
    );
  });

  testWidgets('an API server chat branches but cannot undo', (tester) async {
    expect(
      await _overflowLabels(tester, service: _rest(), reply: _chat[3]),
      [_l10n.hermesBranchFromHere],
    );
  });

  testWidgets('an older answer shown in place of the reply does not '
      'branch', (tester) async {
    final reply = _chat[3].copyWith(
      versions: [
        ChatMessageVersion(
          id: 'a2-older',
          content: 'Synthetic iced tea.',
          timestamp: DateTime.utc(2026, 11, 7),
        ),
      ],
    );
    expect(
      await _overflowLabels(
        tester,
        service: _desktop(),
        reply: reply,
        beforeOverflow: () async {
          await tester.tap(
            find
                .descendant(
                  of: find.byKey(
                    const ValueKey<String>('assistant-version-pager'),
                  ),
                  matching: find.bySemanticsLabel(_l10n.previousLabel),
                )
                .first,
          );
          await tester.pumpAndSettle();
          expect(find.textContaining('Synthetic iced tea.'), findsOneWidget);
        },
      ),
      [_l10n.hermesUndoLastTurn],
    );
  });

  testWidgets('other chats offer neither', (tester) async {
    expect(
      await _overflowLabels(
        tester,
        service: _desktop(),
        reply: _chat[3],
        conversation: _conversation(hermes: false),
      ),
      isEmpty,
    );
  });

  testWidgets('a chat chosen while a branch is made is not left for it', (
    tester,
  ) async {
    final branches = _HeldBranch();
    final container = ProviderContainer(
      overrides: [
        hermesApiServiceProvider.overrideWithValue(_rest()),
        hermesSessionsProvider.overrideWith(() => branches),
        activeConversationProvider.overrideWith(
          () => _Seeded(_conversation()),
        ),
        chatMessagesProvider.overrideWith(_Messages.new),
      ],
    );
    addTearDown(container.dispose);
    late BuildContext context;
    late WidgetRef widgetRef;
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: Consumer(
              builder: (buildContext, ref, _) {
                context = buildContext;
                widgetRef = ref;
                return const SizedBox.shrink();
              },
            ),
          ),
        ),
      ),
    );

    final branching = branchHermesChatFromMessage(context, widgetRef, 'a1');
    await tester.pump();
    // The user opens another chat while Hermes makes the branch.
    final chosen = container
        .read(hermesSessionNavigationEpochProvider.notifier)
        .bump();
    branches.gate.complete();
    await branching;
    await tester.pump();

    expect(container.read(hermesSessionNavigationEpochProvider), chosen);
  });

  for (final other in [true, false]) {
    testWidgets('a branch that failed is told ${other ? 'no more once '
              'another connection is' : 'while its connection is'} in use', (
      tester,
    ) async {
    final branches = _HeldBranch();
    final container = ProviderContainer(
      overrides: [
        hermesApiServiceProvider.overrideWithValue(_rest()),
        hermesConfigProvider.overrideWith(_Connection.new),
        hermesSessionsProvider.overrideWith(() => branches),
        activeConversationProvider.overrideWith(
          () => _Seeded(_conversation()),
        ),
        chatMessagesProvider.overrideWith(_Messages.new),
      ],
    );
    addTearDown(container.dispose);
    late BuildContext context;
    late WidgetRef widgetRef;
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: Consumer(
              builder: (buildContext, ref, _) {
                context = buildContext;
                widgetRef = ref;
                return const SizedBox.shrink();
              },
            ),
          ),
        ),
      ),
    );

    final branching = branchHermesChatFromMessage(context, widgetRef, 'a1');
    await tester.pump();
    if (other) {
      (container.read(hermesConfigProvider.notifier) as _Connection).now =
          'orchard';
    }
    branches.gate.completeError(StateError('away'));
    await branching;
    await tester.pump(const Duration(milliseconds: 500));
    expect(
      find.text(_l10n.hermesBranchFailed),
      other ? findsNothing : findsOneWidget,
    );
    await tester.pumpAndSettle(const Duration(seconds: 5));
  });
  }

  testWidgets('an undo that takes its time is said, and is one', (
    tester,
  ) async {
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    addTearDown(PreferencesStore.debugReset);
    final hermes = _Hermes();
    final container = ProviderContainer(
      overrides: _replyOverrides(hermes.service()),
    );
    addTearDown(container.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: _replyApp(_chat[3]),
      ),
    );
    await tester.pumpAndSettle();
    final context = tester.element(find.byType(AssistantMessageWidget));
    final undoing = find.text(_l10n.hermesUndoingLastTurn);

    final undo = undoLastHermesTurnInChat(context);
    hermes.holdRead.complete();
    await _pumpUntil(tester, () => hermes.undoing);
    await undoLastHermesTurnInChat(context);
    await tester.pump(const Duration(seconds: 1));
    await tester.pump(const Duration(seconds: 1));
    expect(undoing, findsOneWidget);

    hermes.holdUndo.complete();
    await _pumpUntil(
      tester,
      () => find.text(_l10n.hermesUndoLastTurnDone).evaluate().isNotEmpty,
    );
    await undo;
    await tester.pump(const Duration(seconds: 1));
    expect(undoing, findsNothing);
    expect(find.text(_l10n.hermesUndoLastTurnDone), findsOneWidget);
    expect(
      hermes.methods.where((method) => method == 'session.undo'),
      hasLength(1),
    );
    await _end(tester, container);
  });

  for (final works in [true, false]) {
    testWidgets('how an undo ended, ${works ? 'done' : 'failed'}, is not told '
        'once another connection is in use', (tester) async {
      PreferencesStore.debugOverride(InMemoryKeyValueStore());
      addTearDown(PreferencesStore.debugReset);
      final hermes = _Hermes()..undoes = works;
      final container = ProviderContainer(
        overrides: [
          ..._replyOverrides(hermes.service()),
          hermesConfigProvider.overrideWith(_Connection.new),
        ],
      );
      addTearDown(container.dispose);
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: _replyApp(_chat[3]),
        ),
      );
      await tester.pumpAndSettle();
      var over = false;
      final undo = undoLastHermesTurnInChat(
        tester.element(find.byType(AssistantMessageWidget)),
      ).whenComplete(() => over = true);
      hermes.holdRead.complete();
      await _pumpUntil(tester, () => hermes.undoing);
      (container.read(hermesConfigProvider.notifier) as _Connection).now =
          'orchard';
      hermes.holdUndo.complete();
      await _pumpUntil(tester, () => over);
      await undo;
      await tester.pump(const Duration(seconds: 1));
      expect(hermes.undoing, isTrue);
      expect(find.byType(SnackBar), findsNothing);
      await _end(tester, container);
    });
  }

  group('an undo whose reply row leaves while Hermes', () {
    testWidgets('undoes it drops the turn from the chat still open', (
      tester,
    ) async {
      final hermes = _Hermes();
      final container = await _undoAway(
        tester,
        hermes: hermes,
        atUndo: true,
        leaveChat: false,
      );

      expect(
        container.read(chatMessagesProvider).map((message) => message.id),
        ['u1', 'a1'],
      );
      expect(find.text(_l10n.hermesUndoLastTurnDone), findsOneWidget);
      await _end(tester, container);
    });

    testWidgets('undoes it leaves a chat opened meanwhile untouched', (
      tester,
    ) async {
      final hermes = _Hermes();
      final container = await _undoAway(
        tester,
        hermes: hermes,
        atUndo: true,
        leaveChat: true,
      );

      expect(container.read(activeConversationProvider), same(_other));
      expect(container.read(chatMessagesProvider), _other.messages);
      expect(find.text(_l10n.hermesUndoLastTurnDone), findsOneWidget);
      expect(find.text(_l10n.hermesUndoLastTurnFailed), findsNothing);
      await _end(tester, container);
    });

    testWidgets('reads the chat still undoes it in the chat still open', (
      tester,
    ) async {
      final hermes = _Hermes();
      final container = await _undoAway(
        tester,
        hermes: hermes,
        atUndo: false,
        leaveChat: false,
      );

      expect(hermes.undoing, isTrue);
      expect(
        container.read(chatMessagesProvider).map((message) => message.id),
        ['u1', 'a1'],
      );
      expect(find.text(_l10n.hermesUndoLastTurnDone), findsOneWidget);
      await _end(tester, container);
    });
  });
}
