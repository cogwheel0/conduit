import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show chatMessagesProvider;
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/features/hermes/models/hermes_session.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_api_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_session_open.dart';
import 'package:conduit_core/features/hermes/services/hermes_session_provenance.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:dio/dio.dart' show CancelToken;
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

/// A Hermes server that answers a change, or a list, when the test says so.
final class _Server extends HermesApiService {
  _Server()
    : super(
        config: const HermesConfig(
          enabled: true,
          baseUrl: 'https://hermes.example',
          apiKey: 'synthetic-key',
          connectionId: 'conn-1',
        ),
      );

  final rows = <String, Map<String, dynamic>>{
    for (final (day, id, title) in [
      (4, 'new', 'Newest'),
      (3, 'open', 'Tide tables'),
      (1, 'last', 'Oldest'),
    ])
      id: {'id': id, 'title': title, 'updated_at': '2026-01-0${day}T00:00:00Z'},
    'old': {
      'id': 'old',
      'title': 'Boat shed plans',
      'archived': true,
      'updated_at': '2026-01-02T00:00:00Z',
    },
  };

  /// The changes not answered yet, as they were asked.
  final asked = <Completer<void>>[];

  /// While set, a list is answered after it, as it was before.
  Future<void>? held;

  Future<List<Map<String, dynamic>>> _list({required bool archived}) async {
    final listed = [
      for (final row in rows.values)
        if ((row['archived'] == true) == archived) {...row},
    ];
    await held;
    return listed;
  }

  @override
  Future<List<Map<String, dynamic>>> listSessions({
    bool excludeScheduledRuns = false,
  }) => _list(archived: false);

  @override
  Future<List<Map<String, dynamic>>?> listArchivedSessions() =>
      _list(archived: true);

  @override
  Future<Map<String, dynamic>?> getSession(String id) async => rows[id];

  Future<void> _change(void Function() make) async {
    final answer = Completer<void>();
    asked.add(answer);
    await answer.future;
    make();
  }

  @override
  Future<void> deleteSession(String id, {CancelToken? cancelToken}) =>
      _change(() => rows.remove(id));

  @override
  Future<void> renameSession(String id, String title) =>
      _change(() => rows[id]?['title'] = title);

  @override
  Future<void> setSessionFlags(
    String id, {
    bool? pinned,
    bool? archived,
    bool? hidden,
    bool? unread,
  }) => _change(
    () => rows[id]!.addAll({
      'pinned': ?pinned,
      'archived': ?archived,
      'hidden': ?hidden,
      'unread': ?unread,
    }),
  );
}

final class _InUse extends Notifier<_Server> {
  _InUse(this.first);

  final _Server first;

  @override
  _Server build() => first;

  void use(_Server server) => state = server;
}

typedef _Change = Future<void> Function(
  _Lists lists,
  HermesSessionSummary session,
);

/// Both lists, watched as a phone's drawer watches them.
final class _Lists {
  _Lists._(this.server, this.container, this._inUse) {
    container
      ..listen(hermesSessionsProvider, (_, _) => _drawn = _rows())
      ..listen(hermesArchivedSessionsProvider, (_, _) => _drawn = _rows());
  }

  static Future<_Lists> read() async {
    final database = AppDatabase(NativeDatabase.memory());
    addTearDown(database.close);
    final server = _Server();
    final inUse = NotifierProvider<_InUse, _Server>(() => _InUse(server));
    final container = ProviderContainer(
      overrides: [
        hermesApiServiceProvider.overrideWith((ref) => ref.watch(inUse)),
        directLocalDatabaseProvider.overrideWithValue(database),
      ],
    );
    addTearDown(container.dispose);
    final lists = _Lists._(server, container, inUse);
    await lists.readAgain();
    return lists;
  }

  final _Server server;
  final ProviderContainer container;
  final NotifierProvider<_InUse, _Server> _inUse;
  String _drawn = '';

  void use(_Server server) => container.read(_inUse.notifier).use(server);

  HermesSessionsController get chats =>
      container.read(hermesSessionsProvider.notifier);

  Future<void> readAgain() async {
    container
      ..invalidate(hermesSessionsProvider)
      ..invalidate(hermesArchivedSessionsProvider);
    await container.read(hermesSessionsProvider.future);
    await container.read(hermesArchivedSessionsProvider.future);
    await pumpEventQueue();
  }

  /// What was drawn when something last said that the lists changed: a star for
  /// a pinned one, the archive behind the bar.
  Future<String> drawn() async {
    await pumpEventQueue();
    return _drawn;
  }

  String _rows() {
    String of({required bool archived}) => [
      for (final row in hermesSessionRowsOf(
        container.read(hermesApiServiceProvider),
        container.read(
          archived ? hermesArchivedSessionsProvider : hermesSessionsProvider,
        ),
        archived: archived,
      ))
        '${row.pinned ? '*' : ''}${row.title}',
    ].join(', ');
    return '${of(archived: false)} | ${of(archived: true)}';
  }

  HermesSessionSummary session(String id) => hermesListedSession(
    id,
    container.read(hermesApiServiceProvider),
    sessions: container.read(hermesSessionsProvider),
    archived: container.read(hermesArchivedSessionsProvider),
  )!;

  void open(String id) => container
      .read(activeConversationProvider.notifier)
      .set(
        markNativeHermesConversation(
          Conversation(
            id: 'local:hermes_$id',
            title: session(id).title,
            createdAt: DateTime.utc(2026),
            updatedAt: DateTime.utc(2026),
            metadata: {'hermesSessionId': id},
          ),
        ),
      );

  String? get openTitle => container.read(activeConversationProvider)?.title;
}

/// [change], refused or not, whose failure the test does not look at.
Future<bool> _made(Future<void> change) =>
    change.then((_) => true, onError: (Object _) => false);

const _asListed = 'Newest, Tide tables, Oldest | Boat shed plans';

void main() {
  setUp(() => PreferencesStore.debugOverride(InMemoryKeyValueStore()));
  tearDown(PreferencesStore.debugReset);

  Future<void> rename(_Lists l, HermesSessionSummary s) =>
      l.chats.rename(s.id, 'Harbour tides');
  Future<void> delete(_Lists l, HermesSessionSummary s) =>
      deleteHermesSessionLeavingIt(l.container, s.id);

  for (final (name, id, change, shown) in <(String, String, _Change, String)>[
    (
      'rename',
      'open',
      rename,
      'Newest, Harbour tides, Oldest | Boat shed plans',
    ),
    (
      'pin',
      'open',
      (l, s) => l.chats.setPinned(s, true),
      'Newest, *Tide tables, Oldest | Boat shed plans',
    ),
    (
      'archive',
      'open',
      (l, s) => l.chats.setArchived(s, true),
      'Newest, Oldest | Tide tables, Boat shed plans',
    ),
    (
      'bring back',
      'old',
      (l, s) => l.chats.setArchived(s, false),
      'Newest, Tide tables, Boat shed plans, Oldest | ',
    ),
    (
      'hide',
      'open',
      (l, s) => l.chats.setHidden(s, true),
      'Newest, Oldest | Boat shed plans',
    ),
    ('delete', 'open', delete, 'Newest, Oldest | Boat shed plans'),
  ]) {
    test('$name shows before Hermes answers, through any list read, and stays '
        'once it is made', () async {
      final lists = await _Lists.read();
      final before = Completer<void>();
      lists.server.held = before.future;
      final reading = lists.readAgain();
      await pumpEventQueue();

      final made = _made(change(lists, lists.session(id)));
      check(await lists.drawn()).equals(shown);
      // The read that began before ends, and one begins and ends meanwhile.
      before.complete();
      await reading;
      check(await lists.drawn()).equals(shown);
      lists.server.held = null;
      await lists.readAgain();
      check(await lists.drawn()).equals(shown);

      final after = Completer<void>();
      lists.server.held = after.future;
      lists.server.asked.single.complete();
      check(await made).isTrue();
      check(await lists.drawn()).equals(shown);
      after.complete();
      check(await lists.drawn()).equals(shown);
    });

    test('$name refused is as it was, with what another device changed '
        'meanwhile', () async {
      final lists = await _Lists.read();
      final made = _made(change(lists, lists.session(id)));
      check(await lists.drawn()).equals(shown);
      lists.server.rows['last']!['title'] = 'Least recent';
      lists.server.rows[id]!['title'] = 'Named elsewhere';
      await lists.readAgain();

      lists.server.asked.single.completeError(StateError('refused'));
      check(await made).isFalse();
      final was = id == 'old' ? 'Boat shed plans' : 'Tide tables';
      check(await lists.drawn()).equals(
        _asListed
            .replaceFirst('Oldest', 'Least recent')
            .replaceFirst(was, 'Named elsewhere'),
      );
    });
  }

  test('two renames go out one after the other, and a refused one takes only '
      'itself back', () async {
    for (final (firstMade, secondMade, title) in [
      (true, true, 'Second'),
      (false, true, 'Second'),
      (true, false, 'First'),
      (false, false, 'Tide tables'),
    ]) {
      final lists = await _Lists.read();
      lists.open('open');
      final first = _made(lists.chats.rename('open', 'First'));
      final second = _made(lists.chats.rename('open', 'Second'));
      // Neither a pin nor another session waits for them.
      final pin = _made(lists.chats.setPinned(lists.session('open'), true));
      final other = _made(lists.chats.rename('last', 'Other'));
      const both = 'Newest, Second, Other | Boat shed plans';
      check(await lists.drawn()).equals(both.replaceFirst('S', '*S'));
      check(lists.openTitle).equals('Second');
      check(lists.server.asked).length.equals(3);
      lists.server.asked[1].completeError(StateError('refused'));
      check(await pin).isFalse();
      lists.server.asked[2].complete();
      check(await other).isTrue();
      check(await lists.drawn()).equals(both);

      void answer(Completer<void> asked, bool made) =>
          made ? asked.complete() : asked.completeError(StateError('refused'));
      answer(lists.server.asked[0], firstMade);
      check(await first).equals(firstMade);
      check(await lists.drawn()).equals(both);
      check(lists.openTitle).equals('Second');
      answer(lists.server.asked[3], secondMade);
      check(await second).equals(secondMade);
      check(await lists.drawn()).equals(both.replaceFirst('Second', title));
      check(lists.openTitle).equals(title);
    }
  });

  test('a delete waits for no other change, and the late answer to one does '
      'not bring the session back', () async {
    for (final renameMade in [true, false]) {
      final lists = await _Lists.read();
      final renamed = _made(rename(lists, lists.session('open')));
      final deleted = _made(delete(lists, lists.session('open')));
      const without = 'Newest, Oldest | Boat shed plans';
      check(await lists.drawn()).equals(without);
      lists.server.asked[1].complete();
      check(await deleted).isTrue();
      check(await lists.drawn()).equals(without);
      renameMade
          ? lists.server.asked[0].complete()
          : lists.server.asked[0].completeError(StateError('refused'));
      await renamed;
      check(await lists.drawn()).equals(without);
    }
  });

  for (final (name, id, change, without) in <(String, String, _Change, String)>[
    (
      'archive',
      'open',
      (l, s) => l.chats.setArchived(s, true),
      'Newest, Oldest | Boat shed plans',
    ),
    (
      'bring back',
      'old',
      (l, s) => l.chats.setArchived(s, false),
      'Newest, Tide tables, Oldest | ',
    ),
  ]) {
    test('a session deleted while its $name is out is in neither list, however '
        'late and whatever the answer', () async {
      for (final made in [true, false]) {
        final lists = await _Lists.read();
        final changing = _made(change(lists, lists.session(id)));
        await lists.drawn();
        final deleted = _made(delete(lists, lists.session(id)));
        await lists.drawn();
        lists.server.asked[1].complete();
        check(await deleted).isTrue();
        check(await lists.drawn()).equals(without);
        await lists.readAgain();
        check(await lists.drawn()).equals(without);

        // No list is read in between: only what is kept here is shown.
        final after = Completer<void>();
        lists.server.held = after.future;
        lists.server.rows[id] = {'id': id};
        made
            ? lists.server.asked[0].complete()
            : lists.server.asked[0].completeError(StateError('refused'));
        await changing;
        check(await lists.drawn()).equals(without);
        lists.server.rows.remove(id);
        after.complete();
      }
    });
  }

  test('an archived chat whose rename is refused is called what another device '
      'named it meanwhile', () async {
    final lists = await _Lists.read();
    lists.open('old');
    final made = _made(rename(lists, lists.session('old')));
    lists.server.rows['old']!['title'] = 'Named elsewhere';
    await lists.readAgain();
    check(lists.openTitle).equals('Harbour tides');
    lists.server.asked.single.completeError(StateError('refused'));
    await made;
    check(lists.openTitle).equals('Named elsewhere');
  });

  test('the open chat has the new title at once, and the one Hermes has once '
      'that is refused', () async {
    final lists = await _Lists.read();
    lists.open('open');
    final made = _made(rename(lists, lists.session('open')));
    check(lists.openTitle).equals('Harbour tides');
    lists.server.rows['open']!['title'] = 'Named elsewhere';
    await lists.readAgain();
    check(lists.openTitle).equals('Harbour tides');
    lists.server.asked.single.completeError(StateError('refused'));
    await made;
    check(lists.openTitle).equals('Named elsewhere');
  });

  test('the open chat closes as its session is deleted, a new one with Hermes '
      'in its place, and is not opened again where that is refused', () async {
    final lists = await _Lists.read();
    // What has the message box show an opened chat's model.
    lists.container.listen(chatMessagesProvider, (_, _) {});
    final hermes = hermesSyntheticModel(name: 'Hermes');
    lists.container.read(selectedModelProvider.notifier).set(hermes);
    lists.open('open');
    final made = _made(delete(lists, lists.session('open')));
    await pumpEventQueue();
    check(lists.openTitle).isNull();
    lists.server.asked.single.completeError(StateError('refused'));
    check(await made).isFalse();
    check(await lists.drawn()).equals(_asListed);
    check(lists.openTitle).isNull();
    check(lists.container.read(selectedModelProvider)?.id).equals(hermes.id);
  });

  test(
    'another connection shows nothing of it, and is asked nothing',
    () async {
      final lists = await _Lists.read();
      final first = _made(rename(lists, lists.session('open')));
      final waits = _made(lists.chats.rename('open', 'Again'));
      final other = _Server();
      lists.use(other);
      await lists.readAgain();
      check(await lists.drawn()).equals(_asListed);
      lists.server.asked.single.complete();
      await first;
      check(await waits).isFalse();
      check(await lists.drawn()).equals(_asListed);
      check(other.asked).isEmpty();
      check(lists.server.asked).length.equals(1);
    },
  );
}
