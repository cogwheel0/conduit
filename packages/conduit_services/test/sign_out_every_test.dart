@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/database/mappers/chat_blob_mapper.dart';
import 'package:conduit_core/features/librechat/models/librechat_account.dart';
import 'package:conduit_core/features/librechat/models/librechat_server.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart';
import 'package:conduit_core/features/librechat/services/librechat_auth_service.dart';
import 'package:conduit_core/providers/kept_only_here.dart'
    show keptOnlyHereLimitProvider;
import 'package:conduit_core/providers/openwebui_accounts_controller.dart'
    show accountChangeReplyGuardProvider;
import 'package:conduit_core/testing.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_owui_auth_server.dart';

/// Signing out of every account on the Mac, and what it says before.
void main() {
  late CoreRuntime runtime;
  late AccountsService accounts;
  late ProfileService profile;
  late String openWebUi;
  late String libreChat;
  // A reply is being written in the account in charge.
  late bool replying;

  Future<void> chat(AppDatabase database, String id) =>
      database.chatsDao.upsertLocalOnlyChat(
        rows: ChatBlobMapper.blobToRows(
          blob: {
            'title': 'Kettle',
            'history': {'currentId': null, 'messages': <String, dynamic>{}},
          },
          chatId: id,
          title: 'Kettle',
          createdAt: 1,
          updatedAt: 1,
        ),
      );

  setUp(() async {
    replying = false;
    final temporary = Directory.systemTemp.createTempSync('sign-out-every');
    addTearDown(() => temporary.deleteSync(recursive: true));
    final fake = FakeLibreChatServer()
      ..addUser(email: 'avery@example.com', password: 'pw');
    runtime = await startTestCore(
      temporary,
      overrides: [
        libreChatHttpAdapterProvider.overrideWithValue(fake),
        accountChangeReplyGuardProvider.overrideWithValue(() => replying),
        // The databases are real, and a busy machine may take its time.
        keptOnlyHereLimitProvider.overrideWithValue(const Duration(days: 1)),
      ],
    );
    addTearDown(runtime.dispose);
    final owui = await FakeOwuiAuthServer.start(
      users: const {
        'ada@example.com': (id: 'user-ada', name: 'Ada', password: 'pw'),
      },
    );
    addTearDown(owui.close);
    final app = runtime.container;
    accounts = AccountsService(app, events: EventBus());
    addTearDown(accounts.dispose);
    final auth = AuthService(app);
    addTearDown(auth.dispose);
    profile = ProfileService(app, accounts: accounts);

    final server = LibreChatServer(baseUrl: fake.baseUrl);
    final signIn = LibreChatAuthService(server, adapter: fake);
    addTearDown(signIn.close);
    final signedIn = await signIn.signIn(
      email: 'avery@example.com',
      password: 'pw',
    ) as LibreChatSignedIn;
    libreChat = (await app
            .read(libreChatAccountsProvider)
            .saveSignedIn(
              server: server,
              session: signedIn.session,
              activate: false,
            ))
        .id;
    await accounts.add(
      AddAccount(
        server: ServerDraft(name: 'Loom', url: owui.url),
      ),
    );
    await auth.loginWithPassword(
      const PasswordLogin(username: 'ada@example.com', password: 'pw'),
    );
    openWebUi = (await accounts.list()).activeAccountId!;
    final opened = Completer<void>();
    final opening = app.listen(appDatabaseProvider, (_, database) {
      if (database != null && !opened.isCompleted) opened.complete();
    }, fireImmediately: true);
    await opened.future.whenComplete(opening.close);
  });

  for (final libreChatInCharge in [false, true]) {
    test('it signs out of LibreChat, too, with '
        '${libreChatInCharge ? 'LibreChat' : 'Open WebUI'} in charge, and '
        'leaves the chats of the device', () async {
      final app = runtime.container;
      await chat(app.read(directLocalDatabaseProvider), 'device');
      await app
          .read(libreChatRegistryStoreProvider)
          .update(
            (current) => LibreChatRegistry(
              accounts: current.accounts,
              activeId: current.activeId,
              unread: [
                LibreChatUnreadAccount(const {
                  'server': {'baseUrl': 'https://tide.example.com'},
                }),
              ],
            ),
          );
      app.invalidate(libreChatRegistryProvider);
      if (libreChatInCharge) {
        await accounts.switchTo(AccountRef(accountId: libreChat));
      }

      final done = await profile.signOutAll(const SignOutAll(force: true));

      check(done.outcome).equals(AccountChangeOutcome.done);
      final left = await accounts.list();
      check(left.accounts).isEmpty();
      check(left.libreChatAccounts).isEmpty();
      check(left.unreadLibreChatAccounts).isEmpty();
      check(await app.read(deviceChatsExistProvider)()).isTrue();
    });
  }

  for (final libreChatInCharge in [false, true]) {
    test('a reply being written is asked about before any account goes, with '
        '${libreChatInCharge ? 'LibreChat' : 'Open WebUI'} in charge', () async {
      if (libreChatInCharge) {
        await accounts.switchTo(AccountRef(accountId: libreChat));
      }
      replying = true;

      final asked = await profile.signOutAll(const SignOutAll());

      check(asked.outcome).equals(AccountChangeOutcome.blockedByActiveReply);
      final all = await accounts.list();
      check(asked.accounts).equals(all);
      check(all.accounts.map((a) => a.id)).deepEquals([openWebUi]);
      check(all.libreChatAccounts.map((a) => a.id)).deepEquals([libreChat]);

      final done = await profile.signOutAll(const SignOutAll(force: true));
      check(done.outcome).equals(AccountChangeOutcome.done);
      final left = await accounts.list();
      check([...left.accounts, ...left.libreChatAccounts]).isEmpty();
    });
  }

  test('what it deletes that no server has is told, of the accounts '
      'alone', () async {
    final app = runtime.container;
    Future<KeptOnlyHereDto> ask([String? id]) =>
        accounts.keptOnlyHere(KeptOnlyHereQuery(accountId: id));
    // They stay on a Mac.
    await chat(app.read(directLocalDatabaseProvider), 'device');
    const nothing = KeptOnlyHereDto(chats: false, notes: false);
    check(await ask()).equals(nothing);

    await chat(app.read(appDatabaseProvider)!, 'local:kettle');
    const chats = KeptOnlyHereDto(chats: true, notes: false);
    check(await ask()).equals(chats);
    check(await ask(openWebUi)).equals(chats);
    check(await ask(libreChat)).equals(nothing);
  });
}
