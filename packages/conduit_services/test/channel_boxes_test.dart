@TestOn('vm')
library;

import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/database_provider.dart'
    show appDatabaseProvider, openWebUiCertifiedDatabaseServerProvider;
import 'package:conduit_core/features/channels/providers/channel_drafts.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/ports/secure_key_value_store.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:test/test.dart';

import 'draft_at_start_test.dart' show until;
import 'support/core.dart';
import 'support/fake_owui_auth_server.dart';
import 'support/online.dart';

/// What the windows keep of the message boxes of channels and threads.
void main() {
  late Directory data;
  late InMemorySecureKeyValueStore secrets;
  late InMemoryKeyValueStore preferences;
  late FakeOwuiAuthServer owui;

  setUp(() async {
    data = Directory.systemTemp.createTempSync('channel-boxes');
    addTearDown(() => data.deleteSync(recursive: true));
    secrets = InMemorySecureKeyValueStore();
    preferences = InMemoryKeyValueStore();
    owui = await FakeOwuiAuthServer.start(
      users: const {
        'ada@example.com': (id: 'user-ada', name: 'Ada', password: 'pw-ada'),
        'ben@example.com': (id: 'user-ben', name: 'Ben', password: 'pw-ben'),
      },
    );
    addTearDown(owui.close);
  });

  /// One start of the daemon.
  Future<(CoreRuntime, DraftsService)> start() async {
    final runtime = await startTestCore(
      data,
      secureStore: secrets,
      preferences: preferences,
      overrides: [onlineIsTheTests],
    );
    addTearDown(runtime.dispose);
    final items = DraftItemsService(runtime.container);
    addTearDown(items.dispose);
    return (
      runtime,
      DraftsService(
        runtime.container,
        temporary: TemporaryChats(),
        windowsPickModels: true,
        items: items,
      ),
    );
  }

  /// Signs [person] in to an account of their own on the server.
  Future<String> signIn(CoreRuntime runtime, String person) async {
    final accounts = AccountsService(runtime.container, events: EventBus());
    addTearDown(accounts.dispose);
    final auth = AuthService(runtime.container);
    addTearDown(auth.dispose);
    await accounts.add(
      AddAccount(
        server: ServerDraft(name: 'Lab', url: owui.url),
        force: true,
      ),
    );
    await auth.loginWithPassword(
      PasswordLogin(username: '$person@example.com', password: 'pw-$person'),
    );
    final id = (await accounts.list()).activeAccountId!;
    await until(
      runtime.container,
      openWebUiCertifiedDatabaseServerProvider,
      (server) => server == id,
    );
    return id;
  }

  const robins = DraftAnswerDto(
    id: 'm1',
    name: 'Robin',
    text: 'When is low tide?',
  );
  const ash = ComposerMentionDto(
    start: 0,
    end: 4,
    id: 'user-ash',
    label: 'Ash',
    idType: 'U',
  );

  test('are there again after a restart, each its own', () async {
    final (first, before) = await start();
    final ada = await signIn(first, 'ada');
    await before.save(
      DraftSave(
        channelId: 'reef',
        text: '@Ash at six',
        mentions: const [ash],
        answers: robins,
        account: ada,
      ),
    );
    await before.save(
      DraftSave(
        channelId: 'reef',
        threadId: 'm2',
        text: 'In the thread',
        account: ada,
      ),
    );
    await first.dispose();

    final (next, drafts) = await start();
    Future<Draft> box(String channel, [String? thread]) => drafts.get(
      DraftRef(channelId: channel, threadId: thread, account: ada),
    );
    check(await box('reef')).equals(
      const Draft(text: '@Ash at six', mentions: [ash], answers: robins),
    );
    check(await box('reef', 'm2')).equals(const Draft(text: 'In the thread'));
    check(await box('reef', 'm3')).equals(const Draft());
    check(await box('cove')).equals(const Draft());

    // What isn't named stays.
    await drafts.save(DraftSave(channelId: 'reef', account: ada));
    check((await box('reef')).text).equals('@Ash at six');
    check((await box('reef')).answers).equals(robins);

    // Sent, or cleared.
    await drafts.save(DraftSave(channelId: 'reef', text: '', account: ada));
    check(await box('reef')).equals(const Draft());
    check((await box('reef', 'm2')).text).equals('In the thread');
    // Left, or deleted.
    await next.container.read(channelDraftsProvider).channelGone('reef');
    check(await box('reef', 'm2')).equals(const Draft());
  });

  test('are stored with what they answer, or not at all', () async {
    final (runtime, drafts) = await start();
    final ada = await signIn(runtime, 'ada');
    final db = runtime.container.read(appDatabaseProvider)!;
    await db.customStatement(
      'CREATE TRIGGER full BEFORE INSERT ON composer_drafts '
      "WHEN NEW.chat_id = 'answers' BEGIN SELECT RAISE(ABORT, 'full'); END",
    );
    final box = DraftSave(
      channelId: 'reef',
      text: 'At six',
      answers: robins,
      account: ada,
    );
    await check(drafts.save(box)).throws<Object>();
    check(await drafts.get(DraftRef(channelId: 'reef', account: ada)))
        .equals(const Draft());
    await db.customStatement('DROP TRIGGER full');
    check((await drafts.save(box)).stored).isTrue();
    check(await drafts.get(DraftRef(channelId: 'reef', account: ada)))
        .equals(const Draft(text: 'At six', answers: robins));
  });

  test('are no other person\'s on the same server', () async {
    final (runtime, drafts) = await start();
    final ada = await signIn(runtime, 'ada');
    final box = DraftSave(channelId: 'reef', text: 'At six', account: ada);
    await drafts.save(box);

    final ben = await signIn(runtime, 'ben');
    check(ben).not((it) => it.equals(ada));
    check(await drafts.get(DraftRef(channelId: 'reef', account: ben)))
        .equals(const Draft());
    // A window that still shows Ada's.
    for (final late in [
      () => drafts.get(DraftRef(channelId: 'reef', account: ada)),
      () => drafts.save(box),
    ]) {
      await check(late()).throws<RpcError>(
        (it) => it
            .has((error) => error.code, 'code')
            .equals(ConduitErrorCodes.sessionExpired),
      );
    }
    check(await drafts.get(DraftRef(channelId: 'reef', account: ben)))
        .equals(const Draft());
  });
}
