part of 'chat_conversation_mutations_test.dart';

/// The account in charge, switched by a test.
final class _InCharge extends Notifier<String> {
  @override
  String build() => 'home';

  void use(String id) => state = id;
}

final _inCharge = NotifierProvider<_InCharge, String>(_InCharge.new);

final class _NeverSettled extends SettledActiveAccountId {
  @override
  String? build() => null;
}

void _markAllReadCases({
  required AppDatabase Function() server,
  required AppDatabase Function() direct,
  required ProviderContainer Function({
    required List<String> pulls,
    Override? apiOverride,
    List<Override>? storageOverrides,
    List<Override> extraOverrides,
  })
  containerWith,
  required Future<void> Function(
    String id, {
    required String title,
    int updatedAt,
    bool archived,
    String? owner,
  })
  seedServer,
  required Future<void> Function(
    String id, {
    required String title,
    int updatedAt,
  })
  seedDirect,
  required Future<void> Function(
    ProviderContainer container,
    bool Function(List<Conversation> list) shows,
  )
  listShows,
}) {
  group('markAllConversationsRead', () {
    Future<int?> storedReadAt(AppDatabase db, String id) async =>
        (await db.chatsDao.getChat(id))!.lastReadAt;

    final signedIn = currentUserProvider2.overrideWithValue(
      const User(
        id: 'me',
        username: 'me',
        email: 'me@example.test',
        role: 'user',
      ),
    );

    test('with no signed-in user known yet, nothing is sent and nothing is '
        'marked', () async {
      final api = _MutationApi();
      final container = containerWith(
        pulls: <String>[],
        apiOverride: apiServiceProvider.overrideWithValue(api),
      );
      await seedServer('dated', title: 'Dated', updatedAt: 100);

      await check(markAllConversationsRead(container)).throws<StateError>();
      check(api.markAllReadCalls).equals(0);
      check(await storedReadAt(server(), 'dated')).isNull();
    });

    test("with LibreChat in charge, its chats here alone, and nothing sent "
        'to Open WebUI', () async {
      final api = _MutationApi();
      final libreChat = AppDatabase(NativeDatabase.memory());
      addTearDown(libreChat.close);
      await libreChat.chatsDao.upsertServerChat(
        rows: _rows('lc', title: 'LibreChat', updatedAt: 80),
      );
      final container = containerWith(
        pulls: <String>[],
        apiOverride: apiServiceProvider.overrideWithValue(api),
        extraOverrides: [
          primaryAccountKindProvider.overrideWithValue(
            PrimaryAccountKind.libreChat,
          ),
          libreChatDatabaseProvider.overrideWithValue(libreChat),
        ],
      );
      await seedServer('dated', title: 'Dated', updatedAt: 100);

      await markAllConversationsRead(container);

      check(api.markAllReadCalls).equals(0);
      check(await storedReadAt(libreChat, 'lc')).equals(80);
      check(await storedReadAt(server(), 'dated')).isNull();
    });
    test("reads the account's active chats after the server has, as the "
        'server reads them', () async {
      final api = _MutationApi();
      final container = containerWith(
        pulls: <String>[],
        apiOverride: apiServiceProvider.overrideWithValue(api),
        extraOverrides: [signedIn],
      );
      await seedServer('dated', title: 'Dated', updatedAt: 100);
      await seedServer('old', title: 'Old', updatedAt: 90, archived: true);
      await seedDirect('device', title: 'On this device');

      await listShows(container, (l) => l.any((c) => c.id == 'dated'));
      final all = container.read(unansweredAllReadsProvider.notifier);
      final dots = <bool>[];
      container.listen(unansweredAllReadsProvider, (_, _) {
        final list = container.read(conversationsProvider).requireValue;
        final chat = list.singleWhere((chat) => chat.id == 'dated');
        dots.add(isConversationUnread(chat) && !all.reads(chat));
      });

      await markAllConversationsRead(container);

      // At the press, and as it ends.
      check(dots).deepEquals([false, false]);

      check(api.markAllReadCalls).equals(1);
      check(await storedReadAt(server(), 'dated')).equals(100);
      // Open WebUI's own leaves archived chats as they were.
      check(await storedReadAt(server(), 'old')).isNull();
      // Only the account in charge: the on-device chats are another store.
      check(await storedReadAt(direct(), 'device')).isNull();
    });

    test('a Mark as Unread pressed while it is out reaches the server after '
        'it, so the server keeps it unread', () async {
      final api = _MutationApi()..markAllGate = Completer<void>();
      final container = containerWith(
        pulls: <String>[],
        apiOverride: apiServiceProvider.overrideWithValue(api),
        extraOverrides: [signedIn],
      );
      await seedServer('dated', title: 'Dated', updatedAt: 100);
      await listShows(container, (l) => l.any((c) => c.id == 'dated'));

      final all = markAllConversationsRead(container);
      await api.markAllArrived.future;
      final unread = markConversationUnread(
        container,
        _openWebUiScoped('dated'),
      );
      await pumpEventQueue();
      // Behind the bulk read, still out.
      check(api.serverWrites).deepEquals(['mark all']);

      api.markAllGate!.complete();
      await all;
      await unread;
      check(api.serverWrites).deepEquals(['mark all', 'unread dated']);
    });

    test("the account's client replaced while it is out: a Mark as Unread "
        'sent on the new one still reaches the server after it', () async {
      final before = _MutationApi()..markAllGate = Completer<void>();
      final after = _MutationApi();
      // As the app's provider: a renewed token builds another client.
      final container = containerWith(
        pulls: <String>[],
        apiOverride: apiServiceProvider.overrideWith(
          (ref) => ref.watch(apiAuthTokenMirrorProvider) == 'renewed'
              ? after
              : before,
        ),
        extraOverrides: [signedIn],
      );
      await seedServer('dated', title: 'Dated', updatedAt: 100);
      await listShows(container, (l) => l.any((c) => c.id == 'dated'));

      final all = markAllConversationsRead(container);
      await before.markAllArrived.future;
      container.read(apiAuthTokenMirrorProvider.notifier).set('renewed', account: null);
      check(container.read(apiServiceProvider)).identicalTo(after);
      final unread = markConversationUnread(
        container,
        _openWebUiScoped('dated'),
      );
      await pumpEventQueue();
      check(after.serverWrites, because: 'behind the bulk read').isEmpty();

      before.markAllGate!.complete();
      await all;
      await unread;
      check(after.serverWrites).deepEquals(['unread dated']);
    });

    test("the account's client retired while a Mark as Unread waits: it "
        'is sent on the client the account has when its turn comes', () async {
      final before = _MutationApi()..markAllGate = Completer<void>();
      final after = _MutationApi();
      // As the app's provider: a renewed token builds another client and
      // closes the old one to new requests.
      final container = containerWith(
        pulls: <String>[],
        apiOverride: apiServiceProvider.overrideWith((ref) {
          final api = ref.watch(apiAuthTokenMirrorProvider) == 'renewed'
              ? after
              : before;
          ref.onDispose(api.dispose);
          return api;
        }),
        extraOverrides: [signedIn],
      );
      await seedServer('dated', title: 'Dated', updatedAt: 100);
      await listShows(container, (l) => l.any((c) => c.id == 'dated'));

      final all = markAllConversationsRead(container);
      await before.markAllArrived.future;
      final unread = markConversationUnread(
        container,
        _openWebUiScoped('dated'),
      );
      await pumpEventQueue();
      container.read(apiAuthTokenMirrorProvider.notifier).set('renewed', account: null);
      check(container.read(apiServiceProvider)).identicalTo(after);
      check(before.isDisposed).isTrue();

      before.markAllGate!.complete();
      await all;
      await unread;
      check(before.serverWrites).deepEquals(['mark all']);
      check(after.serverWrites).deepEquals(['unread dated']);
    });

    test('a chat shows as read until the server has refused, with nothing '
        'stored', () async {
      final api = _MutationApi()
        ..markAllGate = Completer<void>()
        ..failure = StateError('refused');
      final container = containerWith(
        pulls: <String>[],
        apiOverride: apiServiceProvider.overrideWithValue(api),
        extraOverrides: [signedIn],
      );
      await seedServer('dated', title: 'Dated', updatedAt: 100);
      bool shownRead() => container
          .read(unansweredAllReadsProvider.notifier)
          .reads(_conversation('dated').copyWith(updatedAt: DateTime.utc(1970)));

      final all = check(markAllConversationsRead(container)).throws<StateError>();
      await api.markAllArrived.future;
      check(shownRead()).isTrue();
      check(await storedReadAt(server(), 'dated')).isNull();
      api.markAllGate!.complete();
      await all;
      check(shownRead()).isFalse();
      check(await storedReadAt(server(), 'dated')).isNull();
    });

    test('the yes to one press shows only what that stored, not what a later '
        'one is still to read', () async {
      final api = _MutationApi()..markAllGate = Completer<void>();
      final container = containerWith(
        pulls: <String>[],
        apiOverride: apiServiceProvider.overrideWithValue(api),
        extraOverrides: [signedIn],
      );
      await seedServer('dated', title: 'Dated', updatedAt: 100);
      await listShows(container, (l) => l.any((c) => c.id == 'dated'));

      final first = markAllConversationsRead(container);
      await api.markAllArrived.future;
      await server().chatsDao.touchActivity('dated', 120);
      await listShows(
        container,
        (l) => l.single.updatedAt.millisecondsSinceEpoch == 120000,
      );
      final reads = <int?>[];
      container.listen(unansweredAllReadsProvider, (before, now) {
        if (now.length > before!.length) return;
        final list = container.read(conversationsProvider).requireValue;
        final read = list.single.lastReadAt?.millisecondsSinceEpoch;
        reads.add(read == null ? null : read ~/ 1000);
      });
      final second = markAllConversationsRead(container);
      await pumpEventQueue();
      api.markAllGate!.complete();
      await first;
      await second;
      check(reads).length.equals(2);
      check(reads.first).not((read) => read.equals(120));
      check(reads.last).equals(120);
    });

    // Both accounts list a chat of one id and date, as of a shared folder.
    for (final (name, settled, switches, shows) in [
      ('its own list shows at once', true, false, true),
      (
        'its own list shows at once, pressed before the account is settled',
        false,
        false,
        true,
      ),
      (
        "another account's list, in charge by then, does not",
        true,
        true,
        false,
      ),
      (
        "another account's list does not, pressed before the account is settled",
        false,
        true,
        false,
      ),
    ]) {
      test('what the server said yes to, $name', () async {
        final api = _MutationApi()..markAllGate = Completer<void>();
        final other = AppDatabase(NativeDatabase.memory());
        addTearDown(other.close);
        await other.chatsDao.upsertServerChat(
          rows: _rows('dated', title: 'Dated, theirs', updatedAt: 100),
        );
        final container = containerWith(
          pulls: <String>[],
          apiOverride: apiServiceProvider.overrideWithValue(api),
          storageOverrides: [
            openWebUiStorageOpenOverrides().first,
            appDatabaseProvider.overrideWith(
              (ref) => ref.watch(_inCharge) == 'home' ? server() : other,
            ),
          ],
          extraOverrides: [
            signedIn,
            activeServerProvider.overrideWith((ref) async {
              final id = ref.watch(_inCharge);
              return ServerConfig(id: id, name: id, url: 'https://$id.example');
            }),
            openWebUiAuthSessionEpochProvider.overrideWith(
              (ref) => (ref.watch(_inCharge),),
            ),
            if (!settled)
              settledActiveAccountIdProvider.overrideWith(_NeverSettled.new),
          ],
        );
        await seedServer('dated', title: 'Dated', updatedAt: 100);
        await listShows(container, (l) => l.any((c) => c.title == 'Dated'));
        final list = container.listen(conversationsProvider, (_, _) {});

        final all = markAllConversationsRead(container);
        await api.markAllArrived.future;
        if (switches) {
          container.read(_inCharge.notifier).use('shed');
          await listShows(
            container,
            (l) => l.any((c) => c.title == 'Dated, theirs'),
          );
        }
        bool? read;
        container.listen(unansweredAllReadsProvider, (_, _) {
          read = !isConversationUnread(list.read().requireValue.single);
        });
        api.markAllGate!.complete();
        await all;

        check(read).equals(shows);
        check(await storedReadAt(server(), 'dated')).equals(100);
        check(await storedReadAt(other, 'dated')).isNull();
      });
    }

    test('on-device chats, with no server, are read here', () async {
      final container = containerWith(
        pulls: <String>[],
        extraOverrides: [activeServerProvider.overrideWith((ref) => null)],
      );
      await container.read(activeServerProvider.future);
      await seedDirect('device', title: 'On this device', updatedAt: 120);

      check(markAllConversationsReadOffered(container)).isTrue();
      await markAllConversationsRead(container);

      check(await storedReadAt(direct(), 'device')).equals(120);
    });
  });
}
