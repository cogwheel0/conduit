import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/channels/providers/channel_providers.dart';
import 'package:conduit_core/features/notes/providers/notes_providers.dart';
import 'package:conduit_core/features/prompts/providers/prompts_providers.dart';
import 'package:conduit_core/features/tools/providers/tools_providers.dart';
import 'package:conduit_core/models/channel.dart';
import 'package:conduit_core/models/channel_message.dart';
import 'package:conduit_core/models/file_info.dart';
import 'package:conduit_core/models/knowledge_base.dart';
import 'package:conduit_core/models/note.dart';
import 'package:conduit_core/models/prompt.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/server_memory.dart';
import 'package:conduit_core/models/tool.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/optimized_storage_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/utils/read_settled.dart';
import 'package:riverpod/misc.dart' show ProviderBase, ProviderListenable;
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

final _who = NotifierProvider<_Who, String>(_Who.new);

final class _Who extends Notifier<String> {
  @override
  String build() => 'wren';

  set now(String who) => state = who;
}

final class _Storage implements OptimizedStorageService {
  final saved = <List<String>>[];

  @override
  Future<List<Tool>> getLocalTools() async => const [];

  @override
  Future<void> saveLocalTools(List<Tool> tools) async =>
      saved.add([for (final tool in tools) tool.name]);

  @override
  Object? noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('${invocation.memberName}');
}

/// Answers each account its own rows, named after it, the first with an id
/// that both have.
final class _Server {
  _Server._(this._http);

  final HttpServer _http;

  /// Whose requests are refused.
  final refuses = <String>{};

  /// What the answers to an account wait for, to files' next pages alone where
  /// [holdsPages].
  final held = <String, Completer<void>>{};
  bool holdsPages = false;

  /// The files there are, 50 a page.
  int files = 1;
  int asked = 0;

  String get origin => 'http://127.0.0.1:${_http.port}';

  static Future<_Server> start() async {
    final server = _Server._(
      await HttpServer.bind(InternetAddress.loopbackIPv4, 0),
    );
    server._http.listen((request) => unawaited(server._answer(request)));
    return server;
  }

  Future<void> close() => _http.close(force: true);

  Future<void> _answer(HttpRequest request) async {
    await request.drain<void>();
    final who = request.headers.value('authorization')!.split('token-').last;
    asked++;
    if (!holdsPages || request.uri.queryParameters['page'] == '2') {
      await held[who]?.future;
    }
    final response = request.response
      ..statusCode = refuses.contains(who) ? 503 : 200
      ..headers.contentType = ContentType.json;
    Map<String, Object?> row(String id) => {
      'id': id,
      'name': '$who $id',
      'title': '$who $id',
      'command': '$who-$id',
      'content': '$who $id',
      'filename': '$who $id',
      'user_id': who,
      'channel_id': 'both',
      'meta': {'name': '$who $id', 'size': 1},
      'authenticated': true,
      'created_at': 1798507867,
      'updated_at': 1798507867,
    };
    final path = request.uri.path;
    final Object body;
    if (refuses.contains(who)) {
      body = {'detail': 'later'};
    } else if (path.startsWith('/api/v1/files')) {
      final page = int.parse(request.uri.queryParameters['page'] ?? '1');
      body = {
        'items': [
          for (var n = (page - 1) * 50; n < files && n < page * 50; n++)
            row(n == 0 ? 'both' : 'file-$n'),
        ],
        'total': files,
      };
    } else {
      body = [row('both'), row('own')];
    }
    response.write(jsonEncode(body));
    await response.close();
  }
}

void main() {
  late _Server server;
  late _Storage storage;
  late ProviderContainer container;

  setUp(() async {
    server = await _Server.start();
    addTearDown(server.close);
    storage = _Storage();
    final workers = WorkerManager();
    final config = ServerConfig(
      id: 'harbour',
      name: 'Harbour',
      url: server.origin,
    );
    container = ProviderContainer(
      retry: (_, _) => null,
      overrides: [
        primaryAccountKindProvider.overrideWithValue(
          PrimaryAccountKind.openWebUi,
        ),
        isAuthenticatedProvider2.overrideWithValue(true),
        reviewerModeProvider.overrideWithValue(false),
        appDatabaseProvider.overrideWithValue(null),
        memoriesPermittedProvider.overrideWith((ref) async => true),
        authTokenProvider3.overrideWith((ref) => 'token-${ref.watch(_who)}'),
        currentUserProvider2.overrideWith((ref) {
          final who = ref.watch(_who).split('+').first;
          return User(
            id: who,
            username: who,
            email: '$who@example.test',
            role: 'user',
          );
        }),
        activeServerProvider.overrideWith((ref) async => config),
        apiServiceProvider.overrideWith((ref) {
          final who = ref.watch(_who);
          return who == 'nobody'
              ? null
              : ApiService(
                  serverConfig: config,
                  workerManager: workers,
                  authToken: 'token-$who',
                );
        }),
        optimizedStorageServiceProvider.overrideWithValue(storage),
        workerManagerProvider.overrideWithValue(workers),
      ],
    );
    addTearDown(() {
      container.dispose();
      workers.dispose();
    });
    await container.read(activeServerProvider.future);
  });

  Future<Object?> settled(Future<Object?> read) async {
    try {
      return await read;
    } on Object catch (error) {
      return error;
    }
  }

  List<String> names(Object? rows) => [
    for (final row in rows! as List<Object?>)
      switch (row) {
        Channel(:final name) => name,
        ChannelMessage(:final content) => content,
        Tool(:final name) => name,
        FileInfo(:final filename) => filename,
        Prompt(:final title) => title,
        ServerMemory(:final content) => content,
        KnowledgeBase(:final name) => name,
        Note(:final title) => title,
        _ => '$row',
      },
  ];

  final messages = channelMessagesProvider('both');
  final thread = threadMessagesProvider('both', 'root');
  for (final (what, list, read, again)
      in <
        (
          String,
          ProviderListenable<AsyncValue<Object?>>,
          ProviderListenable<Future<Object?>>,
          void Function(ProviderContainer),
        )
      >[
        (
          'channels',
          channelsListProvider,
          channelsListProvider.future,
          (c) => c.invalidate(channelsListProvider),
        ),
        ('messages', messages, messages.future, (c) => c.invalidate(messages)),
        ('replies', thread, thread.future, (c) => c.invalidate(thread)),
        (
          'tools',
          toolsListProvider,
          toolsListProvider.future,
          (c) => c.invalidate(toolsListProvider),
        ),
        (
          'files',
          userFilesProvider,
          userFilesProvider.future,
          (c) => c.invalidate(userFilesProvider),
        ),
        (
          'prompts',
          promptsListProvider,
          promptsListProvider.future,
          (c) => c.invalidate(promptsListProvider),
        ),
        (
          'memories',
          userMemoriesProvider,
          userMemoriesProvider.future,
          (c) => c.invalidate(userMemoriesProvider),
        ),
        (
          'knowledge',
          knowledgeBasesProvider,
          knowledgeBasesProvider.future,
          (c) => c.invalidate(knowledgeBasesProvider),
        ),
        (
          'notes that are not on the device',
          notesListProvider,
          notesListProvider.future,
          (c) => c.invalidate(notesListProvider),
        ),
      ]) {
    test('$what: kept for the same account, and nothing of it for the next '
        'one', () async {
      container.listen(list, (_, _) {});
      final own = names(await container.read(read));
      check(own).isNotEmpty();
      check(own.every((name) => name.startsWith('wren'))).isTrue();

      server.refuses.add('wren');
      again(container);
      check(names(container.read(list).value)).deepEquals(own);
      await settled(container.read(read));
      // Knowledge that can't be read is none.
      final kept = what == 'knowledge' ? <String>[] : own;
      check(names(container.read(list).value)).deepEquals(kept);
      if (kept.isEmpty) {
        server.refuses.clear();
        again(container);
        await container.read(read);
      }

      server.refuses.add('robin');
      container.read(_who.notifier).now = 'robin';
      check(container.read(list).hasValue).isFalse();
      await settled(container.read(read));
      check(names(container.read(list).value ?? const <Object?>[])).isEmpty();

      server.refuses.clear();
      again(container);
      await container.read(read);
      check(
        names(container.read(list).value).every((n) => n.startsWith('robin')),
      ).isTrue();
    });

    // Knowledge that can't be read is none, and no failure.
    if (what == 'knowledge') continue;
    test('$what: the last account\'s read had failed: no error for the next '
        'one while it loads, and one request', () async {
      container.listen(list, (_, _) {});
      server.refuses.add('wren');
      await settled(container.read(read));
      check(container.read(list))
        ..has((it) => it.hasError, 'failed').isTrue()
        ..has((it) => it.hasValue, 'holds').isFalse();
      final before = server.asked;

      final hold = server.held['robin'] = Completer<void>();
      container.read(_who.notifier).now = 'robin';
      check(container.read(list))
        ..has((it) => it.isLoading, 'loading').isTrue()
        ..has((it) => it.error, 'error').isA<HeldForAnotherAccount>();
      forgetFailure(container, list as ProviderBase<AsyncValue<Object?>>);
      final answer = readFirstAnswer(container, list);
      hold.complete();
      check(names(await answer).every((name) => name.startsWith('robin')))
          .isTrue();
      check(server.asked).equals(before + 1);
    });
  }

  /// Wren's lists are there, and Robin's can't be read.
  Future<void> switched() async {
    container
      ..listen(channelsListProvider, (_, _) {})
      ..listen(toolsListProvider, (_, _) {})
      ..listen(userFilesProvider, (_, _) {});
    await container.read(channelsListProvider.future);
    await container.read(toolsListProvider.future);
    await container.read(userFilesProvider.future);
    server.refuses.add('robin');
    container.read(_who.notifier).now = 'robin';
    await settled(container.read(channelsListProvider.future));
    await settled(container.read(toolsListProvider.future));
    await settled(container.read(userFilesProvider.future));
    storage.saved.clear();
  }

  test('news of a channel both have adds nothing but itself', () async {
    await switched();
    final list = container.read(channelsListProvider.notifier)
      ..bumpUnread('both')
      ..setMuted('both', true)
      ..markRead('both')
      ..removeChannel('both');
    check(container.read(channelsListProvider).hasValue).isFalse();
    list.addChannel(Channel.fromJson({'id': 'new', 'name': 'robin new'}));
    check(names(container.read(channelsListProvider).value))
        .deepEquals(['robin new']);
  });

  test('a tool signed out of or deleted writes no list, nor one to the '
      'device', () async {
    await switched();
    final list = container.read(toolsListProvider.notifier);
    await list.markSignedOut('both');
    await list.removeDeleted('both');
    check(container.read(toolsListProvider).hasValue).isFalse();
    check(storage.saved).isEmpty();
  });

  test('a file uploaded while the list can\'t be read adds none', () async {
    await switched();
    container
        .read(userFilesProvider.notifier)
        .upsert(
          FileInfo.fromJson({
            'id': 'new',
            'filename': 'robin new',
            'created_at': 1,
            'updated_at': 1,
          }),
        );
    check(container.read(userFilesProvider).hasValue).isFalse();
  });

  for (final late in ['the list read again', 'its next page']) {
    test('files: $late comes for the last account, and is dropped', () async {
      final paged = late == 'its next page';
      server.files = paged ? 120 : 1;
      server.holdsPages = paged;
      final wren = container.read(apiServiceProvider)!;
      container.listen(userFilesProvider, (_, _) {});
      if (!paged) await container.read(userFilesProvider.future);
      final hold = server.held['wren'] = Completer<void>();
      Future<void>? again;
      if (paged) {
        await container.read(userFilesProvider.future);
      } else {
        again = container.read(userFilesProvider.notifier).refresh();
      }
      while (server.asked < 2) {
        await pumpEventQueue();
      }
      // Nobody reads anything, that would supersede the page on its way.
      container.read(_who.notifier).now = paged ? 'nobody' : 'robin';
      final own = paged ? <String>[] : ['robin both'];
      check(names(await container.read(userFilesProvider.future)))
          .deepEquals(own);
      hold.complete();
      await again;
      // Answered after the page that was held.
      await wren.getUserFilesPage(page: 2);
      await pumpEventQueue();
      check(names(container.read(userFilesProvider).value)).deepEquals(own);
    });
  }

  for (final (what, list, read, refresh)
      in <
        (
          String,
          ProviderListenable<AsyncValue<Object?>>,
          ProviderListenable<Future<Object?>>,
          Future<void> Function(ProviderContainer),
        )
      >[
        (
          'knowledge',
          knowledgeBasesProvider,
          knowledgeBasesProvider.future,
          (c) => c.read(knowledgeBasesProvider.notifier).refresh(),
        ),
        (
          'notes',
          notesListProvider,
          notesListProvider.future,
          (c) => c.read(notesListProvider.notifier).refresh(),
        ),
      ]) {
    test('$what: the list read again comes for the last account, and is '
        'dropped', () async {
      container.listen(list, (_, _) {});
      await container.read(read);
      final hold = server.held['wren'] = Completer<void>();
      final again = refresh(container);
      container.read(_who.notifier).now = 'robin';
      final own = names(await container.read(read));
      check(own.every((name) => name.startsWith('robin'))).isTrue();
      hold.complete();
      await again;
      check(names(container.read(list).value)).deepEquals(own);
    });
  }

  test('a note made while the list can\'t be read adds only itself', () async {
    container.listen(notesListProvider, (_, _) {});
    final note = (await container.read(notesListProvider.future)).first;
    server.refuses.add('robin');
    container.read(_who.notifier).now = 'robin';
    await settled(container.read(notesListProvider.future));
    container
        .read(notesListProvider.notifier)
        .addNote(note.copyWith(id: 'new', title: 'robin new'));
    check(names(container.read(notesListProvider).value))
        .deepEquals(['robin new']);
  });

  test('a list opened after the switch is asked for once', () async {
    await container.read(userFilesProvider.future);
    final before = server.asked;
    container.read(_who.notifier).now = 'robin';
    forgetFailure(container, userFilesProvider);
    check(names(await readFirstAnswer(container, userFilesProvider)))
        .deepEquals(['robin both']);
    check(server.asked).equals(before + 1);

    server.refuses.add('robin');
    container.invalidate(userFilesProvider);
    await settled(readFirstAnswer(container, userFilesProvider));
    server.refuses.clear();
    forgetFailure(container, userFilesProvider);
    await readFirstAnswer(container, userFilesProvider);
    check(server.asked).equals(before + 3);
  });

  test('who waits for the first answer as the account changes gets the next '
      'one\'s', () async {
    container.listen(userFilesProvider, (_, _) {});
    await container.read(userFilesProvider.future);
    server.held['wren'] = Completer<void>();
    container.invalidate(userFilesProvider);
    final answer = readFirstAnswer(container, userFilesProvider);
    container.read(_who.notifier).now = 'robin';
    check(names(await answer)).deepEquals(['robin both']);
    server.held['wren']!.complete();
  });
}
