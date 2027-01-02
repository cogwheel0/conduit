import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/auth/api_auth_interceptor.dart';
import 'package:conduit_core/features/channels/providers/channel_providers.dart';
import 'package:conduit_core/features/channels/providers/refused_channel_edits.dart';
import 'package:conduit_core/models/channel.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

void main() {
  late _Server server;
  late ProviderContainer container;

  setUp(() async {
    server = _Server();
    container = ProviderContainer(
      overrides: [apiServiceProvider.overrideWithValue(server)],
    );
    addTearDown(container.dispose);
    await container.read(channelsListProvider.future);
    container
        .read(activeChannelProvider.notifier)
        .set(Channel.fromJson({'id': 'reef', 'name': 'Reef'}));
  });

  ChannelsList list() => container.read(channelsListProvider.notifier);
  List<Channel> shown() => container.read(channelsListProvider).requireValue;
  List<String> ids() => [for (final channel in shown()) channel.id];
  bool muted(String id) =>
      shown().singleWhere((channel) => channel.id == id).isChannelMuted;
  Channel? open() => container.read(activeChannelProvider);

  test('a channel is muted at once, a read meanwhile keeps it so, and a '
      'refusal takes it back', () async {
    for (final refused in [false, true]) {
      final answer = list().updateMuted('reef', !refused);
      check(muted('reef')).equals(!refused);
      check(open()!.isChannelMuted).equals(!refused);

      // The server has not taken it yet.
      await list().refresh();
      list().setUserCount('reef', 7);
      check(muted('reef')).equals(!refused);

      final asked = await server.asked();
      if (refused) {
        asked.completeError(StateError('refused'));
        await check(answer).throws<StateError>();
      } else {
        asked.complete();
        await answer;
      }
      check(muted('reef')).isTrue();
      check(open()!.isChannelMuted).isTrue();
      check(shown().first.userCount).equals(7);
    }
  });

  for (final listed in [true, false]) {
    test(
      'of two changes to an open channel ${listed ? 'in the list' : 'without a row'} '
      'each refusal takes back its own',
      () async {
        final id = listed ? 'reef' : 'cove';
        container
            .read(activeChannelProvider.notifier)
            .set(Channel.fromJson({'id': id, 'name': 'Open'}));
        final first = check(list().updateMuted(id, true)).throws<StateError>();
        check(open()!.isChannelMuted).isTrue();
        final second = check(list().updateMuted(id, false))
            .throws<StateError>();
        check(open()!.isChannelMuted).isFalse();
        for (final answer in [first, second]) {
          (await server.asked()).completeError(StateError('refused'));
          await answer;
          check(open()!.isChannelMuted).isFalse();
        }
        // The user's other device muted it since.
        final third = check(list().updateMuted(id, true)).throws<StateError>();
        list().setMuted(id, true);
        (await server.asked()).completeError(StateError('refused'));
        await third;
        check(open()!.isChannelMuted).isTrue();
      },
    );
  }

  test('a refused change to a channel without a row, made before it was open, '
      'says nothing of the one that was open', () async {
    list().setMuted('reef', true);
    final answer = check(list().updateMuted('cove', true)).throws<StateError>();
    container
        .read(activeChannelProvider.notifier)
        .set(Channel.fromJson({'id': 'cove', 'name': 'Cove'}));
    (await server.asked()).completeError(StateError('refused'));
    await answer;
    check(open()!.isChannelMuted).isFalse();
  });

  for (final listed in [true, false]) {
    test('an edit of an open channel ${listed ? 'in the list' : 'without a row'} '
        'shows at once, also over a read, and a refusal takes back its own', () async {
      final id = listed ? 'reef' : 'cove';
      if (!listed) server.unlisted = {'id': 'cove', 'name': 'Reef'};
      final before = Channel.fromJson({'id': id, 'name': 'Reef', 'user_count': 4});
      container.read(activeChannelProvider.notifier).set(before);
      List<String> names() => [
        open()!.name,
        if (listed) shown().first.name,
      ];
      final first = list().edit(before, name: 'Shoal', description: '');
      check(names()).every((it) => it.equals('Shoal'));
      await list().refresh();
      list().setUserCount(id, 7);
      check(names()).every((it) => it.equals('Shoal'));

      // Its form was filled in with the name on its way.
      final second = check(
        list().edit(open()!, name: 'Shoal', description: 'Shallow'),
      ).throws<StateError>();
      check(open()!.description).equals('Shallow');
      (await server.asked()).complete();
      await first;
      check(open()!.description).equals('Shallow');
      (await server.asked()).completeError(StateError('refused'));
      await second;
      check(names()).every((it) => it.equals('Shoal'));
      check(open()!.description).isEmpty();
      if (listed) check(shown().first.userCount).equals(7);

      final third = check(
        list().edit(open()!, name: 'Bar', description: ''),
      ).throws<StateError>();
      (await server.asked()).completeError(StateError('refused'));
      await third;
      check(names()).every((it) => it.equals('Shoal'));

      await list().edit(open()!, name: 'Shoal', description: '');
      check(server.edits).equals(3);
    });
  }

  test('a channel opened while an edit or a mute of it is out shows that, and a '
      'refusal leaves what was read', () async {
    final before = shown().first;
    final refused = [
      check(
        list().edit(before, name: 'Shoal', description: ''),
      ).throws<StateError>(),
      check(list().updateMuted('reef', true)).throws<StateError>(),
    ];
    // Another person's description, which the list doesn't have yet.
    list().opened(before.copyWith(description: 'Tides', userCount: 9));
    check(open()!).equals(
      before.copyWith(
        name: 'Shoal',
        description: 'Tides',
        userCount: 9,
        isChannelMuted: true,
      ),
    );
    for (final one in refused) {
      (await server.asked()).completeError(StateError('refused'));
      await one;
    }
    check(open()!).equals(
      before.copyWith(description: 'Tides', userCount: 9),
    );
    // With nothing out, it is as it was read.
    check(list().opened(before)).equals(before);
    check(open()).equals(before);
  });

  test('a refused mute of a channel without a row leaves it as it was read '
      'meanwhile', () async {
    final cove = Channel.fromJson({'id': 'cove', 'name': 'Cove'});
    container.read(activeChannelProvider.notifier).set(cove);
    final refused = check(list().updateMuted('cove', true)).throws<StateError>();
    // Muted on another device since.
    list().opened(cove.copyWith(isChannelMuted: true));
    (await server.asked()).completeError(StateError('refused'));
    await refused;
    check(open()!.isChannelMuted).isTrue();
  });

  test('a channel made private shows so at once, and a refusal takes it back',
      () async {
    final edited = check(
      list().edit(shown().first, name: 'Reef', description: '', isPrivate: true),
    ).throws<StateError>();
    check(shown().first.isPrivate).isTrue();
    check(open()!.isPrivate).isTrue();
    (await server.asked()).completeError(StateError('refused'));
    await edited;
    check(shown().first.isPrivate).isFalse();
    check(open()!.isPrivate).isFalse();

    final again = list().edit(
      shown().first,
      name: 'Reef',
      description: '',
      isPrivate: true,
    );
    (await server.asked()).complete();
    await again;
    check(shown().first.isPrivate).isTrue();
    check(open()!.isPrivate).isTrue();
  });

  test('a refused edit is kept for the form, until the channel is edited again',
      () async {
    final row = shown().first;
    ChannelEdit? kept() =>
        container.read(refusedChannelEditsProvider).of('reef');
    Future<void> refused(Future<void> edit) async {
      final said = check(edit).throws<StateError>();
      (await server.asked()).completeError(StateError('refused'));
      await said;
    }

    await refused(
      list().edit(row, name: 'Shoal', description: '', isPrivate: true),
    );
    check(kept()).equals((name: 'Shoal', description: null, isPrivate: true));

    // Refused once another is on its way, it is the older one.
    final first = refused(list().edit(row, name: 'Bar', description: ''));
    final second = list().edit(row, name: 'Spit', description: '');
    await first;
    check(kept()).isNull();
    (await server.asked()).complete();
    await second;
    check(kept()).isNull();

    await refused(list().edit(row, name: 'Bar', description: ''));
    check(kept()).isNotNull();
    await list().edit(row, name: 'Reef', description: '');
    check(kept()).isNull();
  });

  test('a list read before an edit and answered after it does not undo it', () async {
    final held = server.held = Completer<void>();
    final reading = list().refresh();
    await pumpEventQueue();
    server.held = null;
    final edited = list().edit(shown().first, name: 'Shoal', description: '');
    (await server.asked()).complete();
    await edited;
    held.complete();
    await reading;
    await pumpEventQueue();
    check(shown().first.name).equals('Shoal');
  });

  test('a channel left or deleted goes at once, and a refusal brings it back '
      'with what came meanwhile', () async {
    for (final go in [list().leave, list().delete]) {
      final answer = go('reef');
      check(ids()).deepEquals(['quay']);
      check(open()).isNull();
      list().bumpUnread('reef');
      await list().refresh();
      check(ids()).deepEquals(['quay']);

      final refused = check(answer).throws<StateError>();
      (await server.asked()).completeError(StateError('refused'));
      await refused;
      check(ids()).deepEquals(['reef', 'quay']);
    }
    final left = list().leave('reef');
    final asked = await server.asked();
    server.rows.removeWhere((row) => row['id'] == 'reef');
    asked.complete();
    await left;
    check(ids()).deepEquals(['quay']);
  });
}

/// Answers each change once it is told to.
final class _Server implements ApiService {
  final rows = <Map<String, dynamic>>[
    {'id': 'reef', 'name': 'Reef', 'updated_at': 2},
    {'id': 'quay', 'name': 'Quay', 'updated_at': 1},
  ];
  final _changes = StreamController<Completer<void>>();
  late final _asked = StreamIterator(_changes.stream);

  /// The next change that comes, by what answers it.
  Future<Completer<void>> asked() async {
    await _asked.moveNext();
    return _asked.current;
  }

  Future<void> _answered() {
    final answer = Completer<void>();
    _changes.add(answer);
    return answer.future;
  }

  @override
  Future<(List<Map<String, dynamic>>, bool)> getChannels() async {
    final read = [
      for (final row in rows) {...row},
    ];
    await held?.future;
    return (read, true);
  }

  @override
  Future<bool> updateMemberMuteStatus(
    String channelId, {
    required bool isChannelMuted,
  }) async {
    await _answered();
    rows.singleWhere((row) => row['id'] == channelId)['is_channel_muted'] =
        isChannelMuted;
    return isChannelMuted;
  }

  @override
  Future<bool> updateMemberActiveStatus(
    String channelId, {
    required bool isActive,
  }) async {
    await _answered();
    return true;
  }

  @override
  Future<void> deleteChannel(String channelId) => _answered();

  /// Holds the answer to a read of the list, which is as of its asking.
  Completer<void>? held;

  /// One that the list doesn't have.
  Map<String, dynamic>? unlisted;
  int edits = 0;

  Map<String, dynamic> _row(String id) =>
      rows.where((row) => row['id'] == id).firstOrNull ?? unlisted!;

  @override
  ApiAuthSnapshot captureAuthSnapshot() =>
      ApiAuthInterceptor(serverUrl: 'https://example.com').captureSnapshot();

  @override
  Future<Map<String, dynamic>> getChannel(
    String channelId, {
    ApiAuthSnapshot? authSnapshot,
  }) async => {..._row(channelId)};

  @override
  Future<Map<String, dynamic>> updateChannel(
    String channelId, {
    String? name,
    String? description,
    bool? isPrivate,
    Map<String, dynamic>? data,
    Map<String, dynamic>? meta,
    Map<String, dynamic>? accessControl,
    ApiAuthSnapshot? authSnapshot,
  }) async {
    edits++;
    await _answered();
    return {
      ..._row(channelId)
        ..['name'] = name
        ..['description'] = description
        ..['is_private'] = isPrivate ?? false,
    };
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}
