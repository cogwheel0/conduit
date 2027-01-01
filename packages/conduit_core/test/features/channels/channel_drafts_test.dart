import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/channels/providers/channel_changes.dart';
import 'package:conduit_core/features/channels/providers/channel_providers.dart';
import 'package:conduit_core/features/channels/providers/channel_socket_handler.dart';
import 'package:conduit_core/models/channel.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/socket_service.dart';
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

/// What is typed in channels goes with them, and with the threads it is for.
void main() {
  late AppDatabase database;
  late _Server server;
  late _Socket socket;
  late ProviderContainer app;

  setUp(() async {
    database = AppDatabase(NativeDatabase.memory());
    addTearDown(database.close);
    server = _Server();
    socket = _Socket();
    app = ProviderContainer(
      overrides: [
        apiServiceProvider.overrideWithValue(server),
        socketServiceProvider.overrideWithValue(socket),
        appDatabaseProvider.overrideWithValue(database),
        openWebUiAuthSessionEpochProvider.overrideWithValue(Object()),
        currentUserProvider2.overrideWithValue(
          const User(
            id: 'ada',
            username: 'ada',
            email: 'ada@example.test',
            role: 'user',
          ),
        ),
        channelsListProvider.overrideWith(_Channels.new),
      ],
    );
    addTearDown(app.dispose);
    await app.read(channelsListProvider.future);
    app.listen(channelSocketHandlerProvider, (_, _) {});
    app.read(channelSocketHandlerProvider.notifier).subscribe('reef');
    for (final (channel, box) in [
      ('reef', 'reef'),
      ('reef', 'answers'),
      ('reef', 'm1'),
      ('reef', 'm2'),
      ('cove', 'cove'),
      ('cove', 'm1'),
    ]) {
      await database.composerDraftsDao.saveDraft(
        scope: 'channel:$channel',
        chatId: box,
        content: 'words',
        updatedAt: 1,
      );
    }
    await database.composerRecordingsDao.create(
      id: 'r1',
      scope: 'channel:reef',
      chatId: 'm2',
      createdAt: 1,
    );
  });

  Future<List<String>> kept() async {
    await pumpEventQueue();
    return [
      for (final row in await database.select(database.composerDrafts).get())
        '${row.scope.split(':').last}/${row.chatId}',
      for (final row in await database.select(database.composerRecordings).get())
        'recording ${row.chatId}',
    ]..sort();
  }

  const all = [
    'cove/cove',
    'cove/m1',
    'recording m2',
    'reef/answers',
    'reef/m1',
    'reef/m2',
    'reef/reef',
  ];

  for (final (what, part) in <(String, Future<void> Function(ChannelsList))>[
    ('left', (channels) => channels.leave('reef')),
    ('deleted', (channels) => channels.delete('reef')),
  ]) {
    test('with a channel that is $what, if the server lets it', () async {
      check(await kept()).deepEquals(all);
      server.refuses = true;
      await check(part(app.read(channelsListProvider.notifier))).throws<Error>();
      check(await kept()).deepEquals(all);
      server.refuses = false;
      await part(app.read(channelsListProvider.notifier));
      check(await kept()).deepEquals(['cove/cove', 'cove/m1']);
    });
  }

  test('with the first message of its thread, deleted here', () async {
    final changes = app.read(channelChangesProvider.notifier);
    server.refuses = true;
    await check(changes.delete('reef', 'm1')).throws<Error>();
    check(await kept()).deepEquals(all);
    server.refuses = false;
    await changes.delete('reef', 'm1');
    check(await kept()).deepEquals([...all]..remove('reef/m1'));
  });

  test('with the first message of its thread, deleted by somebody else', () async {
    socket.deliver({
      'channel_id': 'reef',
      'data': {
        'type': 'message:delete',
        'data': {'id': 'm2'},
      },
    });
    check(await kept()).deepEquals(
      [...all]
        ..remove('reef/m2')
        ..remove('recording m2'),
    );
  });
}

class _Channels extends ChannelsList {
  @override
  Future<List<Channel>> build() async => const [
    Channel(id: 'reef', name: 'Reef'),
    Channel(id: 'cove', name: 'Cove'),
  ];
}

final class _Server implements ApiService {
  bool refuses = false;

  void _ask() {
    if (refuses) throw StateError('refused');
  }

  @override
  Future<bool> updateMemberActiveStatus(
    String channelId, {
    required bool isActive,
  }) async {
    _ask();
    return true;
  }

  @override
  Future<void> deleteChannel(String channelId) async => _ask();

  @override
  Future<void> deleteChannelMessage(String channelId, String messageId) async =>
      _ask();

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _Socket implements SocketService {
  SocketChannelEventHandler? _handler;

  void deliver(Map<String, dynamic> event) => _handler?.call(event, null);

  @override
  SocketEventSubscription addChannelEventHandler({
    String? conversationId,
    String? sessionId,
    bool requireFocus = true,
    required SocketChannelEventHandler handler,
  }) {
    _handler = handler;
    return SocketEventSubscription(() => _handler = null);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}
