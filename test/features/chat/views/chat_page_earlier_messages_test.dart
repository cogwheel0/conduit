/// The chat page asks before what a temporary chat told a Direct model goes to
/// the account's server, wherever a turn is asked for by hand.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io' show File;
import 'dart:typed_data';

import 'package:conduit/features/chat/views/chat_page.dart';
import 'package:conduit/features/chat/voice_call/presentation/voice_call_launcher.dart';
import 'package:conduit/features/chat/widgets/earlier_messages_question.dart';
import 'package:conduit/features/chat/widgets/modern_chat_input.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:conduit/shared/utils/conversation_context_menu.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:conduit_core/auth/messages_on_their_way.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/composer/composer_draft_context.dart';
import 'package:conduit_core/features/chat/providers/context_attachments_provider.dart';
import 'package:conduit_core/features/chat/providers/attached_files_provider.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/services/chat_draft_queue.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_api_service.dart';
import 'package:conduit_core/features/tools/providers/tools_providers.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/folder.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/tool.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/sync/pull_sync.dart';
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/optimized_storage_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/testing.dart';
import 'package:dio/dio.dart';
import 'package:drift/drift.dart' show DatabaseConnection;
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

const _model = Model(id: 'harbor', name: 'Harbor');
const _home = ServerConfig(
  id: 'home',
  name: 'Home',
  url: 'https://home.example.test',
);
const _chatId = 'local:6f1c4b1e-1d7a-4c49-9a8d-6a1f3e2b9c10';

/// Answers every question at once, and keeps what it was asked.
final class _Server implements HttpClientAdapter {
  final asked = <List<Object?>>[];
  bool savesChats = false;
  Completer<void>? holdSave;

  /// Whether it fails at the account's settings, which a yes waits for.
  bool failsSettings = false;

  /// Whether it is at its https address only.
  bool httpsOnly = false;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    if (httpsOnly && options.path == '/api/v1/auths/') {
      return ResponseBody.fromString(
        '',
        307,
        headers: {
          'location': ['${options.uri.replace(scheme: 'https')}'],
        },
      );
    }
    Object body = const <String, dynamic>{};
    if (options.path == '/api/chat/completions') {
      final request = jsonDecode(jsonEncode(options.data)) as Map;
      asked.add([
        for (final message in request['messages'] as List)
          (message as Map)['content'],
      ]);
      body = const {
        'choices': [
          {
            'message': {'content': 'Low at six.'},
          },
        ],
      };
    }
    if (options.path == '/api/v1/chats/new') {
      body = const {
        'id': 'server-chat',
        'user_id': 'me',
        'title': 'High tide?',
        'chat': <String, dynamic>{},
        'created_at': 1767225600,
        'updated_at': 1767225600,
      };
    }
    if (options.path == '/api/v1/users/user/settings') {
      if (failsSettings) {
        throw DioException.connectionError(
          requestOptions: options,
          reason: 'No route to the harbor',
        );
      }
      body = const {'ui': <String, dynamic>{}};
    }
    if (options.path == '/api/v1/chats/new') await holdSave?.future;
    final refused = options.path == '/api/v1/chats/new' && !savesChats;
    return ResponseBody.fromString(
      jsonEncode(body),
      refused ? 500 : 200,
      headers: {
        Headers.contentTypeHeader: ['application/json; charset=utf-8'],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

/// Nothing is pulled: a pull still out would hold the test's database.
class _Sync extends SyncEngine {
  @override
  Future<PullResult?> requestPull({required String reason}) async => null;
}

class _Conversations extends Conversations {
  @override
  Future<List<Conversation>> build() async => const [];
}

class _Models extends Models {
  _Models([this.more]);
  final Model? more;

  @override
  Future<List<Model>> build() async => [_model, ?more];
}

final _heronLarge = hermesDesktopModel(
  modelId: 'heron',
  name: 'Heron Large',
  provider: 'marsh',
);

class _Folders extends Folders {
  @override
  Future<List<Folder>> build() async => const [];
}

class _Tools extends ToolsList {
  @override
  Future<List<Tool>> build() async => const [];
}

/// The message box's files, one of them uploaded.
class _Tray extends AttachedFilesNotifier {
  @override
  List<FileUploadState> build() => [
    FileUploadState(
      file: File('/tides/chart.txt'),
      fileName: 'chart.txt',
      fileSize: 1,
      progress: 1,
      status: FileUploadStatus.completed,
      fileId: 'chart',
    ),
  ];
}

class _Storage extends Fake implements OptimizedStorageService {
  @override
  Future<Model?> getLocalDefaultModel() async => null;

  @override
  Future<void> saveLocalDefaultModel(Model? model) async {}
}

/// Starts a call as far as the question and the handover go.
class _Calls implements VoiceCallLauncher {
  _Calls(this.ref);
  final Ref ref;
  static int started = 0;

  @override
  Future<void> launch({
    required bool startNewConversation,
    EarlierMessagesYes? agreed,
    Object? asked,
    bool byAssistant = false,
  }) async {
    requireEarlierMessagesSent(ref, agreed);
    // As a call does once it listens.
    takeAgreedEarlierMessages(ref, agreed);
    started++;
  }
}

HermesConfig _heron(HermesBackendMode mode) => HermesConfig(
  enabled: true,
  mode: mode,
  baseUrl: 'https://heron.example.test',
  apiKey: 'key',
  name: 'Heron',
);

class _Heron extends HermesConfigController {
  _Heron(this.mode);
  final HermesBackendMode mode;

  @override
  HermesConfig build() => _heron(mode);
}

void main() {
  late _Server server;

  /// The account, at the address in use.
  late ServerConfig home;
  late ProviderContainer container;
  final en = lookupAppLocalizations(const Locale('en'));

  /// A cursor or a pulse can go on for ever: two seconds do for the rest.
  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 40; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
  }

  Future<void> mount(
    WidgetTester tester, {
    bool enforced = false,
    bool file = false,
    bool mayHaveOne = true,
    List<String>? sentByQueue,
    HermesBackendMode? hermes,
    bool httpsOnly = false,
  }) async {
    tester.view.physicalSize = const Size(400, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.android;
    addTearDown(() => PlatformUiCapabilities.debugPlatformOverride = null);
    server = _Server()..httpsOnly = httpsOnly;
    home = httpsOnly ? _home.copyWith(url: 'http://home.example.test') : _home;
    _Calls.started = 0;
    final api = ApiService(serverConfig: home, workerManager: WorkerManager());
    api.dio
      ..httpClientAdapter = server
      ..interceptors.clear();
    final database = AppDatabase(
      DatabaseConnection(
        NativeDatabase.memory(),
        closeStreamsSynchronously: true,
      ),
    );
    // Not waited for: what Save Chat set going waits on the test's clock,
    // which has stopped by then.
    addTearDown(() => unawaited(database.close()));
    container = ProviderContainer(
      overrides: [
        ...openWebUiStorageOpenOverrides(database: database),
        apiServiceProvider.overrideWithValue(api),
        socketServiceProvider.overrideWithValue(null),
        activeServerProvider.overrideWith((_) async => home),
        serverConfigsProvider.overrideWith((_) async => [home]),
        isAuthenticatedProvider2.overrideWithValue(true),
        messagesOnTheirWayProvider.overrideWithValue(
          MessagesOnTheirWay(pause: (_) => Completer<void>().future),
        ),
        reviewerModeProvider.overrideWithValue(false),
        if (httpsOnly) temporaryChatNeedsSocketProvider.overrideWithValue(true),
        temporaryChatEnforcedProvider.overrideWithValue(enforced),
        temporaryChatAllowedProvider.overrideWithValue(mayHaveOne),
        optimizedStorageServiceProvider.overrideWithValue(_Storage()),
        syncEngineProvider.overrideWith(_Sync.new),
        conversationsProvider.overrideWith(_Conversations.new),
        modelsProvider.overrideWith(
          () => _Models(hermes == null ? null : _heronLarge),
        ),
        foldersProvider.overrideWith(_Folders.new),
        toolsListProvider.overrideWith(_Tools.new),
        voiceCallLauncherProvider.overrideWith(_Calls.new),
        if (file) attachedFilesProvider.overrideWith(_Tray.new),
        if (hermes != null) ...[
          hermesConfigProvider.overrideWith(() => _Heron(hermes)),
          hermesApiServiceProvider.overrideWithValue(
            HermesApiService(config: _heron(hermes), dio: Dio()),
          ),
        ],
        if (sentByQueue != null)
          chatDraftQueueSendProvider.overrideWithValue((
            ref,
            text,
            fileIds, {
            required attachmentStates,
            toolIds,
            contextAttachments,
            onAssistantPlaceholderCreated,
            onCommitted,
            agreed,
            askedBy,
            kept,
          }) async {
            requireEarlierMessagesSent(ref, agreed);
            sentByQueue.add(text);
            onCommitted?.call();
          }),
        currentUserProvider2.overrideWithValue(
          const User(
            id: 'me',
            username: 'me',
            email: 'me@example.test',
            role: 'user',
          ),
        ),
      ],
    );
    addTearDown(container.dispose);
    await container.read(activeServerProvider.future);
    await container.read(serverConfigsProvider.future);
    container
        .read(openWebUiCertifiedDatabaseServerProvider.notifier)
        .set(_home.id);
    final originalErrorWidgetBuilder = ErrorWidget.builder;
    final originalFlutterErrorOnError = FlutterError.onError;
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      ErrorWidget.builder = originalErrorWidgetBuilder;
      FlutterError.onError = originalFlutterErrorOnError;
    });
    container
        .read(activeConversationProvider.notifier)
        .set(
          Conversation(
            id: _chatId,
            title: 'Tides',
            createdAt: DateTime.utc(2026),
            updatedAt: DateTime.utc(2026),
            model: 'direct:reef:reef',
            metadata: const {'backend': 'direct', 'directProfileId': 'reef'},
            messages: [
              ChatMessage(
                id: 'q1',
                role: 'user',
                content: 'High tide?',
                timestamp: DateTime.utc(2026),
              ),
              ChatMessage(
                id: 'a1',
                role: 'assistant',
                content: 'At noon.',
                model: 'direct:reef:reef',
                timestamp: DateTime.utc(2026),
                metadata: const {'transport': 'direct', 'parentId': 'q1'},
              ),
            ],
          ),
        );
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: AppTheme.light(TweakcnThemes.t3Chat),
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: const ChatPage(),
        ),
      ),
    );
    await settle(tester);
    container.read(isManualModelSelectionProvider.notifier).set(true);
    container.read(selectedModelProvider.notifier).set(_model);
    await settle(tester);
  }

  String chat() => container.read(activeConversationProvider)!.id;
  List<String> said() => [
    for (final message in container.read(chatMessagesProvider))
      // A regenerated answer stays as a version, which is not shown.
      if (message.metadata?['archivedVariant'] != true) message.content.trim(),
  ];
  final field = find.descendant(
    of: find.byType(ModernChatInput),
    matching: find.byType(EditableText),
  );
  String typed(WidgetTester tester) =>
      tester.widget<EditableText>(field).controller.text;
  final regenerate = find.byWidgetPredicate(
    (widget) => widget is Tooltip && widget.message == en.regenerate,
  );
  final question = find.text(en.earlierMessagesTitle('Home'));

  Future<void> answer(WidgetTester tester, String button) async {
    expect(question, findsOneWidget);
    await tester.tap(find.text(button).last);
    await settle(tester);
    expect(question, findsNothing);
  }

  Future<void> send(WidgetTester tester) async {
    await tester.tap(find.byKey(const ValueKey('primary-btn-send')));
    await settle(tester);
  }

  testWidgets('Send asks first: a no leaves the chat and the words, a yes goes '
      'on with everything said, the tools and the terminal', (tester) async {
    await mount(tester);
    // The app's own rules for a model's tools and terminal.
    container
      ..listen(modelToolsAutoSelectionProvider, (_, _) {})
      ..listen(modelTerminalAutoSelectionProvider, (_, _) {});
    await settle(tester);
    container.read(selectedToolIdsProvider.notifier).set(['tide-tables']);
    container.read(selectedTerminalIdProvider.notifier).set('pier');
    await tester.enterText(field, 'Low tide?');
    await settle(tester);
    await send(tester);
    expect(
      find.text(
        '${en.earlierMessagesMessage('Harbor', 'Home')} '
        '${en.earlierMessagesStaysTemporary}',
      ),
      findsOneWidget,
    );
    await answer(tester, en.cancel);
    expect(server.asked, isEmpty);
    expect(chat(), _chatId);
    expect(said(), ['High tide?', 'At noon.']);
    expect(typed(tester), 'Low tide?');

    await send(tester);
    await answer(tester, en.send);
    expect(server.asked, [
      ['High tide?', 'At noon.', 'Low tide?'],
    ]);
    expect(chat(), isNot(_chatId));
    expect(said(), ['High tide?', 'At noon.', 'Low tide?', 'Low at six.']);
    expect(typed(tester), isEmpty);
    expect(container.read(selectedToolIdsProvider), ['tide-tables']);
    expect(container.read(selectedTerminalIdProvider), 'pier');

    // All of it has been there now.
    await tester.enterText(field, 'And neap?');
    await settle(tester);
    await send(tester);
    expect(question, findsNothing);
    expect(server.asked, hasLength(2));
  });

  for (final mode in HermesBackendMode.values) {
    testWidgets('the question before a message goes to Hermes says what it '
        'keeps, and what goes along (${mode.name})', (tester) async {
      await mount(tester, hermes: mode);
      container.read(selectedModelProvider.notifier).set(_heronLarge);
      await tester.enterText(field, 'Low tide?');
      await settle(tester);
      await send(tester);

      final alone = mode == HermesBackendMode.desktopGateway;
      expect(
        find.text(
          alone
              ? en.hermesKeepsTitle('Heron')
              : en.earlierMessagesTitle('Heron'),
        ),
        findsOneWidget,
      );
      expect(
        find.text(
          [
            if (!alone) ...[
              en.earlierMessagesMessage('Heron Large', 'Heron'),
              en.earlierMessagesStaysTemporary,
            ],
            en.hermesKeepsMessage,
          ].join(' '),
        ),
        findsOneWidget,
      );
      await tester.tap(find.text(en.cancel).last);
      await settle(tester);
      expect(typed(tester), 'Low tide?');
    });
  }

  testWidgets('what is in the message box stays there when something else '
      'takes the chat along', (tester) async {
    await mount(tester, enforced: true, file: true);
    await tester.enterText(field, 'Half a thought');
    await settle(tester);
    await tester.tap(regenerate);
    await settle(tester);
    // Every chat of this account is temporary: that goes without saying.
    expect(
      find.text(en.earlierMessagesMessage('Harbor', 'Home')),
      findsOneWidget,
    );
    await answer(tester, en.cancel);
    expect(said(), ['High tide?', 'At noon.']);
    expect(chat(), _chatId);

    await tester.tap(regenerate);
    await settle(tester);
    await answer(tester, en.send);
    expect(server.asked, [
      ['High tide?'],
    ]);
    expect(said(), ['High tide?', 'Low at six.']);
    expect(chat(), isNot(_chatId));
    expect(typed(tester), 'Half a thought');
    expect(container.read(attachedFilesProvider).single.fileId, 'chart');
  });

  testWidgets('Edit asks: a no opens the editor with its words again, a yes '
      'sends them', (tester) async {
    await mount(tester);
    final editor = find.descendant(
      of: find.byType(AdaptiveTextField),
      matching: find.byType(EditableText),
    );
    await tester
        .widget<ConduitContextMenu>(find.byType(ConduitContextMenu).first)
        .actions
        .first
        .onSelected();
    await settle(tester);
    await tester.enterText(editor.first, 'Spring tide?');
    await tester.tap(find.text(en.save));
    await settle(tester);
    // The session does not end under what is asked about.
    expect(container.read(messagesOnTheirWayProvider).sent, isNotNull);
    await answer(tester, en.cancel);
    expect(container.read(messagesOnTheirWayProvider).sent, isNull);
    expect(said(), ['High tide?', 'At noon.']);
    expect(
      tester.widget<EditableText>(editor.first).controller.text,
      'Spring tide?',
    );

    await tester.tap(find.text(en.save));
    await settle(tester);
    await answer(tester, en.send);
    expect(server.asked, [
      ['Spring tide?'],
    ]);
    expect(said(), ['Spring tide?', 'Low at six.']);
  });

  testWidgets('an account that may not have temporary chats is told so and not '
      'asked, wherever a turn is asked for', (tester) async {
    await mount(tester, mayHaveOne: false);
    Future<void> isTold() async {
      await settle(tester);
      expect(question, findsNothing);
      expect(find.text(en.temporaryChatCannotGoOn), findsOneWidget);
      ScaffoldMessenger.of(tester.element(field)).clearSnackBars();
      await settle(tester);
      expect(find.text(en.temporaryChatCannotGoOn), findsNothing);
    }

    await tester.tap(find.byKey(const ValueKey('primary-btn-voice-call')));
    await isTold();
    expect(_Calls.started, 0);
    await tester.tap(regenerate);
    await isTold();
    await tester.enterText(field, 'Low tide?');
    await settle(tester);
    await tester.tap(find.byKey(const ValueKey('primary-btn-send')));
    await isTold();
    expect(typed(tester), 'Low tide?');

    // A message that waited says it on its card.
    final messages = container.read(chatMessagesProvider.notifier);
    messages.updateMessageById('a1', (m) => m.copyWith(isStreaming: true));
    await tester.pump();
    container.read(chatDraftQueueProvider.notifier).enqueue('And neap?');
    messages.finishStreaming();
    await settle(tester);
    expect(find.text(en.temporaryChatCannotGoOn), findsOneWidget);
    expect(server.asked, isEmpty);
    expect(chat(), _chatId);
    expect(said(), ['High tide?', 'At noon.']);
  });

  testWidgets('a yes that meets the http address of a server at https only '
      'offers Use https', (tester) async {
    await mount(tester, httpsOnly: true);
    await tester.enterText(field, 'Low tide?');
    await settle(tester);
    await send(tester);
    await answer(tester, en.send);
    expect(find.text(en.queuedNeedsHttps), findsOneWidget);
    expect(find.text(en.serverTakesHttpsOnly), findsNothing);
    expect(server.asked, isEmpty);
    expect(typed(tester), 'Low tide?');

    // This test keeps no servers to change: that is said.
    await tester.tap(find.text(en.serverHttpsOfferAccept));
    await settle(tester);
    expect(find.text(en.errorMessage), findsOneWidget);
    expect(server.asked, isEmpty);
  });

  testWidgets('a call asks before it starts', (tester) async {
    await mount(tester);
    await tester.tap(find.byKey(const ValueKey('primary-btn-voice-call')));
    await settle(tester);
    await answer(tester, en.cancel);
    expect(_Calls.started, 0);
    expect(chat(), _chatId);
    await tester.tap(find.byKey(const ValueKey('primary-btn-voice-call')));
    await settle(tester);
    await answer(tester, en.send);
    expect(_Calls.started, 1);
    expect(chat(), isNot(_chatId));
  });

  testWidgets('a queued message waits for a yes to its own Send', (
    tester,
  ) async {
    await mount(tester);
    final messages = container.read(chatMessagesProvider.notifier);
    messages.updateMessageById('a1', (m) => m.copyWith(isStreaming: true));
    await tester.pump();
    expect(
      container.read(chatDraftQueueProvider.notifier).enqueue('Low tide?'),
      isNotNull,
    );
    messages.finishStreaming();
    await settle(tester);
    expect(server.asked, isEmpty);

    await tester.tap(find.byKey(const Key('chat-draft-queue-row')));
    await settle(tester);
    await tester.tap(find.byKey(const Key('chat-draft-queue-retry')));
    await settle(tester);
    await answer(tester, en.cancel);
    expect(server.asked, isEmpty);
    expect(
      container.read(activeChatDraftQueueProvider)?.drafts.single.text,
      'Low tide?',
    );

    await tester.tap(find.byKey(const Key('chat-draft-queue-retry')));
    await settle(tester);
    await answer(tester, en.send);
    expect(server.asked, [
      ['High tide?', 'At noon.', 'Low tide?'],
    ]);
    expect(container.read(activeChatDraftQueueProvider), isNull);
  });

  for (final yes in [false, true]) {
    testWidgets('Send Now on one of two queued messages asks, and a '
        '${yes ? 'yes sends just that one, the other after its answer' : 'no '
                  'leaves both as they were'}', (tester) async {
      await mount(tester);
      final messages = container.read(chatMessagesProvider.notifier);
      messages.updateMessageById('a1', (m) => m.copyWith(isStreaming: true));
      await tester.pump();
      final queue = container.read(chatDraftQueueProvider.notifier);
      expect(queue.enqueue('Low tide?'), isNotNull);
      final chosen = queue.enqueue('Spring tide?')!;
      await settle(tester);

      await tester.tap(find.byKey(const Key('chat-draft-queue-row')));
      await settle(tester);
      await tester.tap(find.byKey(Key('chat-draft-send-now-${chosen.id}')));
      await settle(tester);
      await answer(tester, yes ? en.send : en.cancel);
      if (!yes) {
        expect(server.asked, isEmpty);
        expect(
          container
              .read(activeChatDraftQueueProvider)
              ?.drafts
              .map((draft) => draft.text),
          ['Low tide?', 'Spring tide?'],
        );
        return;
      }
      expect(server.asked, [
        ['High tide?', 'At noon.', 'Spring tide?'],
        ['High tide?', 'At noon.', 'Spring tide?', 'Low at six.', 'Low tide?'],
      ]);
      expect(container.read(activeChatDraftQueueProvider), isNull);
    });
  }

  /// A message that waits for its Send, with the queue's sheet open.
  Future<void> waitingInSheet(WidgetTester tester, String words) async {
    final messages = container.read(chatMessagesProvider.notifier);
    messages.updateMessageById('a1', (m) => m.copyWith(isStreaming: true));
    await tester.pump();
    container.read(chatDraftQueueProvider.notifier).enqueue(words);
    messages.finishStreaming();
    await settle(tester);
    await tester.tap(find.byKey(const Key('chat-draft-queue-row')));
    await settle(tester);
  }

  final sheet = find.byKey(const Key('chat-draft-queue-sheet'));

  testWidgets('a queue that waits for a yes says in the app\'s words why', (
    tester,
  ) async {
    await mount(tester);
    await waitingInSheet(tester, 'Low tide?');
    final words = en.earlierMessagesMessage('Harbor', 'Home');
    expect(
      find.descendant(of: sheet, matching: find.text(words)),
      findsOneWidget,
    );
    expect(find.textContaining('Try again'), findsNothing);
  });

  testWidgets('what a yes from the queue\'s sheet then meets is said in the '
      'sheet, and nothing is sent', (tester) async {
    await mount(tester);
    await waitingInSheet(tester, 'Low tide?');
    server.failsSettings = true;
    await tester.tap(find.byKey(const Key('chat-draft-queue-retry')));
    await settle(tester);
    await answer(tester, en.send);
    expect(
      find.descendant(
        of: sheet,
        matching: find.byKey(const Key('chat-draft-queue-notice')),
      ),
      findsOneWidget,
    );
    expect(find.byType(SnackBar), findsNothing);
    expect(server.asked, isEmpty);
    expect(chat(), _chatId);

    // The next Send takes the words away, and goes on.
    server.failsSettings = false;
    await tester.tap(find.byKey(const Key('chat-draft-queue-retry')));
    await settle(tester);
    expect(find.byKey(const Key('chat-draft-queue-notice')), findsNothing);
    await answer(tester, en.send);
    expect(server.asked, hasLength(1));
  });

  testWidgets('a yes from the queue\'s sheet that meets the http address of a '
      'server at https only offers Use https in the sheet', (tester) async {
    await mount(tester, httpsOnly: true);
    await waitingInSheet(tester, 'Low tide?');
    Finder inSheet(String words) =>
        find.descendant(of: sheet, matching: find.text(words));
    Future<void> sendWithYes() async {
      await tester.tap(find.byKey(const Key('chat-draft-queue-retry')));
      await settle(tester);
      await answer(tester, en.send);
    }

    await sendWithYes();
    expect(inSheet(en.queuedNeedsHttps), findsOneWidget);
    expect(find.text(en.serverTakesHttpsOnly), findsNothing);

    // This test keeps no servers to change: that is said in the sheet, too.
    await tester.tap(inSheet(en.serverHttpsOfferAccept));
    await settle(tester);
    expect(inSheet(en.errorMessage), findsOneWidget);
    expect(inSheet(en.queuedNeedsHttps), findsNothing);
    expect(find.byType(SnackBar), findsNothing);

    // Offered again by the next Send, for as long as http is in use.
    await sendWithYes();
    expect(inSheet(en.errorMessage), findsNothing);
    expect(inSheet(en.serverHttpsOfferAccept), findsOneWidget);
    home = home.copyWith(url: 'https://home.example.test');
    container.invalidate(activeServerProvider);
    await settle(tester);
    expect(inSheet(en.queuedNeedsHttps), findsNothing);
    expect(inSheet(en.serverHttpsOfferAccept), findsNothing);
    expect(server.asked, isEmpty);
    expect(
      container
          .read(activeChatDraftQueueProvider)
          ?.drafts
          .map((draft) => draft.text),
      ['Low tide?'],
    );
  });

  testWidgets("a yes for one chat's queue lets nothing of another go that is "
      'open by then', (tester) async {
    final sent = <String>[];
    await mount(tester, sentByQueue: sent);
    final open = container.read(activeConversationProvider.notifier);
    final messages = container.read(chatMessagesProvider.notifier);
    final temporary = container.read(activeConversationProvider)!;
    // Its queue waits for the person after an answer that failed.
    final other = withChatStorageProvenance(
      temporary.copyWith(id: 'harbor-log', metadata: const {}),
      ChatStorageKind.openWebUi,
    );
    void pick() {
      container.read(isManualModelSelectionProvider.notifier).set(true);
      container.read(selectedModelProvider.notifier).set(_model);
    }

    open.set(other);
    pick();
    await tester.pump();
    messages.updateMessageById('a1', (m) => m.copyWith(isStreaming: true));
    await tester.pump();
    container.read(chatDraftQueueProvider.notifier).enqueue('Of another chat');
    messages.updateMessageById(
      'a1',
      (m) => m.copyWith(error: const ChatMessageError(content: 'No answer')),
    );
    messages.finishStreaming();
    await settle(tester);
    ChatDraftQueue? waits() => container.read(activeChatDraftQueueProvider);
    expect(waits()?.held, isTrue);

    open.set(temporary);
    pick();
    await settle(tester);
    await waitingInSheet(tester, 'Low tide?');
    await tester.tap(find.byKey(const Key('chat-draft-queue-retry')));
    await settle(tester);
    expect(question, findsOneWidget);
    open.set(other);
    pick();
    await settle(tester);
    await tester.tap(find.text(en.send).last);
    await settle(tester);

    expect(question, findsNothing);
    expect(sent, isEmpty);
    expect(waits()?.drafts.map((draft) => draft.text), ['Of another chat']);
    expect(waits()?.held, isTrue);
  });

  testWidgets(
    'where the page\'s own notices are hidden, it is told what to say '
    'and that a question comes',
    (tester) async {
      await mount(tester);
      final context = tester.element(find.byType(ChatPage));
      final told = <String>[];
      var asks = 0;
      Future<bool> run(Future<void> Function(EarlierMessagesYes?) turn) =>
          runAskingForEarlierMessages(
            context,
            container,
            turn,
            onAsk: () => asks++,
            tell: (message) {
              told.add(message);
              return true;
            },
          );

      expect(
        await run((_) async => throw const TemporaryChatCannotGoOnException()),
        isFalse,
      );
      expect(told, [en.temporaryChatCannotGoOn]);
      expect(asks, 0);

      server.failsSettings = true;
      final ran = run(
        (agreed) async => requireEarlierMessagesSent(container, agreed),
      );
      await settle(tester);
      expect(asks, 1);
      await answer(tester, en.send);
      expect(await ran, isFalse);
      expect(told, hasLength(2));
      expect(find.byType(SnackBar), findsNothing);
    },
  );

  for (final saved in [true, false]) {
    testWidgets('Save Chat ${saved ? 'takes along' : 'that fails keeps'} what '
        'is in the message box and what waits', (tester) async {
      await mount(tester, file: true);
      server.savesChats = saved;
      final messages = container.read(chatMessagesProvider.notifier);
      messages.updateMessageById('a1', (m) => m.copyWith(isStreaming: true));
      await tester.pump();
      container.read(chatDraftQueueProvider.notifier).enqueue('Low tide?');
      messages.finishStreaming();
      await settle(tester);
      container
          .read(contextAttachmentsProvider.notifier)
          .addWeb(
            displayName: 'Tide tables',
            content: 'Noon and six.',
            url: 'https://tides.example.test',
          );
      // The waiting message took the box's file: another one is in it.
      container.invalidate(attachedFilesProvider);
      await tester.enterText(field, 'Half a thought');
      await settle(tester);

      final held = server.holdSave = Completer<void>();
      await tester.tap(find.bySemanticsLabel(en.saveChat));
      await tester.pump(const Duration(milliseconds: 200));
      expect(find.text(en.saving), findsNothing);
      await settle(tester);
      await tester.pump(const Duration(seconds: 1));
      expect(find.text(en.saving), findsOneWidget);
      held.complete();
      await settle(tester);
      await tester.pump(const Duration(seconds: 1));
      await settle(tester);
      expect(find.text(en.saving), findsNothing);

      expect(chat(), saved ? 'server-chat' : _chatId);
      expect(typed(tester), 'Half a thought');
      expect(container.read(attachedFilesProvider), hasLength(1));
      expect(container.read(contextAttachmentsProvider), hasLength(1));
      expect(
        container.read(activeChatDraftQueueProvider)?.drafts.single.text,
        'Low tide?',
      );
      if (saved) {
        // Kept as a stored chat's draft from now on, not only shown.
        final draft = container.read(composerDraftContextProvider);
        expect(draft.temporary, isFalse);
        String? stored;
        unawaited(
          draft.store!
              .read(draft.scope, 'server-chat')
              .then((row) => stored = row),
        );
        await settle(tester);
        expect(stored, contains('Half a thought'));
      }
    });
  }
}
