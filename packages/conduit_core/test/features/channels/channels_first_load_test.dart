import 'dart:async';

import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/channels/providers/channel_providers.dart';
import 'package:conduit_core/models/channel.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

void main() {
  for (final (name, interrupt) in <(String, void Function(ChannelsList))>[
    ('a change to a channel it does not hold', (l) => l.setMuted('c2', true)),
    ('a read of the app\'s own', (l) => unawaited(l.refresh(quiet: true))),
  ]) {
    test('a first load $name interrupts waits for the list', () async {
      final api = _QueuedChannelsApi();
      final container = ProviderContainer(
        overrides: [
          apiServiceProvider.overrideWithValue(api),
          authTokenProvider3.overrideWith((ref) => 'token'),
        ],
      );
      addTearDown(container.dispose);
      final answers = <List<String>>[];
      final subscription = container.listen(channelsListProvider, (_, next) {
        if (next.value case final channels?) {
          answers.add([for (final channel in channels) channel.id]);
        }
      });
      addTearDown(subscription.close);
      final first = container.read(channelsListProvider.future);

      interrupt(container.read(channelsListProvider.notifier));
      api.complete(0, <Map<String, dynamic>>[
        <String, dynamic>{'id': 'c1', 'name': 'One'},
      ]);
      await pumpEventQueue();
      expect(answers, isEmpty);
      expect(api.requestCount, 2);
      api.complete(1, <Map<String, dynamic>>[
        <String, dynamic>{'id': 'c1', 'name': 'One'},
        <String, dynamic>{'id': 'c2', 'name': 'Two'},
      ]);

      expect((await first).map((channel) => channel.id), ['c1', 'c2']);
      await pumpEventQueue();
      expect(answers, [
        ['c1', 'c2'],
      ]);
    });
  }

  test(
    'a channel made during the first load stays, and the others come',
    () async {
      final api = _QueuedChannelsApi();
      final container = ProviderContainer(
        overrides: [
          apiServiceProvider.overrideWithValue(api),
          authTokenProvider3.overrideWith((ref) => 'token'),
        ],
      );
      addTearDown(container.dispose);
      addTearDown(container.listen(channelsListProvider, (_, _) {}).close);
      Iterable<String>? shown() => container
          .read(channelsListProvider)
          .value
          ?.map((channel) => channel.id);

      container
          .read(channelsListProvider.notifier)
          .addChannel(Channel.fromJson({'id': 'c2', 'name': 'Two'}));
      // Read before it was made.
      api.complete(0, <Map<String, dynamic>>[
        <String, dynamic>{'id': 'c1', 'name': 'One'},
      ]);
      await pumpEventQueue();
      expect(shown(), ['c2']);
      api.complete(1, <Map<String, dynamic>>[
        <String, dynamic>{'id': 'c1', 'name': 'One'},
        <String, dynamic>{'id': 'c2', 'name': 'Two'},
      ]);
      await pumpEventQueue();
      expect(shown(), ['c1', 'c2']);
    },
  );
}

/// Answers each read of the channel list when it is told to.
class _QueuedChannelsApi implements ApiService {
  final _requests = <Completer<(List<Map<String, dynamic>>, bool)>>[];

  int get requestCount => _requests.length;

  @override
  Future<(List<Map<String, dynamic>>, bool)> getChannels() {
    final request = Completer<(List<Map<String, dynamic>>, bool)>();
    _requests.add(request);
    return request.future;
  }

  void complete(int request, List<Map<String, dynamic>> channels) =>
      _requests[request].complete((channels, true));

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}
