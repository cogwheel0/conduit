import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/workspace/providers/workspace_providers.dart';
import 'package:conduit_core/features/workspace/providers/workspace_session.dart';
import 'package:conduit_core/features/workspace/providers/workspace_switches.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:dio/dio.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

const _server = ServerConfig(id: 's', name: 'S', url: 'http://localhost:0');
const _path = '/api/v1/tools/id/tides';

User _user(String id) =>
    User(id: id, username: id, email: '$id@e.com', role: 'user');

final class _SignedIn extends Notifier<User> {
  @override
  User build() => _user('ada');

  void use(User user) => state = user;
}

final _signedIn = NotifierProvider<_SignedIn, User>(_SignedIn.new);

/// How a request to turn the tool round goes.
enum _Goes { taken, takenUnheard, lost, refused, undoneByAnother }

/// An Open WebUI with one tool, whose switch only turns round.
final class _Tools implements HttpClientAdapter {
  bool on = true;
  bool readable = true;

  /// How the next ones go; taken after these.
  final goes = <_Goes>[];

  /// The requests about the tool itself: `flip` and `read`.
  final asked = <String>[];

  /// How often the list was read, which the chat follows.
  int lists = 0;

  /// Holds the next answer.
  Completer<void>? hold;

  Map<String, Object?> get _tool => {
    'id': 'tides',
    'name': 'Tides',
    'user_id': 'ada',
    'is_active': on,
  };

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    Never unheard() => throw DioException.connectionError(
      requestOptions: options,
      reason: 'no answer',
    );
    final path = options.uri.path;
    if (path == '$_path/toggle') {
      asked.add('flip');
      final held = hold;
      hold = null;
      await held?.future;
      switch (goes.isEmpty ? _Goes.taken : goes.removeAt(0)) {
        case _Goes.taken:
          on = !on;
        case _Goes.takenUnheard:
          on = !on;
          unheard();
        case _Goes.lost:
          unheard();
        case _Goes.refused:
          return _json({'detail': 'Not yours'}, 403);
        case _Goes.undoneByAnother:
          break;
      }
      return _json(_tool);
    }
    if (path == _path) {
      asked.add('read');
      if (!readable) unheard();
      return _json(_tool);
    }
    lists++;
    // Only the list says what the account may do.
    return _json([
      {..._tool, 'write_access': true},
    ]);
  }

  ResponseBody _json(Object? body, [int status = 200]) =>
      ResponseBody.fromString(
        jsonEncode(body),
        status,
        headers: {
          Headers.contentTypeHeader: [Headers.jsonContentType],
        },
      );

  @override
  void close({bool force = false}) {}
}

void main() {
  late _Tools server;
  late ProviderContainer container;

  setUp(() async {
    server = _Tools();
    final api = ApiService(
      serverConfig: _server,
      workerManager: WorkerManager(),
    )..dio.httpClientAdapter = server;
    api.dio.interceptors.clear();
    container = ProviderContainer(
      overrides: [
        apiServiceProvider.overrideWithValue(api),
        activeServerProvider.overrideWith((ref) async => _server),
        currentUserProvider2.overrideWith((ref) => ref.watch(_signedIn)),
        authTokenProvider3.overrideWithValue('token'),
      ],
    );
    addTearDown(container.dispose);
    await container.read(activeServerProvider.future);
    await container.read(workspaceToolsProvider.future);
  });

  Future<({bool last, Object? item})> press(bool on) =>
      container.read(workspaceToolsProvider.notifier).setActive('tides', on);

  bool shown() {
    final tool = container
        .read(workspaceToolsProvider)
        .requireValue
        .items
        .single;
    return container
        .read(workspaceSwitchesProvider)
        .tools
        .shown(tool.id, tool.isActive!);
  }

  test('presses show at once and end where the last one says', () async {
    final held = server.hold = Completer<void>();
    final presses = [press(false), press(true), press(false)];
    check(shown()).isFalse();
    await container.read(workspaceToolsProvider.notifier).refresh();
    check(shown()).isFalse();
    held.complete();
    check((await Future.wait(presses)).map((it) => it.last))
        .deepEquals([false, false, true]);
    check(server.asked).deepEquals(['flip']);
    check((server.on, shown())).equals((false, false));
  });

  test('an item keeps what the account may do with it, which the answer leaves '
      'out', () async {
    final rights = <bool>{};
    container.listen(workspaceToolsProvider, (_, tools) {
      rights.addAll([
        for (final tool in tools.value?.items ?? const []) tool.writeAccess,
      ]);
    });
    final (:item, last: _) = await container
        .read(workspaceToolsProvider.notifier)
        .setActive('tides', false);
    check((item!.isActive, item.writeAccess)).equals((false, true));
    check(rights).deepEquals({true});
  });

  test('an item somebody else turned already is turned once more', () async {
    server.on = false;
    await press(false);
    check(server.asked).deepEquals(['flip', 'flip']);
    check((server.on, shown())).equals((false, false));
  });

  test("where somebody keeps turning it, the server's side stands", () async {
    server.goes.addAll([_Goes.undoneByAnother, _Goes.undoneByAnother]);
    await press(false);
    check(server.asked).deepEquals(['flip', 'flip']);
    check((server.on, shown())).equals((true, true));
  });

  test(
    'an unclear answer is looked up, and never turned round blindly',
    () async {
      server.goes.add(_Goes.takenUnheard);
      await press(false);
      check(server.asked).deepEquals(['flip', 'read']);
      check((server.on, shown())).equals((false, false));

      server.asked.clear();
      server.goes.add(_Goes.lost);
      await press(true);
      check(server.asked).deepEquals(['flip', 'read', 'flip']);
      check((server.on, shown())).equals((true, true));
    },
  );

  test(
    'one that fails twice says so, and shows as the server has it',
    () async {
      server.goes.addAll([_Goes.lost, _Goes.lost]);
      await check(press(false)).throws<DioException>();
      check(server.asked).deepEquals(['flip', 'read', 'flip', 'read']);
      check((server.on, shown())).equals((true, true));
    },
  );

  test('a press that is lost says nothing once the next one asked for what '
      'the item is', () async {
    final held = server.hold = Completer<void>();
    server.goes.add(_Goes.lost);
    final presses = [press(false), press(true)];
    await pumpEventQueue();
    held.complete();
    check((await Future.wait(presses)).map((it) => it.last))
        .deepEquals([false, true]);
    check(server.asked).deepEquals(['flip', 'read']);
    check((server.on, shown())).equals((true, true));
  });

  test('one that fails twice shows the side that was read then', () async {
    // The list is from before somebody else turned it.
    server.on = false;
    server.goes.addAll([_Goes.lost, _Goes.lost]);
    container.listen(workspaceToolsProvider, (_, _) {});
    await check(press(true)).throws<DioException>();
    check(server.asked).deepEquals(['flip', 'read', 'flip', 'read']);
    check(shown()).isFalse();
  });

  test(
    'one that could not be looked up is, before the next press turns it',
    () async {
      server
        ..readable = false
        ..goes.add(_Goes.takenUnheard);
      await check(press(false)).throws<DioException>();
      server
        ..readable = true
        ..asked.clear();
      await press(false);
      check(server.asked).deepEquals(['read']);
      check((server.on, shown())).equals((false, false));
    },
  );

  test('refused, it shows as the server has it', () async {
    server.goes.add(_Goes.refused);
    final refused = check(press(false)).throws<DioException>();
    check(shown()).isFalse();
    await refused;
    check(server.asked).deepEquals(['flip']);
    check(shown()).isTrue();
  });

  test('refused after the press before it went through, it shows the side of '
      'that one', () async {
    server.goes.addAll([_Goes.taken, _Goes.refused]);
    final held = server.hold = Completer<void>();
    final read = server.lists;
    final off = press(false);
    final on = check(press(true)).throws<DioException>();
    await pumpEventQueue();
    held.complete();
    await on;
    check((await off).last).isFalse();
    check(server.lists).equals(read + 1);
    check(server.asked).deepEquals(['flip', 'flip']);
    check((server.on, shown())).equals((false, false));
    final its = container.read(workspaceSwitchesProvider).tools;
    check(its.confirmed('tides')?.isActive).equals(false);

    // The next refusal has nothing to do with it.
    server.on = true;
    await container.read(workspaceToolsProvider.notifier).refresh();
    server.goes.add(_Goes.refused);
    await check(press(false)).throws<DioException>();
    check(its.confirmed('tides')).isNull();
    check(shown()).isTrue();
  });

  test('nothing more is sent once another account is in use', () async {
    final held = server.hold = Completer<void>();
    final first = check(press(false)).throws<WorkspaceSessionChanged>();
    final second = check(press(true)).throws<WorkspaceSessionChanged>();
    await pumpEventQueue();
    container.read(_signedIn.notifier).use(_user('grace'));
    held.complete();
    await first;
    await second;
    check(server.asked).deepEquals(['flip']);
  });
}
