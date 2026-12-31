import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/notes/providers/notes_providers.dart'
    show durableUpdateNote;
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:conduit_core/sync/sends_ahead.dart';
import 'package:conduit_core/testing.dart';
import 'package:dio/dio.dart';
import 'package:drift/native.dart';
import 'package:fake_async/fake_async.dart';
import 'package:test/test.dart';

import '../support/chat_app.dart';

const _aRead = Duration(milliseconds: 600);
const _short = Duration(milliseconds: 20);

/// The server's web side. It takes one request after another: the sync's reads take
/// [_aRead] each.
class _OneByOne implements HttpClientAdapter {
  _OneByOne(this.server, this.web);

  final FakeOpenWebUiServer server;
  final HttpClientAdapter web;
  final log = <String>[];
  Future<void> _last = Future.value();

  /// Told what is answered next.
  void Function(String name)? onAnswer;

  /// Whether a chat can be made.
  bool createsChats = true;

  /// The words of a model that never writes any, while set.
  StreamController<Uint8List>? silent;

  static String _nameOf(RequestOptions options) {
    final path = options.path;
    return switch (options.method) {
      'POST' when path == '/api/chat/completions' => 'ask',
      'POST' when path == '/api/v1/chats/new' => 'create',
      'GET' when path.startsWith('/api/v1/chats/old-') => 'read chat',
      'GET' when path.startsWith('/api/v1/chats/') &&
          !path.startsWith('/api/v1/chats/fake-') => 'list $path',
      'GET' when path.startsWith('/api/v1/folders') => 'list $path',
      'GET' when path.startsWith('/api/v1/notes') => 'list $path',
      _ => path,
    };
  }

  static bool isOfSync(String name) =>
      name == 'read chat' || name.startsWith('list ');

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final before = _last;
    final mine = Completer<void>();
    _last = mine.future;
    await before;
    final name = _nameOf(options);
    await Future<void>.delayed(isOfSync(name) ? _aRead : _short);
    log.add(name);
    onAnswer?.call(name);
    mine.complete();
    final page = int.parse('${options.queryParameters['page'] ?? 1}');
    if (name == 'create') {
      if (!createsChats) {
        throw DioException.connectionError(
          requestOptions: options,
          reason: 'no way to the server',
        );
      }
      final sent = options.data as Map;
      return _json(
        server.createChat(
          (sent['chat'] as Map).cast<String, dynamic>(),
          folderId: sent['folder_id'] as String?,
        ),
      );
    }
    if (name == 'ask' && silent != null) {
      return ResponseBody(
        silent!.stream,
        200,
        headers: {
          Headers.contentTypeHeader: ['text/event-stream'],
        },
      );
    }
    return switch (options.path) {
      '/api/v1/chats/' when options.method == 'GET' => _json(
        server.getChatList(page: page, includePinned: true),
      ),
      '/api/v1/chats/archived' => _json(server.getArchivedChatList(page: page)),
      '/api/v1/chats/archived/count' => _json(0),
      '/api/v1/chats/pinned' ||
      '/api/v1/folders/' ||
      '/api/v1/folders/shared' => _json(const <Object>[]),
      '/api/v1/notes/' => _json(server.getNotes(page: page)),
      _ => await web.fetch(options, requestStream, cancelFuture),
    };
  }

  ResponseBody _json(Object? body) => ResponseBody.fromString(
    jsonEncode(body),
    200,
    headers: {
      Headers.contentTypeHeader: [Headers.jsonContentType],
    },
  );

  @override
  void close({bool force = false}) {}
}

void main() {
  setUp(() => PreferencesStore.debugOverride(InMemoryKeyValueStore()));
  tearDown(PreferencesStore.debugReset);

  group('while a full sync runs', () {
    late _OneByOne server;
    late ChatApp app;

    /// [body] once [after] has gone by of a sync of 130 chats: it reads lists for five
    /// seconds, then the chats.
    void inSync(
      String name,
      void Function(FakeAsync clock) body, {
      Duration after = const Duration(seconds: 8),
    }) {
      test(name, () {
        fakeAsync((clock) {
          final chats = FakeOpenWebUiServer(nowEpochSeconds: () => 7000);
          for (var i = 0; i < 130; i++) {
            chats.seedChat(
              id: 'old-$i',
              blob: {
                'title': 'Old $i',
                'history': {'messages': <String, dynamic>{}, 'currentId': null},
              },
              createdAt: 1,
              updatedAt: 1000 + i,
            );
          }
          final db = AppDatabase(NativeDatabase.memory());
          final device = AppDatabase(NativeDatabase.memory());
          app = ChatApp(db, device, null, online: true, answering: chats);
          app.container.read(apiServiceProvider)!.dio.httpClientAdapter =
              server = _OneByOne(chats, app.web);
          // In the fake time they were made in.
          try {
            app.engine.requestPull(reason: 'test').ignore();
            clock.elapse(after);
            body(clock);
          } finally {
            app.container.dispose();
            db.close();
            device.close();
            clock.elapse(const Duration(minutes: 5));
          }
        });
      });
    }

    int reads([List<String>? log]) =>
        (log ?? server.log).where(_OneByOne.isOfSync).length;

    /// Sends, and has the log of the server from then on.
    List<String> Function() send(String words, {ChatSendVoiceContext? voice}) {
      final from = server.log.length;
      durableSend(app.container, words, null, voice: voice).ignore();
      return () => server.log.sublist(from);
    }

    /// The sync's reads in [log] before the server has taken [asks] messages.
    int readsBefore(List<String> log, {int asks = 1}) {
      var asked = 0;
      return reads([
        ...log.takeWhile((it) => (asked += it == 'ask' ? 1 : 0) < asks),
      ]);
    }

    /// That the sync reads on in the next six seconds.
    void readsOn(FakeAsync clock) {
      final before = reads();
      clock.elapse(const Duration(seconds: 6));
      check(reads() - before).isGreaterOrEqual(9);
    }

    // At each of the lists, which it reads one by one, and at the chats, four at once.
    for (final (ms, atOnce) in [
      for (var ms = 400; ms < 5000; ms += 600) (ms, 1),
      (8000, 4),
    ]) {
      inSync('a message waits only for what is being read already, $ms ms into '
          'it', after: Duration(milliseconds: ms), (clock) {
        final log = send('Any egrets?');
        clock.elapse(const Duration(seconds: 20));
        check(log()).contains('ask');
        check(readsBefore(log())).isLessOrEqual(atOnce);
        // It goes on by itself.
        check(reads(log())).isGreaterThan(20);
      });
    }

    inSync('so does the next message', (clock) {
      final log = send('Any egrets?');
      clock.elapse(const Duration(milliseconds: 100));
      app.container.read(activeConversationProvider.notifier).clear();
      app.container.read(chatMessagesProvider.notifier).clearMessages();
      send('Any herons?');
      clock.elapse(const Duration(seconds: 20));
      check(log().where((it) => it == 'ask')).length.equals(2);
      check(readsBefore(log(), asks: 2)).isLessOrEqual(4);
    });

    inSync('a message shown before it can go out holds up nothing until it '
        'does', (clock) {
      final c = app.container;
      TurnOnItsWay show() => showTurnOnItsWay(
        c,
        message: 'Any egrets?',
        owner: captureChatSendOwner(c),
        files: const [],
      )!;
      final sends = c.read(apiServiceProvider)!.sendsAhead;
      final refused = show();
      check(sends.isEmpty).isTrue();
      readsOn(clock);
      refused.over();
      check(sends.isEmpty).isTrue();

      final shown = show();
      final from = server.log.length;
      durableSend(c, 'Any egrets?', null, shownAhead: shown).ignore();
      check(sends.isEmpty).isFalse();
      clock.elapse(const Duration(seconds: 20));
      final log = server.log.sublist(from);
      check(log).contains('ask');
      check(readsBefore(log)).isLessOrEqual(4);
      check(reads(log)).isGreaterThan(20);
      check(sends.isEmpty).isTrue();
      check([
        for (final message in c.read(chatMessagesProvider)) message.id,
      ]).deepEquals([shown.userMessageId, shown.assistantMessageId]);
    });

    inSync('a model that is slow to write holds up nothing', (clock) {
      server.silent = StreamController();
      final log = send('Any egrets?');
      clock.elapse(const Duration(seconds: 5));
      check(log()).contains('ask');
      check(app.container.read(isChatStreamingProvider)).isTrue();
      readsOn(clock);
      // Nor does a message that waits behind that answer.
      send('Any herons?');
      readsOn(clock);
      check(server.log.where((it) => it == 'ask')).length.equals(1);
    });

    inSync('a message that could not go holds up nothing more', (clock) {
      server.createsChats = false;
      final log = send('Any egrets?');
      clock.elapse(const Duration(seconds: 5));
      check(log()).contains('create');
      readsOn(clock);
    });

    inSync('a spoken message that has its answer holds up nothing', (clock) {
      send(
        'Any egrets?',
        voice: const ChatSendVoiceContext.answered(
          userVoice: {},
          reply: ChatVoiceReply(text: 'Two.', model: 'voice-1', voice: {}),
        ),
      );
      clock.elapse(const Duration(seconds: 1));
      readsOn(clock);
      final reply = app.container.read(chatMessagesProvider).last;
      check(reply.content).equals('Two.');
      check(
        app.container
            .read(chatMessagesProvider.notifier)
            .wasAskedHere(reply.id),
      ).isTrue();
    });

    inSync('a chat that is opened is read at once', (clock) {
      app.container.read(apiServiceProvider)!.sendsAhead.begin();
      clock.elapse(const Duration(seconds: 3));
      final before = reads();
      app.engine.pullChatNow('old-3').ignore();
      clock.elapse(const Duration(seconds: 1));
      check(reads() - before).equals(1);
    });

    // The sync asks for the note with the note locked, and the edit wants the lock.
    inSync('an edit of a note that is looked for on the server is stored at once',
        (clock) {
      app.db.notesDao
          .mergeServerNote(
            serverRaw: {
              'id': 'gone',
              'user_id': app.user!.id,
              'title': 'Birds',
              'data': <String, dynamic>{},
              'created_at': 1000,
              'updated_at': 1000,
            },
            readerId: app.user!.id,
          )
          .ignore();
      clock.elapse(_short);
      // A message goes out right as the list without the note is there.
      final sends = app.container.read(apiServiceProvider)!.sendsAhead;
      server.onAnswer = (name) {
        if (name == 'list /api/v1/notes/') sends.begin();
      };
      app.engine.letGoneNotesGo().ignore();
      for (var waits = 0; waits < 500 && sends.isEmpty; waits++) {
        clock.elapse(_short);
      }
      check(sends.isEmpty).isFalse();
      clock.elapse(const Duration(seconds: 3));

      String? stored;
      durableUpdateNote(app.container, app.db, id: 'gone', title: 'Herons')
          .then((note) => stored = note?.title)
          .ignore();
      clock.elapse(_short);
      check(stored).equals('Herons');
    });

    inSync('a server that never answers holds it up for ten seconds', (clock) {
      app.container.read(apiServiceProvider)!.sendsAhead.begin();
      final before = reads();
      clock.elapse(const Duration(seconds: 9));
      check(reads() - before).isLessOrEqual(4);
      clock.elapse(const Duration(seconds: 9));
      check(reads() - before).isGreaterThan(8);
    });

    inSync('a message that can\'t go out holds up nothing', (clock) {
      app.online = false;
      app.container.invalidate(isOnlineProvider);
      send('Any egrets?');
      check(app.container.read(apiServiceProvider)!.sendsAhead.isEmpty).isTrue();
      readsOn(clock);
    });
  });

  test('what an earlier message started is a message of its own', () async {
    final db = AppDatabase(NativeDatabase.memory());
    final device = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    addTearDown(device.close);
    final app = ChatApp(db, device, null, online: true);
    addTearDown(app.container.dispose);
    late final Future<GoingMessage?> Function() later;
    final first = await goingAhead(app.container, (message) async {
      later = Zone.current.bindCallback(
        () => goingAhead(app.container, (message) async => message),
      );
      // Within it, it is the same one.
      check(await later()).identicalTo(message);
      return message;
    });
    check(identical(await later(), first)).isFalse();
  });
}
