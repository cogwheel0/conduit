import 'dart:async';
import 'dart:io' show SocketException;

import 'package:checks/checks.dart';
import 'package:conduit_core/features/librechat/models/librechat_server.dart';
import 'package:conduit_core/features/librechat/providers/librechat_answering_providers.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart';
import 'package:conduit_core/features/librechat/services/librechat_http_client.dart';
import 'package:conduit_core/features/librechat/services/librechat_stream_client.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:conduit_core/testing.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

final class _Wait implements Timer {
  _Wait(this._run);

  final void Function() _run;

  @override
  bool isActive = true;

  @override
  int get tick => 0;

  @override
  void cancel() => isActive = false;

  void end() {
    isActive = false;
    _run();
  }
}

void main() {
  test('asking which chats answer that gets no answer empties the list and '
      'goes out once more, and no longer once that got none either', () async {
    var reached = true;
    final waits = <_Wait>[];
    final client = LibreChatHttpClient(
      server: const LibreChatServer(baseUrl: 'https://chat.example.com'),
      adapter: FakeLibreChatServer()
        ..on('GET', '/api/agents/chat/active', (request, match) {
          if (!reached) throw const SocketException('No route to host');
          return FakeLibreChatResponse.json({
            'activeJobIds': ['conv-elsewhere'],
          });
        }),
    );
    addTearDown(client.close);
    final container = ProviderContainer(
      overrides: [
        libreChatStreamClientProvider.overrideWithValue(
          LibreChatStreamClient(client),
        ),
        activeLibreChatAccountProvider.overrideWithValue(null),
        primaryAccountKindProvider.overrideWithValue(
          PrimaryAccountKind.libreChat,
        ),
        isOnlineProvider.overrideWithValue(true),
        libreChatAnsweringPollTimerProvider.overrideWithValue((_, run) {
          waits.add(_Wait(run));
          return waits.last;
        }),
      ],
    );
    addTearDown(container.dispose);
    container.listen(libreChatServerAnsweringPollProvider, (_, _) {});

    /// How many chats are listed, and how many waits run, once the server is
    /// asked and [answers] or not.
    Future<(int, int)> ask({required bool answers}) async {
      reached = answers;
      waits.where((wait) => wait.isActive).firstOrNull?.end();
      await pumpEventQueue();
      return (
        container.read(libreChatServerAnsweringProvider).length,
        waits.where((wait) => wait.isActive).length,
      );
    }

    check(await ask(answers: true)).equals((1, 1));
    check(await ask(answers: false)).equals((0, 1));
    check(await ask(answers: true)).equals((1, 1));
    check(await ask(answers: false)).equals((0, 1));
    check(await ask(answers: false)).equals((0, 0));
  });
}
