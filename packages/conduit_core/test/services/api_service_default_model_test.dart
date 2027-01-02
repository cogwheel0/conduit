import 'dart:convert';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:dio/dio.dart';
import 'package:test/test.dart';

/// A server whose `/api/config` is [config] and whose models are [models].
/// [settings] null, or [config], is a read that fails.
final class _Server implements HttpClientAdapter {
  _Server(this.config, this.models, {this.settings = const {'ui': null}});

  final Object? config;
  final Map<String, dynamic>? settings;
  final List<String> models;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelOnError,
  ) async {
    final Object? body = switch (options.path) {
      '/api/v1/users/user/settings' => settings,
      '/api/config' => config,
      '/api/models' => {
        'data': [
          for (final id in models) {'id': id, 'name': id},
        ],
      },
      _ => throw StateError('unexpected ${options.path}'),
    };
    return ResponseBody.fromBytes(
      utf8.encode(jsonEncode(body)),
      body == null ? 500 : 200,
      headers: {
        'content-type': ['application/json'],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

ApiService _apiOf(_Server server) {
  final workerManager = WorkerManager();
  addTearDown(workerManager.dispose);
  final api = ApiService(
    serverConfig: const ServerConfig(
      id: 'bench',
      name: 'Bench',
      url: 'http://localhost:9999',
    ),
    workerManager: workerManager,
  );
  addTearDown(api.dispose);
  api.dio.httpClientAdapter = server;
  api.dio.interceptors.clear();
  return api;
}

void main() {
  // Open WebUI 0.13.5 sends a group's default models without checking the
  // account can use them, and the site's own as `fallback_default_models`.
  for (final (name, config, expected) in [
    (
      'the first group default the account can use',
      {
        'default_models': 'locked,group-pick',
        'fallback_default_models': 'site-pick',
      },
      'group-pick',
    ),
    (
      "the site's default when no group default can be used",
      {'default_models': 'locked', 'fallback_default_models': 'site-pick'},
      'site-pick',
    ),
    (
      'an older server\'s first default, as it already checked them',
      {'default_models': 'locked,group-pick'},
      'locked',
    ),
  ]) {
    test('a server default is $name', () async {
      final api = _apiOf(_Server(config, ['group-pick', 'site-pick']));
      check(await api.getDefaultModel()).equals(expected);
    });
  }

  for (final (name, config, settings, rest) in [
    ('the config', null, const <String, dynamic>{'ui': null}, null),
    ('a config that is a page', '<html>', const {'ui': null}, null),
    ("the account's settings", {'default_models': 'pick'}, null, 'pick'),
    ('both', null, null, null),
  ]) {
    test('$name unread is no default, and not the first model', () async {
      final api = _apiOf(
        _Server(config, ['first', 'pick'], settings: settings),
      );

      await check(api.getDefaultModel()).throws<DefaultModelUnread>(
        (it) => it.has((e) => e.serverDefault, 'serverDefault').equals(rest),
      );
    });
  }

  test('a server that names no default has the first model for one', () async {
    final api = _apiOf(_Server(const <String, dynamic>{}, ['first', 'pick']));
    check(await api.getDefaultModel()).equals('first');
  });
}
