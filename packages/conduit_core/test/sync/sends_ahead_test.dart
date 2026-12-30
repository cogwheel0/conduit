import 'dart:async';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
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

/// A server that takes one request after another: a chat's read takes [_aRead].
class _OneByOne {
  final log = <String>[];
  Future<void> _last = Future.value();

  Future<T> turn<T>(String what, Duration takes, Future<T> Function() answer) {
    final before = _last;
    final mine = Completer<void>();
    _last = mine.future;
    return () async {
      await before;
      await Future<void>.delayed(takes);
      log.add(what);
      mine.complete();
      return answer();
    }();
  }
}

class _Client extends ChatSyncClient implements KnowsSends {
  _Client(super.server, this.line);

  final _OneByOne line;

  @override
  SendsAhead? sendsAhead;

  @override
  Future<Map<String, dynamic>?> getChatRaw(String id) => line.turn(
    'read $id',
    id.startsWith('old-') ? _aRead : _short,
    () => super.getChatRaw(id),
  );

  @override
  Future<List<Map<String, dynamic>>> getChatListPage(int page) =>
      line.turn('page $page', _aRead, () => super.getChatListPage(page));

  bool createsNone = false;

  @override
  Future<Map<String, dynamic>> createChat(
    Map<String, dynamic> chatBlob, {
    String? folderId,
  }) => line.turn(
    'create',
    _short,
    () => createsNone
        ? throw StateError('no way to the server')
        : super.createChat(chatBlob, folderId: folderId),
  );
}

const _short = Duration(milliseconds: 20);

/// The requests a message makes beside the sync's client.
class _Web extends Interceptor {
  _Web(this.line);

  final _OneByOne line;

  @override
  Future<void> onRequest(
    RequestOptions options,
    RequestInterceptorHandler handler,
  ) async {
    final asks = options.path == '/api/chat/completions';
    await line.turn(asks ? 'ask' : options.path, _short, () async {});
    handler.next(options);
  }
}

/// The server's web side, whose model never writes a word.
class _SilentModel implements HttpClientAdapter {
  _SilentModel(this.web);

  final HttpClientAdapter web;
  final _words = StreamController<Uint8List>();

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async => options.path == '/api/chat/completions'
      ? ResponseBody(
          _words.stream,
          200,
          headers: {
            Headers.contentTypeHeader: ['text/event-stream'],
          },
        )
      : web.fetch(options, requestStream, cancelFuture);

  @override
  void close({bool force = false}) {}
}

void main() {
  setUp(() => PreferencesStore.debugOverride(InMemoryKeyValueStore()));
  tearDown(PreferencesStore.debugReset);

  group('while a full sync runs', () {
    late _OneByOne line;
    late ChatApp app;
    late _Client client;

    /// [body] with the sync's first chats being read, of 130.
    void inSync(String name, void Function(FakeAsync clock) body) {
      test(name, () {
        fakeAsync((clock) {
          line = _OneByOne();
          final server = FakeOpenWebUiServer(nowEpochSeconds: () => 7000);
          for (var i = 0; i < 130; i++) {
            server.seedChat(
              id: 'old-$i',
              blob: {
                'title': 'Old $i',
                'history': {'messages': <String, dynamic>{}, 'currentId': null},
              },
              createdAt: 1,
              updatedAt: 1000 + i,
            );
          }
          client = _Client(server, line);
          final db = AppDatabase(NativeDatabase.memory());
          final device = AppDatabase(NativeDatabase.memory());
          app = ChatApp(db, device, client, online: true, answering: server);
          final api = app.container.read(apiServiceProvider)!;
          client.sendsAhead = api.sendsAhead;
          api.dio.interceptors.add(_Web(line));
          app.engine.requestPull(reason: 'test').ignore();
          clock.elapse(const Duration(seconds: 5));
          body(clock);
          app.container.dispose();
          db.close();
          device.close();
          clock.elapse(const Duration(minutes: 5));
        });
      });
    }

    int reads() => line.log.where((it) => it.startsWith('read old-')).length;

    /// Sends, and has the log of the server from then on.
    List<String> Function() send(String words) {
      final from = line.log.length;
      durableSend(app.container, words, null).ignore();
      return () => line.log.sublist(from);
    }

    /// Those of [log] before the server has taken [asks] messages.
    int readsBefore(List<String> log, {int asks = 1}) {
      var asked = 0;
      return log
          .takeWhile((it) => (asked += it == 'ask' ? 1 : 0) < asks)
          .where((it) => it.startsWith('read old-'))
          .length;
    }

    inSync('a message waits only for the reads that run already', (clock) {
      final log = send('Any egrets?');
      clock.elapse(const Duration(seconds: 20));
      check(log()).contains('ask');
      check(readsBefore(log())).isLessOrEqual(4);
      // It goes on by itself.
      check(reads()).isGreaterThan(20);
    });

    inSync('so does the next message', (clock) {
      final first = send('Any egrets?');
      clock.elapse(const Duration(milliseconds: 100));
      app.container.read(activeConversationProvider.notifier).clear();
      app.container.read(chatMessagesProvider.notifier).clearMessages();
      send('Any herons?');
      clock.elapse(const Duration(seconds: 20));
      check(first().where((it) => it == 'ask')).length.equals(2);
      check(readsBefore(first(), asks: 2)).isLessOrEqual(4);
    });

    inSync('a model that is slow to write holds up nothing', (clock) {
      final dio = app.container.read(apiServiceProvider)!.dio;
      dio.httpClientAdapter = _SilentModel(app.web);
      final log = send('Any egrets?');
      clock.elapse(const Duration(seconds: 5));
      check(log()).contains('ask');
      check(app.container.read(isChatStreamingProvider)).isTrue();
      final before = reads();
      clock.elapse(const Duration(seconds: 6));
      check(reads() - before).isGreaterOrEqual(9);
      // Nor does a message that waits behind that answer.
      send('Any herons?');
      clock.elapse(const Duration(seconds: 6));
      check(line.log.where((it) => it == 'ask')).length.equals(1);
      check(reads() - before).isGreaterOrEqual(18);
    });

    inSync('a message that could not go holds up nothing more', (clock) {
      client.createsNone = true;
      final log = send('Any egrets?');
      clock.elapse(const Duration(seconds: 3));
      check(log()).contains('create');
      final before = reads();
      clock.elapse(const Duration(seconds: 6));
      check(reads() - before).isGreaterOrEqual(9);
    });

    inSync('a server that never answers holds it up for ten seconds', (clock) {
      final sends = app.container.read(apiServiceProvider)!.sendsAhead;
      sends.begin();
      final before = reads();
      clock.elapse(const Duration(seconds: 9));
      check(reads() - before).isLessOrEqual(4);
      clock.elapse(const Duration(seconds: 9));
      check(reads() - before).isGreaterThan(8);
    });

    inSync('a message that can\'t go out holds up nothing', (clock) {
      app.online = false;
      app.container.invalidate(isOnlineProvider);
      final before = reads();
      send('Any egrets?');
      check(app.container.read(apiServiceProvider)!.sendsAhead.isEmpty).isTrue();
      clock.elapse(const Duration(seconds: 6));
      check(reads() - before).isGreaterOrEqual(9);
    });
  });
}
