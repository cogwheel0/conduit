import 'dart:async';
import 'dart:convert';

import 'package:checks/checks.dart';
import 'package:clock/clock.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/features/librechat/models/librechat_server.dart';
import 'package:conduit_core/features/librechat/services/librechat_api_service.dart';
import 'package:conduit_core/features/librechat/services/librechat_auth_service.dart';
import 'package:conduit_core/features/librechat/services/librechat_http_client.dart';
import 'package:conduit_core/features/librechat/services/librechat_session_handle.dart';
import 'package:conduit_core/features/librechat/services/librechat_session_store.dart';
import 'package:conduit_core/features/librechat/services/librechat_sync_engine.dart';
import 'package:conduit_core/sync/backoff.dart';
import 'package:conduit_core/sync/clock.dart';
import 'package:conduit_core/sync/outbox_wake.dart';
import 'package:conduit_core/testing.dart';
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:test/test.dart';

import '../../support/on_fake_time.dart';

class _TestClock implements SyncClock {
  @override
  int nowEpochSeconds() => clock.now().millisecondsSinceEpoch ~/ 1000;
}

class _Gate implements OutboxRetryGate {
  _Gate(this.isOpen);

  @override
  bool isOpen;
  void Function()? _then;

  @override
  void Function() onOpen(void Function() then) {
    _then = then;
    return () => _then = null;
  }

  void open() {
    isOpen = true;
    _then?.call();
  }
}

const _server = LibreChatServer(baseUrl: 'https://chat.example.com');

/// A signed-in account with chats c1, c2 and c3 stored here.
class _Account {
  _Account._(this.fake, this._auth, this._client);

  static Future<_Account> open({OutboxRetryGate? gate}) async {
    final fake = FakeLibreChatServer(clock: () => clock.now().toUtc())
      ..addUser();
    final auth = LibreChatAuthService(_server, adapter: fake);
    final signedIn = await auth.signIn(
      email: 'dev@example.com',
      password: 'devpassword',
    ) as LibreChatSignedIn;
    final client = LibreChatHttpClient(
      server: _server,
      adapter: fake,
      session: LibreChatSessionHandle(
        session: signedIn.session,
        store: InMemoryLibreChatSessionStore(),
        renew: auth.renew,
      ),
    );
    final account = _Account._(fake, auth, client);
    for (final id in ['c1', 'c2', 'c3']) {
      fake.addConversation(id, title: 'Old', updatedAt: clock.now().toUtc());
    }
    await (account.engine = account.engineOf(gate: gate)).pull();
    return account;
  }

  final FakeLibreChatServer fake;
  final LibreChatAuthService _auth;
  final LibreChatHttpClient _client;
  final AppDatabase db = AppDatabase(NativeDatabase.memory());
  late final LibreChatSyncEngine engine;

  LibreChatSyncEngine engineOf({OutboxRetryGate? gate}) => LibreChatSyncEngine(
    db: db,
    api: LibreChatApiService(_client),
    backoff: Backoff(jitter: () => 0.9999),
    clock: _TestClock(),
    retryGate: gate,
  );

  Future<void> rename(String chat, String title) => db.chatsDao
      .updateEnvelopeWithOutbox(chat, title: Value(title), enqueue: true);

  Future<void> close() async {
    await engine.close();
    _client.close();
    _auth.close();
    await db.close();
  }
}

void main() {
  for (final (name, ask)
      in <(String, Future<void> Function(LibreChatSyncEngine))>[
        ('a change', (engine) => engine.drain()),
        ('the connection', (engine) => engine.drainNow()),
        ('Tailscale', (engine) => engine.drainAfterTailscaleReady()),
      ]) {
    test(
      'a rename goes at once beside another chat\'s slow save, and one in '
      'that chat after it: asked for by $name',
      () => onFakeTime(() async {
        final account = await _Account.open();
        final slow = Completer<void>();
        final asked = <String>[];
        account.fake.on('POST', '/api/convos/update', (request, _) async {
          final body = jsonEncode(request.data);
          asked.add(['One', 'Two', 'Three'].firstWhere(body.contains));
          if (asked.length == 1) await slow.future;
          return FakeLibreChatResponse.json(const <String, dynamic>{});
        });
        await account.rename('c1', 'One');
        final drained = account.engine.drain();
        await Future<void>.delayed(const Duration(seconds: 1));

        await account.rename('c1', 'Two');
        ask(account.engine).ignore();
        await account.rename('c2', 'Three');
        ask(account.engine).ignore();
        await Future<void>.delayed(const Duration(seconds: 1));
        check(asked).deepEquals(['One', 'Three']);

        slow.complete();
        await drained;
        check(asked).deepEquals(['One', 'Three', 'Two']);
        await account.close();
      }),
    );
  }

  test(
    'an account come back to sends nothing beside the drain it left running',
    () => onFakeTime(() async {
      final account = await _Account.open();
      final slow = Completer<void>();
      final asked = <String>[];
      account.fake.on('POST', '/api/convos/update', (request, _) async {
        asked.add(['One', 'Two'].firstWhere(jsonEncode(request.data).contains));
        if (asked.length == 1) await slow.future;
        return FakeLibreChatResponse.json(const <String, dynamic>{});
      });
      await account.rename('c1', 'One');
      account.engine.drain().ignore();
      await Future<void>.delayed(const Duration(seconds: 1));
      final left = account.engine.close();

      final back = account.engineOf();
      final drained = back.drain();
      await account.rename('c2', 'Two');
      back.drain().ignore();
      await Future<void>.delayed(const Duration(seconds: 1));
      check(asked).deepEquals(['One']);

      slow.complete();
      await left;
      await drained;
      check(asked).deepEquals(['One', 'Two']);
      await back.close();
      await account.close();
    }),
  );

  for (final (name, closed, mayRetry, tries, busy) in [
    ('is tried again as it comes due', false, true, 3, false),
    ('is tried again beside a slow one', false, true, 3, true),
    ('is left until something may be tried again', false, false, 1, false),
    ('is left once its engine is closed', true, true, 1, false),
  ]) {
    test(
      'a rename LibreChat failed $name',
      () => onFakeTime(() async {
        final gate = _Gate(mayRetry);
        final account = await _Account.open(gate: gate);
        final _Account(:engine, :fake) = account;
        for (final chat in [if (busy) 'c2', 'c1']) {
          await account.rename(chat, 'New');
        }
        var asked = 0;
        final slow = Completer<void>();
        fake.on('POST', '/api/convos/update', (request, _) async {
          if (jsonEncode(request.data).contains('c2')) {
            await slow.future;
          } else {
            asked++;
          }
          return FakeLibreChatResponse.json({
            'message': 'Down',
          }, statusCode: 503);
        });

        final drained = engine.drain();
        if (!busy) await drained;
        if (closed) await engine.close();
        await Future<void>.delayed(const Duration(seconds: 10));
        check(asked).equals(tries);
        if (!mayRetry) {
          gate.open();
          await Future<void>.delayed(const Duration(milliseconds: 500));
          check(asked).equals(tries + 1);
        }

        slow.complete();
        await drained;
        await account.close();
      }),
    );
  }
}
