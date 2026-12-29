@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/direct_connections/direct_connections.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show loadConversation, loadConversationProvider;
import 'package:conduit_core/sync/sync_engine.dart' show syncEngineProvider;
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_owui_auth_server.dart';
import 'support/scripted_openai.dart';

/// A wait that ends when the test says so.
final class _Wait implements Timer {
  _Wait(this._then);

  final void Function() _then;

  @override
  bool isActive = true;

  @override
  int get tick => isActive ? 0 : 1;

  @override
  void cancel() => isActive = false;

  void end() {
    check(isActive).isTrue();
    isActive = false;
    _then();
  }
}

/// A chat on a Direct model, in a background process that has just begun and can't
/// read the chat yet. The account's usual model is its server's.
void main() {
  Future<void> until(bool Function() met) async {
    while (!met()) {
      await pumpEventQueue();
    }
  }

  late CoreRuntime runtime;
  late FakeOwuiAuthServer owui;
  late ScriptedOpenAi provider;
  late EventBus events;
  late TurnsService turns;
  late String direct;
  var unread = false;
  final waits = <_Wait>[];

  setUp(() async {
    unread = false;
    waits.clear();
    final temporary = Directory.systemTemp.createTempSync('direct-chat-model');
    addTearDown(() => temporary.deleteSync(recursive: true));
    runtime = await startTestCore(
      temporary,
      overrides: [
        loadConversationProvider.overrideWith(
          (ref, id) => unread
              ? throw StateError('not read yet')
              : loadConversation(ref, id),
        ),
      ],
    );
    addTearDown(runtime.dispose);
    provider = await ScriptedOpenAi.start();
    addTearDown(provider.close);
    owui = await FakeOwuiAuthServer.start(
      users: const {
        'ada@example.com': (id: 'user-ada', name: 'Ada', password: 'pw-ada'),
      },
    );
    addTearDown(owui.close);
    owui.models = const <String>['harbor-model'];
    events = EventBus();
    final accounts = AccountsService(runtime.container, events: events);
    addTearDown(accounts.dispose);
    await accounts.add(
      AddAccount(
        server: ServerDraft(name: 'Lab', url: owui.url),
        force: true,
      ),
    );
    final auth = AuthService(runtime.container);
    addTearDown(auth.dispose);
    await auth.loginWithPassword(
      const PasswordLogin(username: 'ada@example.com', password: 'pw-ada'),
    );
    final service = DirectService(runtime.container);
    final saved = await service.save(
      DirectConnectionEdit(
        name: 'Scripted',
        kind: DirectKind.openai,
        baseUrl: provider.baseUrl,
        manualModelIds: const <String>['scripted-model'],
      ),
    );
    direct = DirectModelId.encode(saved.connections.single.id, 'scripted-model');
    turns = TurnsService(runtime.container, events);
    addTearDown(turns.dispose);
  });

  for (final (kept, onlyHere) in [
    ('on this device alone', true),
    ('with the account', false),
  ]) {
    test('a chat kept $kept has no model until it is read, and no other takes '
        'its place', () async {
      final service = DirectService(runtime.container);
      await service.setHistory(localOnly: onlyHere);
      final begun = await turns.send(SendTurn(model: direct, text: 'Herons?'));
      await turns.settled(begun.chatId);
      await runtime.container.read(syncEngineProvider.notifier).drainNow();
      if (!onlyHere) await until(() => owui.chats.stored.isNotEmpty);
      final chatId = onlyHere
          ? begun.chatId
          : owui.chats.stored.keys.single;
      ModelsService modelsService() => ModelsService(
        runtime.container,
        events: events,
        timer: (_, then) => (waits..add(_Wait(then))).last,
      );
      final models = modelsService();
      addTearDown(models.dispose);
      await models.select('harbor-model');
      final query = ModelListQuery(chatId: chatId);
      final told = Completer<void>();

      unread = true;
      // Nothing goes on waiting once the service has ended.
      final ended = modelsService();
      await ended.list(query);
      check(waits.single.isActive).isTrue();
      ended.dispose();
      check(waits.single.isActive).isFalse();
      waits.clear();

      final list = await models.list(query);
      check(list.selectedId).isNull();
      check(list.models.map((m) => m.id)).contains('harbor-model');
      await check(models.modelFor(chatId)).throws<RpcError>(
        (it) => it
          ..has((e) => e.args['reason'], 'reason').equals('modelsUnread')
          ..has((e) => e.retryable, 'retryable').isTrue(),
      );

      // Asked for again meanwhile, and once it can be read the windows are told.
      events.tap((event, _, _) {
        if (event == ConduitEvents.modelsChanged && !told.isCompleted) {
          told.complete();
        }
      });
      check(waits).length.equals(1);
      waits.single.end();
      await until(() => waits.length == 2);
      check(told.isCompleted).isFalse();
      unread = false;
      waits.last.end();
      await told.future;
      check((await models.list(query)).selectedId).equals(direct);
      check(await models.modelFor(chatId)).equals(direct);
      check(owui.chats.completions).isEmpty();
    });
  }
}
