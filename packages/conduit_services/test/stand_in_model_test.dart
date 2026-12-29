import 'dart:async';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/database_provider.dart'
    show openWebUiCertifiedDatabaseServerProvider;
import 'package:conduit_core/features/direct_connections/direct_connections.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show defaultModelProvider, modelsProvider;
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_owui_auth_server.dart';

/// The model a window shows in New Chat where nobody picked one: another
/// service's stands in only while the account's server says that it has none.
void main() {
  late CoreRuntime runtime;
  late FakeOwuiAuthServer owui;
  late ModelsService models;
  late String direct;

  setUp(() async {
    final root = Directory.systemTemp.createTempSync('stand-in-model');
    addTearDown(() => root.deleteSync(recursive: true));
    runtime = await startTestCore(root);
    addTearDown(runtime.dispose);
    final container = runtime.container;
    final events = EventBus();
    final saved = await DirectService(container).save(
      const DirectConnectionEdit(
        name: 'Rig',
        kind: DirectKind.openai,
        baseUrl: 'http://127.0.0.1:9/v1',
        manualModelIds: ['reef'],
      ),
    );
    direct = DirectModelId.encode(saved.connections.single.id, 'reef');
    owui = await FakeOwuiAuthServer.start(
      users: const {
        'ada@example.com': (id: 'user-ada', name: 'Ada', password: 'pw-ada'),
      },
    );
    addTearDown(owui.close);
    final turns = TurnsService(container, events);
    addTearDown(turns.dispose);
    final accounts = AccountsService(container, events: events, turns: turns);
    addTearDown(accounts.dispose);
    final auth = AuthService(container);
    addTearDown(auth.dispose);
    models = ModelsService(container, events: events);
    addTearDown(models.dispose);
    await accounts.add(
      AddAccount(
        server: ServerDraft(name: 'Harbour', url: owui.url),
        force: true,
      ),
    );
    await auth.loginWithPassword(
      const PasswordLogin(username: 'ada@example.com', password: 'pw-ada'),
    );
    final id = (await accounts.list()).activeAccountId!;
    final certified = Completer<void>();
    final watch = container.listen<String?>(
      openWebUiCertifiedDatabaseServerProvider,
      (_, next) {
        if (next == id && !certified.isCompleted) certified.complete();
      },
      fireImmediately: true,
    );
    await certified.future;
    watch.close();
  });

  Future<String?> shown() async => (await models.list()).selectedId;

  Future<String?> afterRead({
    List<String> has = const [],
    bool broken = false,
  }) async {
    owui
      ..models = has
      ..modelsBroken = broken;
    await runtime.container.read(modelsProvider.notifier).refresh();
    await pumpEventQueue();
    await runtime.container.read(defaultModelProvider.future);
    return shown();
  }

  test('goes once that server has one', () async {
    check(await afterRead()).equals(direct);
    check(await afterRead(has: ['tide'])).equals('tide');
  });

  test('stays when it was picked', () async {
    check(await afterRead()).equals(direct);
    await models.select(direct);
    check(await afterRead(broken: true)).equals(direct);
    check(await afterRead(has: ['tide'])).equals(direct);
  });
}
