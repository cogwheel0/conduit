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

void main() {
  for (final (name, closed, mayRetry, tries, busy) in [
    ('is tried again as it comes due', false, true, 3, false),
    ('is tried again beside a slow one', false, true, 3, true),
    ('is left until something may be tried again', false, false, 1, false),
    ('is left once its engine is closed', true, true, 1, false),
  ]) {
    test(
      'a rename LibreChat failed $name',
      () => onFakeTime(() async {
        const server = LibreChatServer(baseUrl: 'https://chat.example.com');
        final fake = FakeLibreChatServer(clock: () => clock.now().toUtc())
          ..addUser();
        final db = AppDatabase(NativeDatabase.memory());
        final auth = LibreChatAuthService(server, adapter: fake);
        final signedIn = await auth.signIn(
          email: 'dev@example.com',
          password: 'devpassword',
        ) as LibreChatSignedIn;
        final client = LibreChatHttpClient(
          server: server,
          adapter: fake,
          session: LibreChatSessionHandle(
            session: signedIn.session,
            store: InMemoryLibreChatSessionStore(),
            renew: auth.renew,
          ),
        );
        final gate = _Gate(mayRetry);
        final engine = LibreChatSyncEngine(
          db: db,
          api: LibreChatApiService(client),
          backoff: Backoff(jitter: () => 0.9999),
          clock: _TestClock(),
          retryGate: gate,
        );
        fake.addConversation(
          'c1',
          title: 'Old',
          updatedAt: clock.now().toUtc(),
        );
        fake.addConversation(
          'c2',
          title: 'Slow',
          updatedAt: clock.now().toUtc(),
        );
        await engine.pull();
        for (final chat in [if (busy) 'c2', 'c1']) {
          await db.chatsDao.updateEnvelopeWithOutbox(
            chat,
            title: const Value('New'),
            enqueue: true,
          );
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
        await engine.close();
        client.close();
        auth.close();
        await db.close();
      }),
    );
  }
}
