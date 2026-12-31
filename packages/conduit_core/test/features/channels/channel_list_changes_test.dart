import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/channels/providers/channel_providers.dart';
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
      check(muted('reef')).equals(!refused);

      await pumpEventQueue();
      if (refused) {
        server.answers.single.completeError(StateError('refused'));
        await check(answer).throws<StateError>();
      } else {
        server.answers.single.complete();
        await answer;
      }
      check(muted('reef')).isTrue();
      check(open()!.isChannelMuted).isTrue();
      server.answers.clear();
    }
  });

  test('the count of members that comes while a channel is being muted leaves '
      'the mute to the server', () async {
    final answer = check(list().updateMuted('reef', true)).throws<StateError>();
    list().setUserCount('reef', 7);
    check(muted('reef')).isTrue();
    await pumpEventQueue();
    server.answers.single.completeError(StateError('refused'));
    await answer;
    check(muted('reef')).isFalse();
    check(shown().first.userCount).equals(7);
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
          await pumpEventQueue();
          server.answers.last.completeError(StateError('refused'));
          await answer;
          check(open()!.isChannelMuted).isFalse();
        }
        // The user's other device muted it since.
        final third = check(list().updateMuted(id, true)).throws<StateError>();
        list().setMuted(id, true);
        await pumpEventQueue();
        server.answers.last.completeError(StateError('refused'));
        await third;
        check(open()!.isChannelMuted).isTrue();
      },
    );
  }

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
      await pumpEventQueue();
      server.answers.single.completeError(StateError('refused'));
      await refused;
      check(ids()).deepEquals(['reef', 'quay']);
      server.answers.clear();
    }
    final left = list().leave('reef');
    await pumpEventQueue();
    server
      ..rows.removeWhere((row) => row['id'] == 'reef')
      ..answers.single.complete();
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
  final answers = <Completer<void>>[];

  Future<void> _answered() {
    final answer = Completer<void>();
    answers.add(answer);
    return answer.future;
  }

  @override
  Future<(List<Map<String, dynamic>>, bool)> getChannels() async => (
    [
      for (final row in rows) {...row},
    ],
    true,
  );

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

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}
