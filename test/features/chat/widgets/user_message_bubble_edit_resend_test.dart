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
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:dio/dio.dart';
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

/// Hermes, whose saved secrets are read once [hydration] completes: an edit
/// for it waits until then, and is refused, since nothing sets it up.
class _Hermes extends HermesConfigController {
  _Hermes(this.hydration);

  final Future<void> hydration;

  @override
  HermesConfig build() => const HermesConfig();

  @override
  Future<void> waitForSecretsHydration() => hydration;
}

class _Epoch extends Notifier<Object> {
  @override
  Object build() => Object();

  void another() => state = Object();
}

/// Shows a bubble for every user message in the transcript, as the chat page
/// does, so resending an edit unmounts the bubble that started it.
class _Transcript extends ConsumerWidget {
  const _Transcript();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final messages = ref.watch(chatMessagesProvider);
    final chatId = ref.watch(activeConversationProvider)?.id;
    return Column(
      children: [
        for (final message in messages.where((m) => m.role == 'user'))
          UserMessageBubble(
            key: ValueKey('$chatId/${message.id}'),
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
  _Edited(this.tester);

  final WidgetTester tester;
  final hydration = Completer<void>();
  final epoch = NotifierProvider<_Epoch, Object>(_Epoch.new);
  late final container = ProviderContainer(
    overrides: [
      activeConversationProvider.overrideWith(_ActiveConversation.new),
      selectedModelProvider.overrideWithValue(hermesSyntheticModel()),
      hermesConfigProvider.overrideWith(() => _Hermes(hydration.future)),
      hermesApiServiceProvider.overrideWithValue(null),
      openWebUiAuthSessionEpochProvider.overrideWith(
        (ref) => ref.watch(epoch),
      ),
      reviewerModeProvider.overrideWithValue(false),
      apiServiceProvider.overrideWithValue(null),
      socketServiceProvider.overrideWithValue(null),
    ],
  );

  static Future<_Edited> waiting(WidgetTester tester) async {
    final edited = _Edited(tester);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: edited.container,
        child: MaterialApp(
          theme: AppTheme.light(TweakcnThemes.t3Chat),
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: const Scaffold(body: _Transcript()),
        ),
      ),
    );
    await edited.open('chat');
    await tester
        .widget<ConduitContextMenu>(find.byType(ConduitContextMenu))
        .actions
        .first
        .onSelected();
    await tester.pump();
    await tester.enterText(find.byType(AdaptiveTextField), 'Edited');
    await tester.tap(find.text('Save'));
    await tester.pump();
    return edited;
  }

  Future<void> open(String? id) async {
    container
        .read(activeConversationProvider.notifier)
        .set(
          id == null
              ? null
              : withChatStorageProvenance(
                  Conversation(
                    id: id,
                    title: 'Tides',
                    createdAt: DateTime.utc(2026, 9, 30),
                    updatedAt: DateTime.utc(2026, 9, 30),
                    messages: [
                      ChatMessage(
                        id: 'user-1',
                        role: 'user',
                        content: 'Original',
                        timestamp: DateTime.utc(2026, 9, 30),
                      ),
                    ],
                  ),
                  ChatStorageKind.directLocal,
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
      gate.release.complete();
      await tester.runAsync(() => ended.future);
      await tester.pump();
      await tester.pump();
      if (full) {
        check(container.read(chatMessagesProvider).map((m) => m.content))
            .deepEquals(['Original prompt', 'Original answer']);
        check(
          tester.widget<EditableText>(find.byType(EditableText)).controller.text,
        ).equals('Edited prompt');
        final l10n = AppLocalizations.of(
          tester.element(find.byType(_Transcript)),
        )!;
        check(find.text(l10n.errorMessage).evaluate()).isNotEmpty();
        check(container.read(unsentEditsProvider)).isEmpty();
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
      final edited = await _Edited.waiting(tester);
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
      // Shown once: what was typed stays while its bubble does.
      check(edited.editor()).equals(open == 'chat' ? null : back);
      check(edited.container.read(unsentEditsProvider)).isEmpty();

      await tester.pumpWidget(const SizedBox.shrink());
      edited.container.dispose();
      await tester.pump(const Duration(seconds: 10));
    });
  }

  // Whatever refuses it: here, that no model is selected.
  testWidgets('an edit that is not sent keeps its editor open with its words',
      (tester) async {
    final container = ProviderContainer(
      overrides: [
        activeConversationProvider.overrideWith(_ActiveConversation.new),
        selectedModelProvider.overrideWithValue(null),
        reviewerModeProvider.overrideWithValue(false),
        apiServiceProvider.overrideWithValue(null),
        socketServiceProvider.overrideWithValue(null),
      ],
    );
    final question = ChatMessage(
      id: 'user-1',
      role: 'user',
      content: 'Original prompt',
      timestamp: DateTime.utc(2026, 9, 30),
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
            ChatStorageKind.directLocal,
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
        .widget<ConduitContextMenu>(find.byType(ConduitContextMenu))
        .actions
        .first
        .onSelected();
    await tester.pump();
    await tester.enterText(find.byType(AdaptiveTextField), 'Edited prompt');
    await tester.tap(find.text('Save'));
    await tester.pump();
    await tester.pump();
    await tester.pump();

    check(container.read(chatMessagesProvider).map((m) => m.content))
        .deepEquals(['Original prompt']);
    check(find.text('Edited prompt').evaluate()).length.equals(1);

    await tester.pumpWidget(const SizedBox.shrink());
    container.dispose();
    await tester.pump(const Duration(seconds: 10));
  });
}
