import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/models/folder.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/testing.dart';
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/fake.dart';
import 'package:test/test.dart';

const _folder = 'f1';

final _who = NotifierProvider<_Who, String>(_Who.new);

final class _Who extends Notifier<String> {
  @override
  String build() => 'linnet';

  set now(String who) => state = who;
}

/// The folder, own or shared to the account, whose icon can change.
final class _Folders extends Folders {
  _Folders({required this.shared});

  final bool shared;

  Folder _with(String? icon) => Folder(
    id: _folder,
    name: 'Field notes',
    shared: shared,
    meta: {'icon': ?icon},
  );

  @override
  Future<List<Folder>> build() async => [_with(null)];

  void setIcon(String icon) => state = AsyncData([_with(icon)]);
}

/// Lists [chats] with whose they are, once [held] is over where there is one.
final class _Api extends Fake implements ApiService {
  Map<String, String> chats = {'theirs': 'wren'};
  Completer<void>? held;
  int asked = 0;

  @override
  Future<List<Map<String, dynamic>>> getSharedFolderChats(
    String folderId, {
    int maxPages = 50,
  }) async {
    asked++;
    final now = chats;
    await held?.future;
    return [
      for (final MapEntry(key: id, value: owner) in now.entries)
        {
          'id': id,
          'title': id,
          'user_id': owner,
          'updated_at': 1,
          'created_at': 1,
        },
    ];
  }
}

/// A folder's chats: this device's, and those the server lists in it.
void main() {
  late AppDatabase db;
  late _Api api;
  late _Folders folders;
  late ProviderContainer container;

  Future<void> stores(String id, {String? folder = _folder}) => db
      .into(db.chats)
      .insert(
        ChatsCompanion.insert(
          id: id,
          title: id,
          folderId: Value(folder),
          createdAt: 1,
          updatedAt: 2,
        ),
      );
  Future<void> drops(String id) =>
      (db.delete(db.chats)..where((chat) => chat.id.equals(id))).go();

  /// The folder shown, as [chats] are listed in it and nothing is read any more.
  Future<void> open({
    required bool shared,
    Map<String, String> chats = const {'theirs': 'wren'},
    List<String> stored = const [],
  }) async {
    db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    for (final id in stored) {
      await stores(id);
    }
    api = _Api()..chats = chats;
    folders = _Folders(shared: shared);
    container = ProviderContainer(
      retry: (_, _) => null,
      overrides: [
        ...openWebUiStorageOpenOverrides(database: db),
        apiServiceProvider.overrideWithValue(api),
        foldersProvider.overrideWith(() => folders),
        reviewerModeProvider.overrideWithValue(false),
        isAuthenticatedProvider2.overrideWith((ref) => true),
        currentUserProvider2.overrideWith((ref) {
          final who = ref.watch(_who);
          return User(
            id: who,
            username: who,
            email: '$who@tern.example',
            role: 'user',
          );
        }),
      ],
    );
    addTearDown(container.dispose);
    await container.read(foldersProvider.future);
    container.listen(
      folderConversationSummariesProvider(_folder),
      (_, _) {},
      onError: (_, _) {},
    );
    await pumpEventQueue();
  }

  List<String>? shown() => container
      .read(folderConversationSummariesProvider(_folder))
      .value
      ?.map((chat) => chat.id)
      .toList();

  /// The folder is read again, and the server's answer is held back.
  Future<Completer<void>> readsAgain() async {
    final held = api.held = Completer<void>()..future.ignore();
    container.read(conversationsProvider.notifier).refreshFolderConversations();
    await pumpEventQueue();
    return held;
  }

  Future<void> answers(Completer<void> held) async {
    api.held = null;
    held.complete();
    await pumpEventQueue();
  }

  Future<void> fails(Completer<void> held) async {
    held.completeError(StateError('offline'));
    await pumpEventQueue();
  }

  for (final shared in [true, false]) {
    final whose = shared ? 'a shared folder' : 'an own folder';

    test('$whose has the rows of now while the server is asked again, and the '
        "others' stay", () async {
      await open(
        shared: shared,
        chats: {'theirs': 'wren', if (shared) 'mine': 'linnet'},
        stored: ['local:mine', if (shared) 'mine'],
      );
      check(shown())
          .isNotNull()
          .unorderedEquals(['local:mine', 'theirs', if (shared) 'mine']);
      await drops('local:mine');
      await drops('mine');
      await stores('local:new');
      api.chats = {'another': 'wren'};
      final held = await readsAgain();
      check(shown()).isNotNull().unorderedEquals(['local:new', 'theirs']);
      await answers(held);
      check(shown()).isNotNull().unorderedEquals(['local:new', 'another']);
    });

    test("another icon of $whose has the server asked nothing", () async {
      await open(shared: shared);
      final asked = api.asked;
      final seen = <List<String>?>[];
      container.listen(
        folderConversationSummariesProvider(_folder),
        (_, _) => seen.add(shown()),
      );
      folders.setIcon('sailboat');
      await pumpEventQueue();
      check(api.asked).equals(asked);
      check(seen.where((ids) => !(ids?.contains('theirs') ?? false))).isEmpty();
    });

    test("the others' chats in $whose stay where the server can't be reached "
        'again', () async {
      await open(shared: shared, stored: ['local:mine']);
      final held = await readsAgain();
      await drops('local:mine');
      await fails(held);
      await fails(await readsAgain());
      check(shown()).isNotNull().deepEquals(['theirs']);
    });

    test(
      'the next account sees nothing of $whose as the last one had it',
      () async {
        await open(shared: shared, stored: ['local:mine']);
        await drops('local:mine');
        final held = api.held = Completer<void>()..future.ignore();
        container.read(_who.notifier).now = 'heron';
        await pumpEventQueue();
        check(shown() ?? const []).isEmpty();
        await fails(held);
        check(shown() ?? const []).isEmpty();
      },
    );
  }

  test("a chat of one's own that this device doesn't have yet is listed, also "
      'while the server is asked again', () async {
    await open(shared: true, chats: {'theirs': 'wren', 'phone': 'linnet'});
    check(shown()).isNotNull().unorderedEquals(['theirs', 'phone']);
    final held = await readsAgain();
    check(shown()).isNotNull().unorderedEquals(['theirs', 'phone']);
    await fails(held);
    check(shown()).isNotNull().unorderedEquals(['theirs', 'phone']);
  });

  test('a chat that has just been moved into a shared folder, or got its id, '
      'stays until the server lists it', () async {
    await open(shared: true, stored: ['local:moth']);
    await stores('heron', folder: null);
    await db.chatsDao.updateEnvelopeWithOutbox(
      'heron',
      folderId: const Value(_folder),
      enqueue: true,
    );
    await pumpEventQueue();
    check(shown())
        .isNotNull()
        .unorderedEquals(['local:moth', 'heron', 'theirs']);

    api.chats = {'theirs': 'wren', 'heron': 'linnet', 'moth': 'linnet'};
    await db.delete(db.outboxOps).go();
    await drops('local:moth');
    await stores('moth');
    final held = await readsAgain();
    check(shown()).isNotNull().unorderedEquals(['moth', 'heron', 'theirs']);
    await answers(held);
    check(
      container.read(folderConversationSummariesProvider(_folder)).isLoading,
    ).isFalse();
    check(shown()).isNotNull().unorderedEquals(['moth', 'heron', 'theirs']);
  });

  test(
    'a shared folder that could not be read lists what the next answer has',
    () async {
      await open(shared: true);
      container.invalidate(folderConversationSummariesProvider(_folder));
      final held = api.held = Completer<void>()..future.ignore();
      container.read(_who.notifier).now = 'heron';
      await pumpEventQueue();
      await fails(held);
      check(
        container.read(folderConversationSummariesProvider(_folder)).hasError,
      ).isTrue();
      await answers(await readsAgain());
      check(shown()).isNotNull().deepEquals(['theirs']);
    },
  );

  test('read again, it is what the server says now, or fails', () async {
    await open(shared: true);
    Future<List<String>> again() async => [
      for (final chat in await readFolderConversationsAgain(container, _folder))
        chat.id,
    ];
    api.chats = {'another': 'wren'};
    check(await again()).deepEquals(['another']);
    api.held = Completer<void>()..future.ignore();
    api.held!.completeError(StateError('offline'));
    await check(again()).throws<StateError>();
  });
}
