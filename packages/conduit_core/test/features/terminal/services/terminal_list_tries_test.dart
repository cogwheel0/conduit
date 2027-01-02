import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/terminal/providers/terminal_providers.dart';
import 'package:conduit_core/features/terminal/services/terminal_service.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:dio/dio.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import '../../../support/on_fake_time.dart';

/// Open WebUI, whose account settings can't be read while it is [away].
class _Web implements HttpClientAdapter {
  var away = true;
  var settingsReads = 0;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    await Future<void>.delayed(const Duration(milliseconds: 20));
    final isSettings = options.path == '/api/v1/users/user/settings';
    if (isSettings) settingsReads++;
    return ResponseBody.fromString(
      jsonEncode(switch (options.path) {
        '/api/config' => {'version': '0.14.3'},
        '/api/v1/machines/' => const <Object?>[],
        _ => {'ui': <String, Object?>{}},
      }),
      isSettings && away ? 500 : 200,
      headers: {
        'content-type': ['application/json'],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

/// What comes of a list of terminals that fails as a whole, try after try.
void main() {
  for (final (who, shown, firstLater) in [
    ('a list tries as well, in one order', true, false),
    ('a list tries as well, in the other', true, true),
    ('no list is shown', false, false),
  ]) {
    fakeTimeTest('the server is asked once at each try, where $who', () async {
      final web = _Web();
      final api = ApiService(
        serverConfig: const ServerConfig(
          id: 'owui',
          name: 'Synthetic',
          url: 'https://example.com',
        ),
        authToken: 'token-ada',
        workerManager: WorkerManager(),
      )..dio.httpClientAdapter = web;
      final service = TerminalService(api);
      final begun = <int>{};
      final container = ProviderContainer(
        // Each wait twice the one before, as the Mac's.
        retry: (count, error) {
          if (error is! DioException) return null;
          final first = begun.add(count);
          return Duration(
            milliseconds: 200 * (1 << count) + (first == firstLater ? 2 : 0),
          );
        },
        overrides: [terminalServiceProvider.overrideWithValue(service)],
      );
      addTearDown(container.dispose);
      // Seven reads fail until then, the last of them after a wait of 6.4 seconds.
      Timer(const Duration(seconds: 20), () => web.away = false);
      final back = Completer<void>();
      container.listen(terminalListReadAgainProvider, (_, next) {
        if (next.value != null && !back.isCompleted) back.complete();
      });
      if (shown) {
        container.listen(terminalAvailableServersProvider, (_, _) {});
      } else {
        await check(service.getAvailableServers()).throws<DioException>();
      }
      await back.future;
      await pumpEventQueue();
      check(web.settingsReads).equals(8);
    });
  }
}
