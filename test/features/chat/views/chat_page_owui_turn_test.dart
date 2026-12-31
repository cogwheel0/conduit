/// Whole Open WebUI turns on the chat page, over the real socket class, outbox
/// and sync, against a server in memory. It sends an answer's events in the
/// order Open WebUI does (`utils/middleware.py`): the numbered pieces, "done"
/// with the whole output, the suggestions, the title, the tags. How long each
/// takes, and what a read of the chat finds, a seed decides.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit/features/chat/views/chat_page.dart';
import 'package:conduit/features/chat/widgets/chat_timeline_viewport.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/providers/remap_route_sync_provider.dart';
import 'package:conduit_core/features/chat/services/request_completion_runner.dart';
import 'package:conduit_core/features/direct_connections/models/direct_connection_profile.dart';
import 'package:conduit_core/features/direct_connections/providers/direct_connection_providers.dart';
import 'package:conduit_core/features/tools/providers/tools_providers.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/folder.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/server_user_settings.dart';
import 'package:conduit_core/models/tool.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/connectivity_service.dart'
    show isOnlineProvider;
import 'package:conduit_core/services/optimized_storage_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:conduit_core/sync/request_completion_runner_provider.dart';
import 'package:drift/drift.dart' show DatabaseConnection, driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/services/socket_service.dart';
import 'package:conduit_core/testing.dart';
import 'package:dio/dio.dart';

import '../../../support/native_database.dart';
import '../../../support/temporary_folder.dart';

class _Storage extends Fake implements OptimizedStorageService {
  @override
  Future<Model?> getLocalDefaultModel() async => null;
  @override
  Future<void> saveLocalDefaultModel(Model? model) async {}
}

class _Pers extends PersonalizationSettings {
  @override
  Future<ServerUserSettings> build() async => const ServerUserSettings();
}

class _NoProfiles extends DirectConnectionProfilesController {
  @override
  Future<List<DirectConnectionProfile>> build() async => const [];
}

class _Folders extends Folders {
  @override
  Future<List<Folder>> build() async => const [];
}

class _Tools extends ToolsList {
  @override
  Future<List<Tool>> build() async => const [];
}

class _Selected extends SelectedModel {
  @override
  Model? build() => const Model(id: 'alpha', name: 'Alpha');
}

class _Models extends Models {
  @override
  Future<List<Model>> build() async => const [
    Model(id: 'alpha', name: 'Alpha'),
  ];
}

class _Active extends ActiveConversationNotifier {
  @override
  Conversation? build() => null;
}

/// The app's own socket class, connected to [_Server], which hands it its
/// events as they come off the wire.
class _Socket extends SocketService {
  _Socket({String url = 'https://page.example.test'})
    : super(
        serverConfig: ServerConfig(id: 'p', name: 'p', url: url),
      );

  final _gaps = <SocketReplayGapCallback>{};

  /// As when more events came than the socket could hold.
  void loseEvents() {
    for (final gap in _gaps) {
      gap(SocketReplayGapReason.eventLimit);
    }
  }

  @override
  SocketEventSubscription addChatEventHandler({
    String? conversationId,
    String? sessionId,
    String? messageId,
    bool requireFocus = true,
    bool keepsAliveInBackground = false,
    SocketReplayGapCallback? onReplayGap,
    required SocketChatEventHandler handler,
  }) {
    if (onReplayGap != null) _gaps.add(onReplayGap);
    return super.addChatEventHandler(
      conversationId: conversationId,
      sessionId: sessionId,
      messageId: messageId,
      requireFocus: requireFocus,
      keepsAliveInBackground: keepsAliveInBackground,
      onReplayGap: onReplayGap,
      handler: handler,
    );
  }

  @override
  bool get isConnected => true;

  @override
  String? get sessionId => 'socket-a';

  @override
  Future<bool> ensureConnected({
    Duration timeout = const Duration(seconds: 2),
  }) async => true;
}

class _Server implements HttpClientAdapter {
  _Server(int seed, this.socket) : random = Random(seed);

  /// Whether no request gets through.
  bool isUnreachable = false;

  final Random random;
  _Socket socket;

  /// What an older server, which sends the whole text with each event and
  /// counts no pieces, has of the answer until its task is over.
  String? half;

  /// The answer its filters were given.
  String? filtered;
  String get _version => half == null ? '0.14.3' : '0.8.12';
  final Map<String, Map<String, dynamic>> chats = {};
  final List<String> log = [];
  Map<String, dynamic>? asked;
  String? running;
  // The server's clock goes as the device's.
  int get _now => DateTime.now().millisecondsSinceEpoch ~/ 1000;

  Duration _soon(int most) => Duration(milliseconds: random.nextInt(most));

  Map<String, dynamic> _history(String id) =>
      (chats[id]!['chat'] as Map)['history'] as Map<String, dynamic>;

  void save(String id, Map<String, dynamic> message) {
    final history = _history(id);
    final messages = history['messages'] as Map;
    final at = message['id'] as String;
    messages[at] = {...?messages[at] as Map?, ...message};
    if (message['parentId'] case final String parent) {
      final children =
          ((messages[parent] as Map)['childrenIds'] ??= <String>[]) as List;
      if (!children.contains(at)) children.add(at);
      history['currentId'] = at;
    }
    chats[id]!['updated_at'] = _now;
  }

  void emit(String type, Object? data) {
    log.add(type);
    if (isUnreachable) return;
    socket.debugHandleChatEvent({
      'chat_id': asked!['chat_id'],
      'message_id': asked!['id'],
      'data': {'type': type, 'data': data},
    });
  }

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final uri = options.uri;
    final path = uri.path;
    final post = options.method == 'POST';
    log.add('${options.method} $path');
    if (isUnreachable) {
      await Future<void>.delayed(_soon(90));
      throw DioException.connectionError(
        requestOptions: options,
        reason: 'no network',
      );
    }
    Object? body = options.data;
    if (body is String && body.isNotEmpty) body = jsonDecode(body);
    final form = body is Map ? Map<String, dynamic>.from(body) : const {};
    var status = 200;
    Object? answer() {
      if (post && path == '/api/v1/chats/new') return _new(form);
      final resumed = RegExp(r'^/api/v1/chats/([^/]+)/resume$')
          .firstMatch(path)?[1];
      if (resumed != null && chats.containsKey(resumed)) {
        return {
          ..._read(resumed),
          'run_ids': [if (running == resumed) 'task-1'],
          'task_ids': [if (running == resumed) 'task-1'],
          'streams': [
            if (running == resumed)
              {
                'message_id': asked!['id'],
                'output': _output(),
                'sequence': _sequence,
              },
          ],
        };
      }
      final chat = RegExp(r'^/api/v1/chats/([^/]+)$').firstMatch(path)?[1];
      if (chat != null && chats.containsKey(chat)) {
        if (post) _saved(chat, form);
        return _read(chat);
      }
      if (path == '/api/v1/chats/' || path == '/api/v1/chats/list') {
        return (uri.queryParameters['page'] ?? '1') == '1'
            ? [
                for (final row in chats.values)
                  {
                    for (final key in [
                      'id',
                      'title',
                      'updated_at',
                      'created_at',
                    ])
                      key: row[key],
                    'active': running == row['id'],
                  },
              ]
            : const <Object>[];
      }
      if (path == '/api/v1/chats/archived/count') return 0;
      if (post && path == '/api/chat/completions') {
        asked = Map<String, dynamic>.from(form);
        final id = form['chat_id'] as String;
        running = id;
        if (form['user_message'] case final Map question) {
          save(id, Map<String, dynamic>.from(question));
        }
        save(id, {
          'id': form['id'],
          'parentId':
              (form['user_message'] as Map?)?['id'] ?? form['parent_id'],
          'childrenIds': <String>[],
          'role': 'assistant',
          'content': '',
          'model': form['model'],
          'done': false,
          'timestamp': _now,
        });
        return {
          'status': true,
          'task_ids': ['task-1'],
          'chat_id': id,
        };
      }
      if (path == '/api/chat/completed' && half != null) {
        // Its filters are given the client's messages, not what it has stored.
        final messages = form['messages'] as List;
        filtered = (messages.last as Map)['content'] as String;
        return {'messages': messages};
      }
      if (path.endsWith('/runs') || path.startsWith('/api/tasks/chat/')) {
        final tasks = [if (path.contains('/$running')) 'task-1'];
        return {'run_ids': tasks, 'task_ids': tasks};
      }
      if (path == '/api/version') return {'version': _version};
      if (path == '/api/config') {
        return {
          'status': true,
          'name': 'Open WebUI',
          'version': _version,
          'features': {'enable_websocket': true},
        };
      }
      if (path.endsWith('/settings')) {
        return const {'ui': <String, Object>{}};
      }
      if (path.endsWith('/permissions')) return const <String, Object>{};
      if (path.startsWith('/api/v1/') && !post) return const <Object>[];
      status = 404;
      return {'detail': 'Not Found'};
    }

    String encoded() => jsonEncode(answer());
    // What a read finds is as old as its asking, or as its answer.
    final now = post || random.nextBool() ? encoded() : null;
    await Future<void>.delayed(_soon(90));
    final text = now ?? encoded();
    return ResponseBody.fromString(
      text,
      status,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      },
    );
  }

  /// Chat [id] as it is read: a running answer up to the last piece sent.
  Map<String, dynamic> _read(String id) {
    final row = jsonDecode(jsonEncode(chats[id])) as Map<String, dynamic>;
    if (running != id) return row;
    final messages =
        ((row['chat'] as Map)['history'] as Map)['messages'] as Map;
    final answer = messages[asked!['id']] as Map;
    if (half != null) {
      answer
        ..['content'] = half
        ..['done'] = true;
      return row;
    }
    if (answer['done'] == true) return row;
    answer
      ..['output'] = _output()
      ..['content'] = _written;
    row['stream_sequences'] = {asked!['id']: _sequence};
    return row;
  }

  Map<String, dynamic> _new(Map<dynamic, dynamic> form) {
    final id = 'chat-${chats.length + 1}';
    final chat = jsonDecode(
      jsonEncode(form['chat'] ?? const {}),
    ) as Map<String, dynamic>;
    chat['history'] ??= {'messages': <String, dynamic>{}, 'currentId': null};
    return chats[id] = {
      'id': id,
      'user_id': 'me',
      'title': chat['title'] ?? 'New Chat',
      'chat': chat,
      'created_at': _now,
      'updated_at': _now,
      'archived': false,
      'pinned': false,
      'meta': <String, dynamic>{},
      'folder_id': form['folder_id'],
    };
  }

  void _saved(String id, Map<dynamic, dynamic> form) {
    final chat = form['chat'];
    if (chat is! Map) return;
    if (chat['history'] case {'messages': final Map messages}) {
      for (final message in messages.values.whereType<Map>()) {
        final stored = (_history(id)['messages'] as Map)[message['id']];
        if (stored is Map && message['done'] == false) continue;
        save(id, Map<String, dynamic>.from(message));
      }
    }
    if (chat['title'] case final String title) chats[id]!['title'] = title;
  }

  @override
  void close({bool force = false}) {}

  /// The items before the answer's text: a thought, a tool with its result.
  final List<Map<String, dynamic>> _items = [];

  List<Map<String, dynamic>> _output({bool done = false}) => [
    ..._items,
    {
      'type': 'message',
      'id': 'item-1',
      'role': 'assistant',
      'status': done ? 'completed' : 'in_progress',
      'content': [
        {'type': 'output_text', 'text': _written},
      ],
    },
  ];

  void item(Map<String, dynamic> item) {
    _items.add(item);
    emit('response:completion', {
      'type': 'response.output_item.done',
      'output_index': _items.length - 1,
      'item': item,
      'sequence': ++_sequence,
    });
  }

  /// Writes [words] in pieces, as the model gives them.
  Future<void> write(String words) async {
    if (half != null) {
      _written += words;
      emit('chat:completion', {'content': _written});
      return;
    }
    for (var at = 0; at < words.length; at += 400) {
      final piece = words.substring(at, min(at + 400, words.length));
      _written += piece;
      emit('response:completion', {
        'type': 'response.output_text.delta',
        'item_id': 'item-1',
        'output_index': _items.length,
        'content_index': 0,
        'delta': piece,
        'sequence': ++_sequence,
      });
      await Future<void>.delayed(_soon(30));
    }
  }

  var _written = '';
  var _sequence = 0;

  /// The end of the answer, from "done" to the task's own end.
  Future<void> end() async {
    final id = asked!['chat_id'] as String;
    final answer = asked!['id'] as String;
    if (half != null) {
      socket.loseEvents();
      await Future<void>.delayed(const Duration(milliseconds: 200));
    }
    final output = half == null ? _output(done: true) : null;
    save(id, {
      'id': answer,
      'done': true,
      'output': ?output,
      'content': _written,
      'usage': {'total_tokens': 12},
    });
    await Future<void>.delayed(_soon(20));
    emit('chat:completion', {
      'done': true,
      'output': ?output,
      if (output == null) 'content': _written,
      'title': chats[id]!['title'],
      'usage': {'total_tokens': 12},
      'has_upcoming_reply': false,
    });
    await Future<void>.delayed(_soon(300));
    const suggestions = ['When is low tide?', 'And in winter?'];
    emit('chat:message:follow_ups', {'follow_ups': suggestions});
    await Future<void>.delayed(_soon(10));
    save(id, {'id': answer, 'followUps': suggestions});
    await Future<void>.delayed(_soon(300));
    chats[id]!['title'] = 'Tides';
    (chats[id]!['chat'] as Map)['title'] = 'Tides';
    emit('chat:title', 'Tides');
    await Future<void>.delayed(_soon(300));
    chats[id]!['meta'] = {
      'tags': ['sea'],
    };
    emit('chat:tags', ['sea']);
    await Future<void>.delayed(_soon(10));
    running = null;
    emit('chat:active', {'active': false});
  }
}

AppDatabase _database() => AppDatabase(
  DatabaseConnection(NativeDatabase.memory(), closeStreamsSynchronously: true),
);

/// As many blocks as a finished answer shows in several frames.
String _answer(int parts) => [
  for (var i = 0; i < parts; i++) ...[
    '## Part ${i + 1}',
    'mark${i}x the tide comes in slowly over the **flat sand** and turns.',
    '- one\n- two\n- three',
    '```dart\nfinal tide = $i;\n```',
  ],
].join('\n\n');

final _mark = RegExp(r'mark\w+x');

/// The top of every marked line between the bars.
Map<String, double> _lines(WidgetTester tester) {
  final lines = <String, double>{};
  void visit(RenderObject node) {
    if (node is RenderParagraph && node.hasSize) {
      final mark = _mark.firstMatch(node.text.toPlainText())?[0];
      final top = node.localToGlobal(Offset.zero).dy;
      if (mark != null && top > 90 && top < 700) lines[mark] = top;
    }
    node.visitChildrenForSemantics(visit);
  }

  final list = find.byType(ChatTimelineViewport).evaluate().firstOrNull;
  if (list != null) visit(list.renderObject!);
  return lines;
}

Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 6; i++) {
    await tester.pump(const Duration(milliseconds: 400));
  }
}

void main() {
  setUpAll(useTemporaryFolder);
  final warnedNot = driftRuntimeOptions.dontWarnAboutMultipleDatabases;
  setUpAll(() => driftRuntimeOptions.dontWarnAboutMultipleDatabases = true);
  tearDownAll(
    () => driftRuntimeOptions.dontWarnAboutMultipleDatabases = warnedNot,
  );

  for (final (what, where, old) in [
    for (final where in ['pinned', 'at the end', 'further up'])
      for (final old in [false, true]) ('words', where, old),
    for (final what in ['a thought', 'a tool', 'a picture', 'a list and code'])
      (what, 'at the end', false),
  ]) {
    testWidgets('$what, $where, in ${old ? 'an old' : 'a new'} chat: '
        'nothing moves after the last word', (tester) async {
      await _turn(tester, seed: 1, what: what, where: where, old: old);
    });
  }

  for (final where in ['pinned', 'at the end']) {
    testWidgets('$where: an older server with half of the answer, its blank '
        'lines set otherwise, takes no words away', (tester) async {
      await _turn(
        tester,
        seed: 1,
        what: 'words',
        where: where,
        old: false,
        older: true,
      );
    });
  }

  for (final away in [1, 8]) {
    testWidgets('an answer goes on being written as the server is reached '
        'another way after $away seconds', (tester) async {
      await _turn(
        tester,
        seed: 1,
        what: 'words',
        where: 'pinned',
        old: false,
        away: Duration(seconds: away),
      );
    });
  }
}

/// The client and the socket in use, both made anew as the server is reached
/// another way.
final class _Route extends Notifier<(ApiService, _Socket)> {
  _Route(this._first);
  final (ApiService, _Socket) _first;

  @override
  (ApiService, _Socket) build() => _first;
  void take(ApiService api, _Socket socket) => state = (api, socket);
}

final _route = NotifierProvider<_Route, (ApiService, _Socket)>(
  () => throw StateError('overridden by the test'),
);

const _thought = {
  'type': 'reasoning',
  'id': 'thought-1',
  'status': 'completed',
  'summary': null,
  'content': [
    {'type': 'output_text', 'text': 'The moon first, then the wind.'},
  ],
  'duration': 4,
};
const _call = {
  'type': 'function_call',
  'id': 'call-1',
  'call_id': 'call-1',
  'name': 'gauge',
  'arguments': '{}',
  'status': 'completed',
};
const _result = {
  'type': 'function_call_output',
  'id': 'result-1',
  'call_id': 'call-1',
  'status': 'completed',
  'output': [
    {'type': 'input_text', 'text': '3 metres'},
  ],
};

const _toolBlock =
    '<details type="tool_calls" done="true" id="c1" name="gauge" '
    'arguments="{}">\n<summary>Tool Executed</summary>\n3 metres\n</details>';

/// The items before an answer's text, and the last words of it.
final _answers = <String, (List<Map<String, dynamic>>, String)>{
  'words': ([], '\n\nmarkLastx words.'),
  'a thought': ([_thought], '\n\nmarkLastx words.'),
  'a tool': ([_call, _result], '\n\nmarkLastx words.'),
  'a picture': (
    [],
    '\n\n![the harbour](data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAFAAAAA8CAIAAAB+RarbAAAAVklEQVR42u3PgRAAAAgEsEcLLbTQMkig3U1gqZ5XIiwsLCwsLCwsLCwsLCwsLCwsLCwsLCwsLCwsLCwsLCwsLCwsLCwsLCwsLCwsLCwsLCwsLCwsLHxZJVchpTk0bd0AAAAASUVORK5CYII=)\n\nmarkLastx words.',
  ),
  'a list and code': (
    [],
    '\n\n- one\n- two\n\n```dart\nfinal tide = 1;\n```\n\nmarkLastx words.',
  ),
};

Future<void> _turn(
  WidgetTester tester, {
  required int seed,
  required String what,
  required String where,
  required bool old,
  bool older = false,
  Duration? away,
}) async {
  tester.view.physicalSize = const Size(400, 800);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  PreferencesStore.debugOverride(InMemoryKeyValueStore());
  addTearDown(PreferencesStore.debugReset);
  final errorBuilder = ErrorWidget.builder;
  final onError = FlutterError.onError;
  final db = _database();
  final socket = _Socket();
  final server = _Server(seed, socket);
  if (older) {
    server.half = 'markStartx first.\n\n\n$_toolBlock\n\n\n## Part 1';
  }
  final api = ApiService(
    serverConfig: socket.serverConfig,
    workerManager: WorkerManager(),
    authToken: 'token',
  )..dio.httpClientAdapter = server;
  final app = ProviderContainer(
    overrides: [
      ...openWebUiStorageOpenOverrides(database: db),
      requestCompletionRunnerProvider.overrideWith(
        (ref) => ref.watch(chatRequestCompletionRunnerProvider),
      ),
      apiServiceProvider.overrideWith((ref) => ref.watch(_route).$1),
      socketServiceProvider.overrideWith((ref) => ref.watch(_route).$2),
      _route.overrideWith(() => _Route((api, socket))),
      isAuthenticatedProvider2.overrideWithValue(true),
      reviewerModeProvider.overrideWithValue(false),
      selectedModelProvider.overrideWith(_Selected.new),
      activeConversationProvider.overrideWith(_Active.new),
      optimizedStorageServiceProvider.overrideWithValue(_Storage()),
      isOnlineProvider.overrideWithValue(true),
      modelsProvider.overrideWith(_Models.new),
      foldersProvider.overrideWith(_Folders.new),
      toolsListProvider.overrideWith(_Tools.new),
      personalizationSettingsProvider.overrideWith(_Pers.new),
      directConnectionProfilesProvider.overrideWith(_NoProfiles.new),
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
  app
    ..listen(syncEngineProvider, (_, _) {})
    ..read(remapRouteSyncProvider);
  try {
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: app,
        child: MaterialApp(
          theme: AppTheme.light(TweakcnThemes.t3Chat),
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: const ChatPage(),
        ),
      ),
    );
    await _settle(tester);
    if (old) {
      server._new({
        'chat': {
          'title': 'Harbour',
          'history': {
            'currentId': 'a3',
            'messages': {
              for (var i = 0; i < 4; i++) ...{
                'q$i': {
                  'id': 'q$i',
                  'parentId': i == 0 ? null : 'a${i - 1}',
                  'childrenIds': ['a$i'],
                  'role': 'user',
                  'content': 'markQ${i}x and then?',
                  'timestamp': 1766000000 + i * 2,
                },
                'a$i': {
                  'id': 'a$i',
                  'parentId': 'q$i',
                  'childrenIds': [if (i < 3) 'q${i + 1}'],
                  'role': 'assistant',
                  'content':
                      'markA${i}x the boats came in.\n\nmarkB${i}x late.',
                  'model': 'alpha',
                  'done': true,
                  'timestamp': 1766000001 + i * 2,
                },
              },
            },
          },
        },
      });
      await pumpDatabaseOperation(tester, () async {
        await app.read(syncEngineProvider.notifier).requestPull(reason: 'test');
        final chat = await api.getConversation('chat-1');
        app
            .read(activeConversationProvider.notifier)
            .set(withChatStorageProvenance(chat, ChatStorageKind.openWebUi));
      });
      await _settle(tester);
      check(_lines(tester)).containsKey('markB3x');
    }
    await tester.enterText(find.byType(TextField), 'markAskedx tides?');
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('primary-btn-send')));
    for (var i = 0; i < 100 && server.asked == null; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    check(server.asked).isNotNull();
    final (items, last) = _answers[what]!;
    items.forEach(server.item);
    if (older) {
      unawaited(server.write('markStartx first.\n$_toolBlock\n${_answer(12)}'));
    } else {
      unawaited(server.write(_answer(12)));
    }
    await _settle(tester);
    if (where != 'pinned') {
      await tester.drag(
        find.byType(ChatTimelineViewport),
        const Offset(0, -9000),
      );
      await _settle(tester);
    }
    if (where == 'further up') {
      await tester.fling(
        find.byType(ChatTimelineViewport),
        const Offset(0, 500),
        1500,
      );
      await _settle(tester);
    }
    check(_lines(tester)).isNotEmpty();

    if (away != null) {
      final buttons = find.byKey(const ValueKey('actions'));
      final before = _lines(tester);
      void stays(String because) {
        check(because: because, _lines(tester)).deepEquals(before);
        check(because: because, buttons.evaluate()).isEmpty();
      }

      server.isUnreachable = true;
      unawaited(server.write('\n\nmarkLostx on the way.'));
      const url = 'https://other.example.test';
      final other = _Socket(url: url);
      final route = ApiService(
        serverConfig: other.serverConfig,
        workerManager: WorkerManager(),
        authToken: 'token',
      )..dio.httpClientAdapter = server;
      app.read(_route.notifier).take(route, other);
      for (var i = 0; i < away.inMilliseconds; i += 16) {
        await tester.pump(const Duration(milliseconds: 16));
        stays('away for $i ms');
      }
      server
        ..socket = other
        ..isUnreachable = false;
      for (var i = 0; i < 100; i++) {
        await tester.pump(const Duration(milliseconds: 16));
        stays('back for ${i * 16} ms');
      }
      unawaited(server.write('\n\nmarkFoundx again.'));
      // The checks of its task go slower the longer it was away.
      for (var i = 0; i < 1250; i++) {
        await tester.pump(const Duration(milliseconds: 16));
        stays('going on for ${i * 16} ms');
      }
      final shown = app
          .read(chatMessagesProvider.notifier)
          .contentForStreamingMessage(app.read(chatMessagesProvider).last.id);
      check(shown).isNotNull()
        ..contains('markLostx')
        ..contains('markFoundx');
    }

    final films = <String>[];
    var before = _lines(tester);
    var ended = false;
    final buttons = find.byKey(const ValueKey('actions'));
    server.log.clear();
    unawaited(server.write(last).then((_) => server.end()));
    // After a break the end is asked for, not told.
    final frames = away == null ? 160 : 1500;
    for (var frame = 0; frame < frames; frame++) {
      await tester.pump(const Duration(milliseconds: 16));
      // A picture is decoded outside the test's clock.
      if (what == 'a picture') {
        await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      }
      final now = _lines(tester);
      final moved = [
        for (final MapEntry(key: line, value: top) in before.entries)
          if (now[line] case final at?)
            if ((at - top).abs() > 1)
              '$line ${top.round()}>${at.round()}'
            else
              ''
          else
            '$line ${top.round()}>gone',
      ].where((move) => move.isNotEmpty).toList();
      // Down the page with the answer is right until its last words are there.
      final follows =
          where == 'at the end' &&
          !ended &&
          moved.every((move) {
            final [from, to] = move.split(' ').last.split('>');
            return to == 'gone' || int.parse(to) < int.parse(from);
          }) &&
          // The words under a picture come after it.
          (now.isNotEmpty || what == 'a picture');
      if (moved.isNotEmpty && !follows) {
        films.add(
          'frame $frame: ${moved.join(', ')} after ${server.log.last}; '
          'ids ${[for (final m in app.read(chatMessagesProvider)) m.id.split('-').first]}',
        );
      }
      ended =
          ended ||
          now.containsKey('markLastx') &&
              buttons.evaluate().isNotEmpty &&
              app.read(chatMessagesProvider).last.metadata?['responseDone'] ==
                  true;
      before = now;
    }
    check(because: 'moves', films).isEmpty();
    check(server.log).contains('chat:active');
    if (older) check(server.filtered).isNotNull().contains('markLastx');
    final answer = app.read(chatMessagesProvider).last;
    check(answer.isStreaming).isFalse();
    check(answer.content).contains('markLastx');
    check(answer.followUps).length.equals(2);
    if (away == null) {
      check(app.read(activeConversationProvider)?.title).equals('Tides');
    }
    if (where == 'at the end') check(before).containsKey('markLastx');
  } finally {
    app.read(chatMessagesProvider.notifier)
      ..clearMessages()
      ..finishStreaming();
    await tester.pumpWidget(const SizedBox.shrink());
    app.dispose();
    // The sync's own timers.
    await tester.pump(const Duration(minutes: 5));
    await pumpDatabaseOperation(tester, db.close);
    ErrorWidget.builder = errorBuilder;
    FlutterError.onError = onError;
  }
}
