import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit/features/chat/providers/unsent_edits_provider.dart';
import 'package:conduit/features/chat/widgets/user_message_bubble.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:conduit/shared/utils/conversation_context_menu.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/database/mappers/chat_blob_mapper.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/hermes/models/hermes_chat_input.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/features/hermes/models/hermes_run_event.dart';
import 'package:conduit_core/features/hermes/services/hermes_run_transport.dart'
    show kHermesTransport;
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_api_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_backend_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_session_provenance.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart';
import 'package:conduit_core/features/librechat/models/librechat_session.dart';
import 'package:conduit_core/features/librechat/services/librechat_session_handle.dart';
import 'package:conduit_core/features/librechat/services/librechat_session_store.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/conduit_core.dart' show InMemoryKeyValueStore;
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:conduit_core/features/direct_connections/services/direct_chat_bridge.dart'
    show kDirectTransport;
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:dio/dio.dart';
import 'package:conduit_core/testing.dart' show openWebUiStorageOpenOverrides;
import 'package:drift/drift.dart'
    show ApplyInterceptor, QueryExecutor, QueryInterceptor;
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

final class _ActiveConversation extends ActiveConversationNotifier {
  @override
  Conversation? build() => null;
}

/// Holds the send's first outbox write so the test can unmount the edited
/// bubble while the send is still in flight, as a slow disk would.
class _GateOutboxEnqueue extends QueryInterceptor {
  final Completer<void> started = Completer<void>();
  final Completer<void> release = Completer<void>();
  bool _gated = false;

  /// While set, the write fails once it is let go, as on a full disk.
  bool full = false;

  @override
  Future<int> runInsert(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) async {
    if (!_gated && statement.contains('outbox_ops')) {
      _gated = true;
      started.complete();
      await release.future;
      if (full) throw StateError('disk full');
    }
    return executor.runInsert(statement, args);
  }
}

/// Records the databases the send asked the engine to drain.
/// A signed-in server that answers nothing: the resend queues its turn in
/// the outbox and asks for a drain, which [_RecordingSyncEngine] records.
class _Server extends ApiService {
  _Server()
    : super(
        serverConfig: const ServerConfig(
          id: 'server',
          name: 'server',
          url: 'https://server.example.test',
        ),
        workerManager: WorkerManager(),
      ) {
    dio.httpClientAdapter = _Silent();
    dio.interceptors.clear();
  }

  @override
  Future<Map<String, dynamic>> getUserSettings({Object? authSnapshot}) async =>
      const <String, dynamic>{};
}

class _Silent implements HttpClientAdapter {
  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelOnError,
  ) async => ResponseBody.fromString(
    jsonEncode(const <String, dynamic>{}),
    404,
    headers: {
      Headers.contentTypeHeader: ['application/json; charset=utf-8'],
    },
  );

  @override
  void close({bool force = false}) {}
}

final class _RecordingSyncEngine extends SyncEngine {
  final List<AppDatabase> drained = <AppDatabase>[];

  @override
  SyncStatus build() => const SyncStatus();

  @override
  Future<void> drainNowForDatabase(AppDatabase expectedDatabase) async {
    drained.add(expectedDatabase);
  }
}

const _hermesConfig = HermesConfig(
  enabled: true,
  baseUrl: 'https://hermes.example.test',
  apiKey: 'key',
);

/// Hermes, whose saved secrets are read once [hydration] completes: an edit
/// for it waits until then, and is refused, since nothing sets it up.
class _Hermes extends HermesConfigController {
  _Hermes(this.hydration, this.answers);

  final Future<void> hydration;
  final bool answers;

  @override
  HermesConfig build() => answers ? _hermesConfig : const HermesConfig();

  @override
  Future<void> waitForSecretsHydration() => hydration;

  void connectTo(String id) => state = HermesConfig(connectionId: id);

  @override
  Future<String> ensureSessionKey() async => 'memory';

  @override
  String documentTrustPrincipalId() => 'principal';
}

/// Hermes over its Desktop Gateway, which cuts an edited turn from the session
/// it is in. Takes it once [answer] completes, or refuses it as that fails, and
/// writes the new answer until [events] close.
class _Gateway extends HermesApiService implements HermesDesktopTurnService {
  _Gateway({this.session}) : super(config: _hermesConfig);

  /// The one the chat is in; without it one is asked for, and there once
  /// [made] completes.
  final String? session;

  var made = Completer<String>();
  var answer = Completer<void>();

  /// The newest turn's: each has its own.
  var events = StreamController<HermesRunEvent>();
  var _turns = 0;

  @override
  Future<List<Map<String, dynamic>>> getSessionMessages(
    String id, {
    CancelToken? cancelToken,
  }) async => const [
    {'id': 1, 'role': 'user', 'content': 'Original'},
    {'id': 2, 'role': 'assistant', 'content': 'Answer 0'},
  ];

  @override
  Future<List<Map<String, dynamic>>> getCurrentSessionMessages(String id) =>
      getSessionMessages(id);

  @override
  Future<String> createDesktopSession({
    String? title,
    required HermesDesktopSessionOptions options,
    CancelToken? cancelToken,
  }) => session == null
      ? made.future
      : throw StateError('The edit stays in its session.');

  @override
  Future<HermesResponseStream> streamDesktopResponse(
    HermesChatInput input, {
    String? sessionId,
    required HermesDesktopSessionOptions options,
    CancelToken? cancelToken,
    String? voiceContext,
    int? truncateBeforeRowId,
    int? truncateSeenThroughRowId,
  }) async {
    await answer.future;
    if (_turns++ > 0) events = StreamController<HermesRunEvent>();
    return HermesResponseStream(
      sessionId: sessionId!,
      promptAccepted: () => true,
      events: events.stream,
    );
  }
}

class _HermesModel extends SelectedModel {
  @override
  Model? build() => hermesSyntheticModel();
}

class _Epoch extends Notifier<Object> {
  @override
  Object build() => Object();

  void another() => state = Object();
}

/// Shows a bubble for every user message in the transcript, as the chat page
/// does, so resending an edit unmounts the bubble that started it.
class _Transcript extends ConsumerWidget {
  const _Transcript({this.reusesRows = false});

  /// Whether a message of the same id in another chat takes over the row.
  final bool reusesRows;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final messages = ref.watch(chatMessagesProvider);
    final chatId = ref.watch(activeConversationProvider)?.id;
    return Column(
      children: [
        for (final message in messages.where((m) => m.role == 'user'))
          UserMessageBubble(
            key: ValueKey(reusesRows ? message.id : '$chatId/${message.id}'),
            message: message,
            isUser: true,
            onDelete: () {},
          ),
      ],
    );
  }
}

/// The chat `chat`, its question edited and saved, while the send still waits
/// for [hydration].
class _Edited {
  _Edited(
    this.tester, {
    this.answers = false,
    this.libreChat = false,
    this.kind = ChatStorageKind.directLocal,
    this.answeredBy = const [],
    this.server,
  });

  /// Where the chat is kept; null for a temporary one.
  final ChatStorageKind? kind;

  /// What answered in the chat, in order: an account's model has no transport.
  final List<String?> answeredBy;

  /// Whether a LibreChat account is in charge, its session [session].
  final bool libreChat;
  final session = NotifierProvider<_Epoch, Object>(_Epoch.new);

  /// Whether Hermes is set up once [hydration] completes, instead of refusing.
  final bool answers;

  /// What a chat of Hermes's own is answered by.
  final _Gateway? server;

  final WidgetTester tester;
  final hydration = Completer<void>();
  final epoch = NotifierProvider<_Epoch, Object>(_Epoch.new);
  late final container = ProviderContainer(
    overrides: [
      activeConversationProvider.overrideWith(_ActiveConversation.new),
      selectedModelProvider.overrideWith(_HermesModel.new),
      hermesConfigProvider.overrideWith(() => _Hermes(hydration.future, answers)),
      hermesApiServiceProvider.overrideWithValue(
        answers ? server ?? HermesApiService(config: _hermesConfig) : null,
      ),
      openWebUiAuthSessionEpochProvider.overrideWith(
        (ref) => ref.watch(epoch),
      ),
      reviewerModeProvider.overrideWithValue(false),
      apiServiceProvider.overrideWithValue(null),
      socketServiceProvider.overrideWithValue(null),
      if (kind == ChatStorageKind.openWebUi) ...[
        isAuthenticatedProvider2.overrideWithValue(true),
        ...openWebUiStorageOpenOverrides(),
      ],
      if (libreChat) ...[
        primaryAccountKindProvider.overrideWithValue(
          PrimaryAccountKind.libreChat,
        ),
        activeLibreChatAccountProvider.overrideWithValue(null),
        libreChatSessionHandleProvider.overrideWith((ref) {
          ref.watch(session);
          final handle = LibreChatSessionHandle(
            session: const LibreChatSession(
              accessToken: 'synthetic-access',
              user: LibreChatUser(id: 'lc-user'),
            ),
            store: InMemoryLibreChatSessionStore(),
            renew: (current) async => current,
          );
          ref.onDispose(handle.dispose);
          return handle;
        }),
      ],
    ],
  );

  static Future<_Edited> waiting(
    WidgetTester tester, {
    bool reusesRows = false,
    bool answers = false,
    bool libreChat = false,
    ChatStorageKind? kind = ChatStorageKind.directLocal,
    List<String?> answeredBy = const [],
    String words = 'Edited',
    _Gateway? server,
    Widget? box,
  }) async {
    final edited = _Edited(
      tester,
      answers: answers,
      libreChat: libreChat,
      kind: kind,
      answeredBy: answeredBy,
      server: server,
    );
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: edited.container,
        child: MaterialApp(
          theme: AppTheme.light(TweakcnThemes.t3Chat),
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: _Transcript(reusesRows: reusesRows),
            bottomNavigationBar: box,
          ),
        ),
      ),
    );
    await edited.open(
      server != null
          ? 'local:hermes_session'
          : kind == null
          ? 'local:chat'
          : 'chat',
    );
    await edited.edit();
    await tester.enterText(find.byType(AdaptiveTextField), words);
    // With no answer to replace it only sends.
    await tester.tap(find.text(answeredBy.isEmpty ? 'Send' : 'Save'));
    await tester.pump();
    return edited;
  }

  /// Chooses Edit in the message's menu.
  Future<void> edit() async {
    await tester
        .widget<ConduitContextMenu>(find.byType(ConduitContextMenu))
        .actions
        .first
        .onSelected();
    await tester.pump();
  }

  Future<void> refuse() async {
    hydration.complete();
    for (var i = 0; i < 4; i++) {
      await tester.pump();
    }
  }

  Future<void> close() async {
    await tester.pumpWidget(const SizedBox.shrink());
    container.dispose();
    await tester.pump(const Duration(seconds: 10));
  }

  Future<void> open(String? id) async {
    Conversation stored(Conversation chat) => switch (kind) {
      _ when server != null => markNativeHermesConversation(chat),
      final kind? => withChatStorageProvenance(chat, kind),
      null => chat,
    };
    container
        .read(activeConversationProvider.notifier)
        .set(
          id == null
              ? null
              : stored(
                  Conversation(
                    id: id,
                    title: 'Tides',
                    createdAt: DateTime.utc(2026, 9, 30),
                    updatedAt: DateTime.utc(2026, 9, 30),
                    metadata: server == null
                        ? {'backend': ?answeredBy.lastOrNull}
                        : {
                            'backend': 'hermes',
                            'hermesSessionId': ?server?.session,
                          },
                    messages: [
                      ChatMessage(
                        id: 'user-1',
                        role: 'user',
                        content: 'Original',
                        timestamp: DateTime.utc(2026, 9, 30),
                      ),
                      for (final (i, transport) in answeredBy.indexed)
                        ChatMessage(
                          id: 'answer-$i',
                          role: 'assistant',
                          content: 'Answer $i',
                          timestamp: DateTime.utc(2026, 9, 30),
                          metadata: {'transport': ?transport},
                        ),
                    ],
                  ),
                ),
        );
    await tester.pump();
    await tester.pump();
  }

  /// What the message's editor holds, if it is open.
  String? editor() => find.byType(EditableText).evaluate().isEmpty
      ? null
      : tester.widget<EditableText>(find.byType(EditableText)).controller.text;
}

void main() {
  for (final (name, full) in [
    (
      'resending an edited message drains the outbox after its bubble is gone',
      false,
    ),
    (
      'an edit the device cannot store comes back in its editor, after its '
          'bubble was gone',
      true,
    ),
  ]) {
    testWidgets(name, (tester) async {
      final gate = _GateOutboxEnqueue()..full = full;
      final db = AppDatabase(NativeDatabase.memory().interceptWith(gate));
      addTearDown(db.close);
      const model = Model(id: 'server-model', name: 'Server model');
      final user = ChatMessage(
        id: 'user-1',
        role: 'user',
        content: 'Original prompt',
        timestamp: DateTime.utc(2026, 9, 30),
        metadata: const {
          'parentId': null,
          'childrenIds': <String>['assistant-1'],
        },
      );
      final assistant = ChatMessage(
        id: 'assistant-1',
        role: 'assistant',
        content: 'Original answer',
        timestamp: DateTime.utc(2026, 9, 30, 0, 1),
        model: model.id,
        metadata: const {'parentId': 'user-1', 'childrenIds': <String>[]},
      );
      final rows = ChatBlobMapper.blobToRows(
        chatId: 'server-chat',
        blob: {
          'title': 'Edit me',
          'models': [model.id],
          'history': {
            'currentId': 'assistant-1',
            'messages': {
              'user-1': {
                'id': 'user-1',
                'parentId': null,
                'childrenIds': ['assistant-1'],
                'role': 'user',
                'content': 'Original prompt',
                'timestamp': 1,
              },
              'assistant-1': {
                'id': 'assistant-1',
                'parentId': 'user-1',
                'childrenIds': <String>[],
                'role': 'assistant',
                'content': 'Original answer',
                'model': model.id,
                'timestamp': 2,
              },
            },
          },
        },
        title: 'Edit me',
        createdAt: 1,
        updatedAt: 2,
      );
      await tester.runAsync(() => db.chatsDao.upsertLocalOnlyChat(rows: rows));

      final engine = _RecordingSyncEngine();
      final direct = AppDatabase(NativeDatabase.memory());
      addTearDown(direct.close);
      final container = ProviderContainer(
        overrides: [
          activeConversationProvider.overrideWith(_ActiveConversation.new),
          selectedModelProvider.overrideWithValue(model),
          reviewerModeProvider.overrideWithValue(false),
          isAuthenticatedProvider2.overrideWithValue(true),
          apiServiceProvider.overrideWithValue(_Server()),
          socketServiceProvider.overrideWithValue(null),
          appDatabaseProvider.overrideWithValue(db),
          directLocalDatabaseProvider.overrideWithValue(direct),
          syncEngineProvider.overrideWith(() => engine),
        ],
      );
      container.read(openWebUiDatabaseAccessProvider.notifier).open();
      container
          .read(activeConversationProvider.notifier)
          .set(
            Conversation(
              id: 'server-chat',
              title: 'Edit me',
              createdAt: DateTime.utc(2026, 9, 30),
              updatedAt: DateTime.utc(2026, 9, 30),
              model: model.id,
              messages: [user, assistant],
            ),
          );

      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            theme: AppTheme.light(TweakcnThemes.t3Chat),
            localizationsDelegates: conduitLocalizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: const Scaffold(body: _Transcript()),
          ),
        ),
      );
      await tester.pump();

      final menu = tester.widget<ConduitContextMenu>(
        find.byType(ConduitContextMenu),
      );
      await menu.actions.first.onSelected();
      await tester.pump();
      await tester.enterText(find.byType(AdaptiveTextField), 'Edited prompt');
      await tester.tap(find.text('Save'));
      // The send is parked on its outbox write. The frame that unmounts the
      // edited bubble comes now; only then does the write finish.
      await tester.runAsync(() => gate.started.future);
      await tester.pump();
      check(find.byKey(const ValueKey('server-chat/user-1')).evaluate()).isEmpty();
      final ended = Completer<void>();
      container.listen(unsentEditsProvider, (_, edits) {
        if (edits.every((edit) => edit.refusal != null) && !ended.isCompleted) {
          ended.complete();
        }
      });
      // The save goes on in the test's own zone: pumping is what runs it.
      gate.release.complete();
      for (var i = 0; i < 5; i++) {
        await tester.pump();
      }
      check(ended.isCompleted).isTrue();
      if (full) {
        check(container.read(chatMessagesProvider).map((m) => m.content))
            .deepEquals(['Original prompt', 'Original answer']);
        check(
          tester.widget<EditableText>(find.byType(EditableText)).controller.text,
        ).equals('Edited prompt');
        final l10n = AppLocalizations.of(
          tester.element(find.byType(_Transcript)),
        )!;
        check(find.text(l10n.channelSendError).evaluate()).isNotEmpty();
        await tester.pumpWidget(const SizedBox.shrink());
        container.dispose();
        await tester.pump(const Duration(seconds: 10));
        return;
      }

      // The edited bubble is gone: the transcript now holds the resent turn.
      check(find.byKey(const ValueKey('server-chat/user-1')).evaluate()).isEmpty();
      check(container.read(chatMessagesProvider).map((m) => m.content))
          .contains('Edited prompt');
      // The completion op was queued and the engine was asked to run it now,
      // instead of leaving it for the next periodic sync.
      final pending = await tester.runAsync(
        () => db.outboxDao.pendingForChat('server-chat'),
      );
      check(pending).isNotNull().isNotEmpty();
      check(engine.drained).deepEquals([db]);
      check(find.byType(EditableText).evaluate()).isEmpty();

      // Release the streaming placeholder's poll timer with the scope.
      await tester.pumpWidget(const SizedBox.shrink());
      container.dispose();
      await tester.pump(const Duration(milliseconds: 1));
    });
  }

  // Each: what happens between Save and the refusal, and what the chat open
  // then shows; then what the chat the words were typed in shows, once open.
  for (final (name, meanwhile, back) in <(
    String,
    Future<void> Function(_Edited),
    String?,
  )>[
    ('in a fork with the same message ids', (e) => e.open('fork'), 'Edited'),
    ('in a new chat', (e) => e.open(null), 'Edited'),
    (
      'back in the chat, its new bubble there already',
      (e) async {
        await e.open(null);
        await e.open('chat');
      },
      'Edited',
    ),
    (
      'after Cancel, in the chat',
      (e) async => e.tester.tap(find.text('Cancel')),
      null,
    ),
    (
      'after Cancel, in a new chat',
      (e) async {
        await e.tester.tap(find.text('Cancel'));
        await e.tester.pump();
        await e.open(null);
      },
      null,
    ),
    (
      'in another account\'s chat of the same id',
      (e) async {
        e.container.read(e.epoch.notifier).another();
        await e.open(null);
        await e.open('chat');
      },
      null,
    ),
  ]) {
    testWidgets('an edit refused $name ${back == null ? 'is gone' : 'comes '
        'back only where it was typed'}', (tester) async {
      final edited = await _Edited.waiting(
        tester,
        kind: ChatStorageKind.openWebUi,
      );
      await meanwhile(edited);
      await tester.pump();
      edited.hydration.complete();
      await tester.pump();
      await tester.pump();
      await tester.pump();
      final open = edited.container.read(activeConversationProvider)?.id;
      check(edited.editor()).equals(open == 'chat' ? back : null);

      await edited.open(open == 'chat' ? null : 'chat');
      await edited.open('chat');
      await tester.pump();
      check(edited.editor()).equals(back);

      await tester.pumpWidget(const SizedBox.shrink());
      edited.container.dispose();
      await tester.pump(const Duration(seconds: 10));
    });
  }

  for (final answered in [false, true]) {
    testWidgets('Edit with the words unchanged '
        '${answered ? 'closes' : 'sends them again'} for a question '
        '${answered ? 'that has its answer' : 'without an answer'}',
        (tester) async {
      final edited = await _Edited.waiting(
        tester,
        words: 'Original',
        answeredBy: [if (answered) null],
      );
      check(edited.container.read(unsentEditsProvider).map((e) => e.words))
          .deepEquals([if (!answered) 'Original']);
      if (!answered) await edited.refuse();
      check(edited.editor()).equals(answered ? null : 'Original');
      await edited.close();
    });
  }

  for (final inFork in [true, false]) {
    testWidgets('a row a fork reuses shows an edit refused '
        '${inFork ? 'in the fork' : 'before it'} back in its chat only',
        (tester) async {
      final edited = await _Edited.waiting(tester, reusesRows: true);
      if (inFork) {
        await edited.open('fork');
        await tester.pump();
        check(edited.editor()).isNull();
      }
      await edited.refuse();
      check(edited.editor()).equals(inFork ? null : 'Edited');

      for (final (id, words) in [
        if (inFork) ('chat', 'Edited'),
        ('fork', null),
        ('chat', 'Edited'),
      ]) {
        await edited.open(id);
        await tester.pump();
        check(because: id, edited.editor()).equals(words);
      }
      await tester.tap(find.text('Cancel'));
      await tester.pump();
      check(edited.container.read(unsentEditsProvider)).isEmpty();
      await edited.close();
    });
  }

  // As accepting the offer to switch to another gateway does.
  testWidgets('an edit keeps its words when another Hermes connection is to '
      'answer it', (tester) async {
    final edited = await _Edited.waiting(tester);
    (edited.container.read(hermesConfigProvider.notifier) as _Hermes)
        .connectTo('other');
    await tester.pump();
    await edited.refuse();
    check(edited.editor()).equals('Edited');
    check(edited.container.read(unsentEditsProvider).single.refusal)
        .isNotNull();
    await edited.close();
  });

  testWidgets('an edit whose message is gone once it could be sent keeps its '
      'words', (tester) async {
    final edited = await _Edited.waiting(tester, answers: true);
    edited.container.read(chatMessagesProvider.notifier).setMessages(const []);
    await tester.pump();
    await edited.refuse();
    check(edited.container.read(unsentEditsProvider).map((edit) => edit.words))
        .deepEquals(['Edited']);
    await edited.open(null);
    await edited.open('chat');
    await tester.pump();
    check(edited.editor()).equals('Edited');
    await edited.close();
  });

  for (final reusesRows in [false, true]) {
    testWidgets('what is typed in one chat does not show in its fork, and is '
        "there on coming back, ${reusesRows ? 'in the same' : 'in another'} "
        'row', (tester) async {
      final edited = await _Edited.waiting(tester, reusesRows: reusesRows);
      await tester.tap(find.text('Cancel'));
      await tester.pump();
      await edited.edit();
      await tester.enterText(find.byType(AdaptiveTextField), 'Half typed');
      await edited.open('fork');
      await tester.pump();
      check(edited.editor()).isNull();
      await edited.open('chat');
      await tester.pump();
      check(edited.editor()).equals('Half typed');
      check(tester.testTextInput.isVisible).isFalse();

      await tester.tap(find.text('Cancel'));
      await tester.pump();
      await edited.open('fork');
      await edited.open('chat');
      await tester.pump();
      check(edited.editor()).isNull();
      await edited.edit();
      check(edited.editor()).equals('Original');
      await edited.refuse();
      await edited.close();
    });
  }

  for (final platform in [TargetPlatform.android, TargetPlatform.iOS]) {
    testWidgets("Edit in the message's menu takes the keyboard, at the end of "
        'the words', (tester) async {
      PlatformUiCapabilities.debugPlatformOverride = platform;
      addTearDown(PlatformUiCapabilities.resetDebugOverrides);
      final edited = await _Edited.waiting(
        tester,
        box: const TextField(key: Key('box')),
      );
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      // The message box had the keyboard: the menu gives it back as it closes.
      final box = find.byKey(const Key('box'));
      for (final inBox in [false, true]) {
        if (inBox) await tester.showKeyboard(box);
        await tester.pump();
        final press = await tester.startGesture(
          tester.getCenter(
            find.byKey(const Key('user-message-bubble-surface')).last,
          ),
        );
        await tester.pump(const Duration(milliseconds: 200));
        await tester.pump(const Duration(seconds: 1));
        await tester.pumpAndSettle();
        await press.up();
        await tester.pumpAndSettle();
        await tester.tap(find.text('Edit'));
        await tester.pumpAndSettle();
        final field = tester.state<EditableTextState>(
          find.descendant(
            of: find.byType(UserMessageBubble),
            matching: find.byType(EditableText),
          ),
        );
        check(field.widget.focusNode.hasPrimaryFocus).isTrue();
        check(tester.testTextInput.isVisible).isTrue();
        check(field.textEditingValue.selection).equals(
          const TextSelection.collapsed(offset: 'Original'.length),
        );
        await tester.tap(find.text('Cancel'));
        await tester.pumpAndSettle();
      }
      await edited.refuse();
      await edited.close();
    }, variant: TargetPlatformVariant.only(platform));
  }

  for (final (early, words) in [
    (true, 'Edited, and more'),
    (false, 'Edited, and more'),
    (false, 'Original'),
  ]) {
    testWidgets('"$words", typed ${early ? 'before' : 'after'} an edit is '
        'refused, is what is there on coming back', (tester) async {
      final edited = await _Edited.waiting(tester);
      Future<void> typeOn() async {
        await tester.enterText(find.byType(AdaptiveTextField), words);
        await tester.pump();
      }

      if (early) await typeOn();
      await edited.refuse();
      if (!early) await typeOn();
      check(edited.editor()).equals(words);
      await edited.open('fork');
      await edited.open('chat');
      await tester.pump();
      check(edited.editor()).equals(words);
      await edited.close();
    });
  }

  testWidgets('a half-typed edit that left the screen is there again, and is '
      'sent from there', (tester) async {
    final edited = await _Edited.waiting(tester);
    await tester.tap(find.text('Cancel'));
    await tester.pump();
    await edited.edit();
    await tester.enterText(find.byType(AdaptiveTextField), 'Half typed');
    // As scrolled far away: the row is gone, the chat is not.
    final shown = edited.container.read(chatMessagesProvider);
    edited.container.read(chatMessagesProvider.notifier).setMessages(const []);
    await tester.pump();
    edited.container.read(chatMessagesProvider.notifier).setMessages(shown);
    await tester.pump();
    await tester.pump();
    check(edited.editor()).equals('Half typed');
    await tester.tap(find.text('Send'));
    await tester.pump();
    check(edited.container.read(unsentEditsProvider).map((e) => e.words))
        .deepEquals(['Half typed']);
    await edited.refuse();
    check(edited.editor()).equals('Half typed');
    await edited.close();
  });

  // The words of a chat on this device are no session's.
  for (final (session, kind, stays) in [
    ('LibreChat', ChatStorageKind.libreChat, false),
    ('LibreChat', ChatStorageKind.directLocal, true),
    ('Open WebUI', ChatStorageKind.openWebUi, false),
    ('Open WebUI', ChatStorageKind.directLocal, true),
  ]) {
    testWidgets('an edit refused in a ${kind.name} chat ${stays ? 'outlives' : ''
        'is gone with'} the $session session', (tester) async {
      final edited = await _Edited.waiting(
        tester,
        libreChat: session == 'LibreChat',
        kind: kind,
      );
      await edited.refuse();
      check(edited.editor()).equals('Edited');
      edited.container
          .read(
            (session == 'LibreChat' ? edited.session : edited.epoch).notifier,
          )
          .another();
      await tester.pump();
      await tester.pump();
      check(edited.container.read(unsentEditsProvider)).length
          .equals(stays ? 1 : 0);
      check(edited.editor()).equals(stays ? 'Edited' : null);
      await edited.close();
    });
  }

  // A sign-out closes a temporary chat an account has answered in.
  for (final (answeredBy, stays) in [
    ([null, kDirectTransport], false),
    ([kDirectTransport], true),
  ]) {
    testWidgets('an edit refused in a temporary chat answered by '
        '${answeredBy.map((by) => by ?? 'the account').join(', then ')} '
        '${stays ? 'outlives' : 'is gone with'} the session', (tester) async {
      final edited = await _Edited.waiting(
        tester,
        kind: null,
        answeredBy: answeredBy,
      );
      await edited.refuse();
      check(edited.editor()).equals('Edited');
      edited.container.read(edited.epoch.notifier).another();
      await tester.pump();
      check(edited.container.read(unsentEditsProvider)).length
          .equals(stays ? 1 : 0);
      await edited.close();
    });
  }

  testWidgets('an edit on its way is not saved again, and keeps its words',
      (tester) async {
    final edited = await _Edited.waiting(tester);
    await tester.enterText(find.byType(AdaptiveTextField), 'Edited twice');
    await tester.tap(find.text('Send'));
    await tester.pump();
    check(edited.container.read(unsentEditsProvider).map((edit) => edit.words))
        .deepEquals(['Edited']);

    // Left and opened again, the message is edited from those words.
    await edited.open(null);
    await edited.open('chat');
    await edited.edit();
    check(edited.editor()).equals('Edited');
    await tester.tap(find.text('Send'));
    await tester.pump();
    check(edited.container.read(unsentEditsProvider)).length.equals(1);

    await edited.refuse();
    check(edited.editor()).equals('Edited');
    // Refused, it can be saved again.
    await tester.enterText(find.byType(AdaptiveTextField), 'Edited again');
    await tester.tap(find.text('Send'));
    await tester.pump();
    check(edited.container.read(unsentEditsProvider).map((edit) => edit.words))
        .deepEquals(['Edited again']);
    await tester.pump();
    await edited.close();
  });

  testWidgets('a cancelled edit is not sent, and its end leaves a later '
      'editor alone', (tester) async {
    final edited = await _Edited.waiting(tester, answers: true);
    var cut = false;
    edited.container.listen(
      chatMessagesProvider,
      (_, messages) => cut |= messages.isEmpty,
    );
    await tester.tap(find.text('Cancel'));
    await tester.pump();
    await edited.edit();
    await tester.enterText(find.byType(AdaptiveTextField), 'Later words');
    await edited.refuse();
    check(cut).isFalse();
    check(edited.editor()).equals('Later words');
    await edited.close();
  });

  // Whatever refuses it: here, that no model is selected, or that the
  // question's document is only on this device.
  for (final (why, model, says) in [
    ('', null, null),
    (
      ', and says why its file is refused',
      const Model(id: 'server-model', name: 'Server model'),
      "tides.txt can't go with an edit to this model. "
          'Send a new message with the file attached.',
    ),
  ]) {
    testWidgets('an edit that is not sent keeps its editor open with its words'
        '$why', (tester) async {
    final container = ProviderContainer(
      overrides: [
        activeConversationProvider.overrideWith(_ActiveConversation.new),
        selectedModelProvider.overrideWithValue(model),
        reviewerModeProvider.overrideWithValue(false),
        apiServiceProvider.overrideWithValue(model == null ? null : _Server()),
        if (model != null) isAuthenticatedProvider2.overrideWithValue(true),
        ...openWebUiStorageOpenOverrides(),
        socketServiceProvider.overrideWithValue(null),
      ],
    );
    final question = ChatMessage(
      id: 'user-1',
      role: 'user',
      content: 'Original prompt',
      timestamp: DateTime.utc(2026, 9, 30),
      attachmentIds: model == null ? null : const ['direct-local:tides'],
      files: model == null
          ? null
          : const [
              {
                'type': 'file',
                'url': 'direct-local:tides',
                'name': 'tides.txt',
              },
            ],
    );
    container
        .read(activeConversationProvider.notifier)
        .set(
          withChatStorageProvenance(
            Conversation(
              id: 'device-chat',
              title: 'Tides',
              createdAt: DateTime.utc(2026, 9, 30),
              updatedAt: DateTime.utc(2026, 9, 30),
              messages: [question],
            ),
            model == null
                ? ChatStorageKind.directLocal
                : ChatStorageKind.openWebUi,
          ),
        );
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: AppTheme.light(TweakcnThemes.t3Chat),
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: const Scaffold(body: _Transcript()),
        ),
      ),
    );
    await tester.pump();
    await tester
        .widget<ConduitContextMenu>(find.byType(ConduitContextMenu).first)
        .actions
        .first
        .onSelected();
    await tester.pump();
    await tester.enterText(find.byType(AdaptiveTextField), 'Edited prompt');
    await tester.tap(find.text('Send'));
    await tester.pump();
    await tester.pump();
    await tester.pump();

    check(container.read(chatMessagesProvider).map((m) => m.content))
        .deepEquals(['Original prompt']);
    check(find.text('Edited prompt').evaluate()).length.equals(1);
    if (says != null) check(find.text(says).evaluate()).length.equals(1);

    await tester.pumpWidget(const SizedBox.shrink());
    container.dispose();
    await tester.pump(const Duration(seconds: 10));
    });
  }

  for (final (what, session, takes) in [
    ('and can be edited again', 'session', true),
    ('and comes back where Hermes refuses it then', 'session', false),
    ('and what is typed in it before Hermes has it stays', null, true),
    ('and what is typed in it stays where it comes back', null, false),
  ]) {
    testWidgets('an edit in a Hermes chat is an ordinary question once its answer '
        'is shown, $what', (tester) async {
      PreferencesStore.debugOverride(InMemoryKeyValueStore());
      addTearDown(PreferencesStore.debugReset);
      final server = _Gateway(session: session);
      final e = await _Edited.waiting(
        tester,
        // The question keeps its id, and so its row.
        reusesRows: true,
        answers: true,
        answeredBy: const [kHermesTransport],
        server: server,
      );
      Future<void> frames() async {
        for (var i = 0; i < 12; i++) {
          await tester.pump(const Duration(milliseconds: 16));
        }
      }

      check(e.editor()).equals('Edited');
      e.hydration.complete();
      await frames();
      final messages = e.container.read(chatMessagesProvider);
      check(messages.map((it) => it.content)).deepEquals(['Edited', '']);
      check(e.editor()).isNull();
      check(find.text('Edited').evaluate()).isNotEmpty();

      if (session == null) {
        final edits = e.container.read(unsentEditsProvider);
        final first = edits.single;
        // Given up, an editor opened now leaves the edit before it alone.
        await e.edit();
        await tester.tap(find.text('Cancel'));
        await frames();
        check(first.cancelled).isFalse();
        check(e.container.read(unsentEditsProvider)).deepEquals([first]);

        await e.edit();
        await tester.enterText(find.byType(AdaptiveTextField), 'Edited twice');
        // It can't be sent yet: Save waits, and the words with it.
        await tester.tap(find.text('Save'));
        await frames();
        check(e.editor()).equals('Edited twice');
        if (takes) {
          server.made.complete('session');
        } else {
          server.made.completeError(StateError('No.'));
        }
        await frames();
        check(e.editor()).equals('Edited twice');
        check(e.container.read(chatMessagesProvider).first.content)
            .equals(takes ? 'Edited' : 'Original');

        server.answer.complete();
        if (!takes) server.made = Completer()..complete('session');
        await frames();
        check(e.editor()).equals('Edited twice');
        await tester.tap(find.text('Save'));
        await frames();
        await frames();
        check(e.container.read(chatMessagesProvider).first.content)
            .equals('Edited twice');
        check(e.editor()).isNull();
        server.events
          ..add(const HermesTokenDelta('At seven.'))
          ..add(const HermesRunDone());
        await frames();
        final answer = e.container.read(chatMessagesProvider).last;
        check(answer.content).equals('At seven.');
        check(answer.isStreaming).isFalse();
        await e.close();
        return;
      }
      if (!takes) {
        server.answer.completeError(StateError('No.'));
        await frames();
        check(
          e.container.read(chatMessagesProvider).map((it) => it.content),
        ).deepEquals(['Original', 'Answer 0']);
        check(e.editor()).equals('Edited');
        check(find.textContaining('Hermes has a problem').evaluate()).isNotEmpty();
        await e.close();
        return;
      }
      server.answer.complete();
      server.events.add(const HermesTokenDelta('At six.'));
      await frames();
      check(e.container.read(chatMessagesProvider).last.isStreaming).isTrue();
      // Hermes has it: it can be edited once more while the answer is written.
      check(e.container.read(unsentEditsProvider)).isEmpty();
      final before = tester.getRect(find.byType(UserMessageBubble));
      server.events.add(const HermesRunDone());
      server.events.close().ignore();
      await frames();
      check(tester.getRect(find.byType(UserMessageBubble))).equals(before);
      check(e.editor()).isNull();
      await e.close();
    });
  }
}
