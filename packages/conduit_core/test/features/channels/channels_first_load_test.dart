import 'dart:async';

import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/channels/providers/channel_providers.dart';
import 'package:conduit_core/features/channels/utils/channel_actions.dart';
import 'package:conduit_core/features/chat/services/openwebui_session_request.dart'
    show OpenWebUiAccountChangedException;
import 'package:conduit_core/models/channel.dart';
import 'package:conduit_core/models/server_config.dart';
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

  for (final changes in [false, true]) {
    test('a channel asked for while the connection is made again '
        '${changes ? 'is not made for another account' : 'waits for it, and is '
                  'listed beside the others'}', () async {
      final api = _QueuedChannelsApi();
      _QueuedChannelsApi? client;
      var session = Object();
      final configRead = Completer<ServerConfig?>();
      final container = ProviderContainer(
        overrides: [
          apiServiceProvider.overrideWith((ref) => client),
          activeServerProvider.overrideWith((ref) => configRead.future),
          openWebUiAuthSessionEpochProvider.overrideWith((ref) => session),
          authTokenProvider3.overrideWith((ref) => 'token'),
        ],
      );
      addTearDown(container.dispose);
      addTearDown(container.listen(channelsListProvider, (_, _) {}).close);

      final making = createGroupChannel(
        container,
        session: session,
        name: 'Two',
      );
      final refused = changes
          ? expectLater(
              making,
              throwsA(isA<OpenWebUiAccountChangedException>()),
            )
          : null;
      await pumpEventQueue();
      expect(api.created, isEmpty);

      client = api;
      if (changes) session = Object();
      container
        ..invalidate(apiServiceProvider)
        ..invalidate(openWebUiAuthSessionEpochProvider);
      configRead.complete(null);
      if (refused != null) {
        await refused;
        expect(api.created, isEmpty);
        return;
      }
      expect((await making).id, 'made');
      expect(api.created, ['Two']);
      // The read asked for before it was made is followed by another.
      await api.asked(1);
      api.complete(0, const []);
      await api.asked(2);
      api.complete(1, <Map<String, dynamic>>[
        <String, dynamic>{'id': 'c1', 'name': 'One'},
        <String, dynamic>{'id': 'made', 'name': 'Two'},
      ]);
      await pumpEventQueue();
      expect(container.read(channelsListProvider).value?.map((c) => c.id), [
        'c1',
        'made',
      ]);
    });
  }

  test('a channel refused once another account is in charge is not told as '
      'refused', () async {
    final api = _QueuedChannelsApi()..answer = Completer<void>();
    var session = Object();
    final container = ProviderContainer(
      overrides: [
        apiServiceProvider.overrideWithValue(api),
        activeServerProvider.overrideWith((ref) async => null),
        openWebUiAuthSessionEpochProvider.overrideWith((ref) => session),
      ],
    );
    addTearDown(container.dispose);
    await container.read(activeServerProvider.future);

    final refused = expectLater(
      createGroupChannel(container, session: session, name: 'Two'),
      throwsA(isA<OpenWebUiAccountChangedException>()),
    );
    await pumpEventQueue();
    expect(api.created, ['Two']);
    session = Object();
    container.invalidate(openWebUiAuthSessionEpochProvider);
    api.answer!.completeError(StateError('refused'));
    await refused;
  });
}

/// Answers each read of the channel list when it is told to.
class _QueuedChannelsApi implements ApiService {
  final _requests = <Completer<(List<Map<String, dynamic>>, bool)>>[];

  int get requestCount => _requests.length;

  final _asked = <int, Completer<void>>{};

  /// Completes once the list has been read [count] times.
  Future<void> asked(int count) => requestCount >= count
      ? Future.value()
      : (_asked[count] = Completer()).future;

  @override
  Future<(List<Map<String, dynamic>>, bool)> getChannels() {
    final request = Completer<(List<Map<String, dynamic>>, bool)>();
    _requests.add(request);
    _asked.remove(requestCount)?.complete();
    return request.future;
  }

  final created = <String>[];

  /// Holds the answer to a new channel, when set.
  Completer<void>? answer;

  @override
  Future<Map<String, dynamic>> createChannel({
    required String name,
    String? type,
    String? description,
    bool? isPrivate,
    Map<String, dynamic>? data,
    Map<String, dynamic>? meta,
    List<Map<String, dynamic>>? accessGrants,
    List<String>? groupIds,
    List<String>? userIds,
  }) async {
    created.add(name);
    await answer?.future;
    return <String, dynamic>{'id': 'made', 'name': name, 'type': type};
  }

  void complete(int request, List<Map<String, dynamic>> channels) =>
      _requests[request].complete((channels, true));

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}
