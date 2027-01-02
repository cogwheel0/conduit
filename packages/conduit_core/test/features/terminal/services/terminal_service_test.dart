import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:conduit_core/features/terminal/models/terminal_models.dart';
import 'package:conduit_core/features/automations/providers/automation_terminal_providers.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show agentTerminalGone;
import 'package:conduit_core/features/terminal/providers/terminal_providers.dart';
import 'package:conduit_core/features/terminal/services/terminal_service.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show TerminalFeatureEnabledNotifier, terminalFeatureEnabledProvider;
import 'package:conduit_core/providers/unanswered_reads.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:dio/dio.dart'
    show CancelToken, DioException, InterceptorsWrapper;
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

void main() {
  test('normalizes and navigates terminal paths', () {
    expect(
      normalizeTerminalPath(r'C:\Users\ava\workspace'),
      'C:/Users/ava/workspace',
    );
    // No folder on a machine that is no Windows: a part of the name.
    expect(normalizeTerminalPath(r'/srv//pier\log'), r'/srv/pier\log');
    expect(joinTerminalPath('/srv', r'pier\log'), r'/srv/pier\log');
    expect(joinTerminalPath('C:/srv', r'pier\log'), 'C:/srv/pier/log');
    expect(ensureTerminalDirectoryPath('/tmp/data'), '/tmp/data/');
    expect(ensureTerminalDirectoryPath('/tmp/data '), '/tmp/data /');
    expect(joinTerminalPath('/tmp/data', 'notes.md'), '/tmp/data/notes.md');
    expect(parentTerminalPath('/tmp/data/project/'), '/tmp/data/');
  });

  test("the server's terminal opens outside a chat and inside one", () async {
    // As Open WebUI 0.13.4's terminal proxy does: an id without a
    // `local:`, `temporary:` or `channel:` prefix names a saved chat, and
    // one it cannot find is refused.
    const unsaved = ['local:', 'temporary:', 'channel:'];
    final http = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => http.close(force: true));
    final sent = <String?>[];
    http.listen((request) async {
      final id = request.headers.value('X-Session-Id');
      sent.add(id);
      final refused =
          id != null && id != 'saved-chat' && !unsaved.any(id.startsWith);
      request.response
        ..statusCode = refused ? HttpStatus.forbidden : HttpStatus.ok
        ..headers.contentType = ContentType.json
        ..write(
          jsonEncode(
            refused ? {'detail': 'Chat access denied'} : {'id': 'session-1'},
          ),
        );
      await request.response.close();
    });
    final service = TerminalService(
      ApiService(
        serverConfig: ServerConfig(
          id: 'owui',
          name: 'Synthetic',
          url: 'http://127.0.0.1:${http.port}',
        ),
        authToken: 'synthetic-token',
        workerManager: WorkerManager(),
      ),
    );
    final box = TerminalServerInfo(
      kind: TerminalServerKind.system,
      selectionId: 'box',
      systemServerId: 'box',
      baseUrl: Uri.parse('http://127.0.0.1:${http.port}/api/v1/terminals/box'),
    );

    final page = await service.createSession(
      box,
      sessionScopeId: 'sidebar-terminal',
    );
    final chat = await service.createSession(box, sessionScopeId: 'saved-chat');

    expect(page.sessionId, 'session-1');
    expect(chat.sessionId, 'session-1');
    expect(sent.last, 'saved-chat');
  });

  // Open WebUI 0.13.5 serves them at `/api/v1/machines`, an older one at
  // `/api/v1/terminals`. A route a server lacks answers with its web client's
  // page.
  for (final (version, root) in [
    ('0.13.5', '/api/v1/machines'),
    ('0.13.4', '/api/v1/terminals'),
    (null, '/api/v1/terminals'),
  ]) {
    test("the server's own terminals are reached at $root on "
        '${version ?? 'a server whose version cannot be told'}', () async {
      final http = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => http.close(force: true));
      final paths = <String>[];
      http.listen((request) async {
        final path = request.uri.path;
        paths.add(path);
        final Object? body = switch (path) {
          '/api/config' => {'version': ?version},
          _ when path == '$root/' => [
            {'id': 'box', 'name': 'Box'},
          ],
          _ when path == '$root/box/api/terminals' => {'id': 'session-1'},
          _ => null,
        };
        request.response
          ..headers.contentType = body == null
              ? ContentType.html
              : ContentType.json
          ..write(body == null ? '<!doctype html>' : jsonEncode(body));
        await request.response.close();
      });
      final service = TerminalService(
        ApiService(
          serverConfig: ServerConfig(
            id: 'owui',
            name: 'Synthetic',
            url: 'http://127.0.0.1:${http.port}',
          ),
          authToken: 'synthetic-token',
          workerManager: WorkerManager(),
        ),
      );

      final box = (await service.getSystemTerminalServers()).single;
      final session = await service.createSession(
        box,
        sessionScopeId: 'saved-chat',
      );

      expect(box.baseUrl.path, '$root/box');
      expect(session.sessionId, 'session-1');
      expect(
        service.buildWebSocketUri(box, 'session-1').path,
        '$root/box/api/terminals/session-1',
      );
      expect(paths.last, '$root/box/api/terminals');
    });
  }

  group('the list of terminals, asked for while it is being read', () {
    late _MachineServer server;
    late ApiService api;
    late TerminalService service;

    /// A client that has read nothing of the server yet, its version included.
    void connect() {
      api = ApiService(
        serverConfig: ServerConfig(
          id: 'owui',
          name: 'Synthetic',
          url: server.url,
        ),
        authToken: 'token-ada',
        workerManager: WorkerManager(),
      );
      service = TerminalService(api);
    }

    setUp(() async {
      server = await _MachineServer.start();
      addTearDown(server.close);
      connect();
    });

    Future<List<String>> ask() async => [
      for (final terminal in await service.getAvailableServers())
        terminal.systemServerId!,
    ];

    test('is read once more, for all who asked, after that read', () async {
      final first = server.holdNext();
      final before = ask();
      await first.reached;
      // The list the first read is about to answer with is the old one.
      server.machines = ['box', 'dock'];
      final after = [ask(), ask(), ask()];
      await pumpEventQueue();
      expect(server.reads, 1);

      first.answerWith(['box']);
      expect(await before, ['box']);
      expect(await Future.wait(after), everyElement(['box', 'dock']));
      expect(server.reads, 2);

      // Nothing is kept: a later ask reads anew.
      server.machines = [];
      expect(await ask(), isEmpty);
      expect(server.reads, 3);
    });

    test('is read once for one who asks as a read ends, and who waited for it',
        () async {
      final first = server.holdNext();
      late Future<List<String>> atItsEnd;
      final before = service.getAvailableServers().then((_) {
        atItsEnd = ask();
      });
      await first.reached;
      final waited = ask();
      first.answerWith(['box']);
      await before;
      expect(await Future.wait([waited, atItsEnd]), everyElement(['box']));
      expect(server.reads, 2);
    });

    test('is never another account\'s, when one signs in while the server is '
        'asked for its version', () async {
      final version = server.holdNextConfig();
      final asked = expectLater(ask(), throwsA(isA<DioException>()));
      await version.reached;
      api.updateAuthToken('token-bea');
      version.answerWith([]);
      await asked;
      expect(server.askedAs, isEmpty);
    });

    test('is still loading where the first read was given up as the session '
        'settled, until the next one ends', () async {
      for (final (settles, status) in [
        for (final status in [HttpStatus.ok, HttpStatus.internalServerError])
          for (final settles in [
            'while the version is read',
            // As the app does at its start: the request never goes out.
            'as the request is made',
            // Its connection goes with the session.
            'with the request out',
            // Its token is gone for a moment.
            'without a token',
          ])
            (settles, status),
      ]) {
        connect();
        void settle() => api.updateAuthToken('token-ada-settled');
        final asMade = settles == 'as the request is made';
        final noToken = settles == 'without a token';
        server.machinesStatus = status;
        final container = ProviderContainer(
          retry: (_, _) => Duration.zero,
          overrides: [terminalServiceProvider.overrideWithValue(service)],
        );
        addTearDown(container.dispose);
        final version = server.holdNextConfig();
        final first = settles == 'with the request out'
            ? server.holdNext()
            : null;
        final shown = <TerminalListState>[];
        // The first read's session is over by its end. The next one begins
        // without a token, and is refused for that alone.
        final refusals = Set<Object>.identity();
        final refusedWithoutToken = Completer<void>();
        container.listen(terminalAvailableServersProvider, (_, servers) {
          shown.add(terminalServerListState(servers, null));
          if (servers.error case final error?) refusals.add(error);
          if ((refusals.length == 2 || servers.hasValue) &&
              !refusedWithoutToken.isCompleted) {
            refusedWithoutToken.complete();
          }
        }, fireImmediately: true);
        await version.reached;
        if (first != null) {
          version.answerWith([]);
          await first.reached;
        }
        final second = server.holdNext();
        if (noToken) {
          api.updateAuthToken(null);
          version.answerWith([]);
          await refusedWithoutToken.future;
          expect(shown.toSet(), {TerminalListState.loading}, reason: settles);
          settle();
        } else if (asMade) {
          var settled = false;
          api.dio.interceptors.insert(
            0,
            InterceptorsWrapper(
              onRequest: (options, handler) {
                if (!settled && options.path.contains('machines')) {
                  settled = true;
                  settle();
                }
                handler.next(options);
              },
            ),
          );
        } else {
          settle();
        }
        if (first != null) {
          first.drop();
        } else if (!noToken) {
          version.answerWith([]);
        }
        await second.reached;
        await pumpEventQueue();
        expect(
          shown.toSet(),
          {TerminalListState.loading},
          reason: '$settles, $status',
        );

        second.answerWith(['box']);
        await container.read(terminalAvailableServersProvider.future);
        await pumpEventQueue();
        expect(shown.toSet(), {
          TerminalListState.loading,
          status == HttpStatus.ok
              ? TerminalListState.read
              : TerminalListState.failed,
        }, reason: '$settles, $status');
        // It would read on.
        container.dispose();
      }
    });

    group('never tells one account of another\'s terminals, when that signs in '
        'while the server is asked for its version:', () {
      /// What [ask] gives where [server] lists nothing to the next account.
      Future<T> switchedDuring<T>(Future<T> Function() ask) async {
        final version = server.holdNextConfig();
        final asked = ask()..ignore();
        await version.reached;
        api.updateAuthToken('token-bea');
        server.machines = [];
        version.answerWith([]);
        return asked;
      }

      late ProviderContainer container;
      setUp(() {
        container = ProviderContainer(
          retry: (_, _) => null,
          overrides: [terminalServiceProvider.overrideWithValue(service)],
        );
        addTearDown(container.dispose);
      });

      test('a scheduled task\'s are not known', () async {
        container.listen(automationTerminalsProvider, (_, _) {});
        expect(
          await switchedDuring(
            () => container.read(automationTerminalsProvider.future),
          ),
          isNull,
        );
        expect(server.askedAs, isEmpty);
      });

      test('a coding agent\'s is not gone', () async {
        const agent = Model(id: 'agent:box:codex:gpt-5.1', name: 'Codex');
        expect(
          await switchedDuring(
            () => agentTerminalGone(
              agent,
              listed: const AsyncData([]),
              service: service,
            ),
          ),
          isFalse,
        );
        expect(server.askedAs, isEmpty);
      });

      test('a saved chat\'s could not be read', () async {
        await expectLater(
          switchedDuring(
            () => container.read(terminalSystemServersForChatProvider)('reef'),
          ),
          throwsA(isA<DioException>()),
        );
        expect(server.askedAs, isEmpty);
      });
    });

    test('says where only half of it could be read', () async {
      server.settings = {
        'ui': {
          'terminalServers': [
            {'url': 'https://own.example', 'name': 'Own', 'enabled': true},
          ],
        },
      };
      for (final (status, half) in [
        (HttpStatus.internalServerError, true),
        (HttpStatus.unauthorized, true),
        (HttpStatus.forbidden, true),
        (HttpStatus.notFound, true),
        (HttpStatus.ok, false),
      ]) {
        server.machinesStatus = status;
        final listed = await service.getAvailableServers();
        expect(listed is HalfReadTerminalServers, half, reason: '$status');
        expect([for (final terminal in listed) terminal.name], [
          'Own',
          if (status == HttpStatus.ok) 'box',
        ]);
      }
    });

    test('has none of a server without terminals for all who ask, and is not '
        'known where it failed', () async {
      for (final (version, status, known) in [
        // The web client's page.
        ('0.14.3', null, false),
        ('0.8.6', null, false),
        ('0.8.5', null, true),
        (null, null, true),
        ('0.14.3', HttpStatus.forbidden, false),
        (null, HttpStatus.forbidden, false),
        // Both have the route: it is not the server that says so.
        ('0.14.3', HttpStatus.notFound, false),
        ('0.14.3', HttpStatus.methodNotAllowed, false),
        ('0.8.6', HttpStatus.notFound, false),
        ('0.8.5', HttpStatus.notFound, true),
        (null, HttpStatus.notFound, true),
        (null, HttpStatus.methodNotAllowed, true),
        ('0.14.3', HttpStatus.internalServerError, false),
        (null, HttpStatus.internalServerError, false),
      ]) {
        server
          ..version = version
          ..page = status == null
          ..machinesStatus = status ?? HttpStatus.ok
          ..versionReads = 0;
        connect();
        final asked = service.getSystemTerminalServers();
        await expectLater(
          asked,
          known
              ? completion(isEmpty)
              : throwsA(
                  status == null ? isA<FormatException>() : isA<DioException>(),
                ),
          reason: '$version $status',
        );
        expect(server.versionReads, 1, reason: '$version $status');
      }
    });

    test('that is refused before the server leaves a coding agent and the tab as '
        'they were', () async {
      const agent = Model(id: 'agent:box:codex:gpt-5.1', name: 'Codex');
      for (final (version, status, gone) in [
        ('0.14.3', HttpStatus.forbidden, false),
        ('0.14.3', HttpStatus.notFound, false),
        (null, HttpStatus.notFound, true),
      ]) {
        server
          ..version = version
          ..machinesStatus = status;
        connect();
        expect(
          await agentTerminalGone(
            agent,
            listed: const AsyncData([]),
            service: service,
          ),
          gone,
          reason: '$version $status',
        );
      }

      server
        ..version = '0.14.3'
        ..machinesStatus = HttpStatus.forbidden;
      connect();
      for (final before in [false, true]) {
        final container = ProviderContainer(
          retry: (_, _) => null,
          overrides: [
            terminalServiceProvider.overrideWithValue(service),
            terminalFeatureEnabledProvider.overrideWith(() => _Tab(before)),
          ],
        );
        addTearDown(container.dispose);
        await container.read(terminalAvailableServersProvider.future);
        await pumpEventQueue();
        expect(container.read(terminalTabVisibleProvider), before);
        expect(container.read(terminalFeatureEnabledProvider), before);
      }
    });

    test('is nobody\'s when another account signs in between the two addresses',
        () async {
      server
        ..version = null
        ..machinesStatus = HttpStatus.internalServerError;
      // First, or the app's own have made another error of it.
      api.dio.interceptors.insert(
        0,
        InterceptorsWrapper(
          onError: (error, handler) {
            if (error.requestOptions.path.contains('machines')) {
              api.updateAuthToken('token-bea');
            }
            handler.next(error);
          },
        ),
      );
      await expectLater(
        service.getAvailableServers(),
        throwsA(
          isA<DioException>().having(CancelToken.isCancel, 'cancelled', isTrue),
        ),
      );
    });

    test('of a server of unknown version is looked for at both addresses',
        () async {
      server
        ..version = null
        ..machinesStatus = HttpStatus.internalServerError;
      expect(await service.getAvailableServers(), isA<HalfReadTerminalServers>());

      server.olderMachines = ['old box'];
      final listed = await service.getAvailableServers();
      expect(listed, isNot(isA<HalfReadTerminalServers>()));
      expect(listed.single.systemServerId, 'old box');
    });

    group('where a list could not be read,', () {
      /// The provider's list, as it is published, [retry] being Riverpod's.
      Future<(ProviderContainer, Future<List<String>> Function())> listing(
        Duration? Function(int count, Object error) retry,
      ) async {
        final reads = UnansweredReads();
        final container = ProviderContainer(
          observers: [reads],
          retry: retry,
          overrides: [terminalServiceProvider.overrideWithValue(service)],
        );
        addTearDown(container.dispose);
        reads.readAgainIn(container);
        final whole = Completer<List<String>>();
        container.listen(terminalAvailableServersProvider, (_, next) {
          final servers = next.asData?.value;
          if (next.isLoading ||
              servers == null ||
              servers is HalfReadTerminalServers ||
              whole.isCompleted) {
            return;
          }
          whole.complete([for (final it in servers) it.name]);
        });
        await container
            .read(terminalAvailableServersProvider.future)
            .then<void>((_) {}, onError: (Object _) {});
        return (container, () => whole.future);
      }

      test('it is read again by itself', () async {
        server.machinesStatus = HttpStatus.internalServerError;
        final tries = <int>[];
        final (_, whole) = await listing((count, error) {
          // The server's: the cache the tab goes by isn't there.
          if (error is! DioException) return null;
          tries.add(count);
          if (count == 2) server.machinesStatus = HttpStatus.ok;
          return Duration.zero;
        });
        expect(await whole(), ['box']);
        expect(tries, [0, 1, 2]);
      });

      test('it is read again once the server answers anything', () async {
        final first = server.holdNext();
        final listed = listing((_, _) => null);
        await first.reached;
        first.drop();
        final (_, whole) = await listed;
        await api.getUserSettings();
        expect(await whole(), ['box']);
      });

      for (final half in [true, false]) {
        test('${half ? 'half of it' : 'all of it'}, whoever reads the next one '
            'gives it to all', () async {
          server
            ..machinesStatus = HttpStatus.forbidden
            ..settingsFail = !half;
          final (_, whole) = await listing((_, _) => null);
          server
            ..machinesStatus = HttpStatus.ok
            ..settingsFail = false;
          expect(await ask(), ['box']);
          expect(await whole(), ['box']);
        });
      }

      for (final half in [true, false]) {
        for (final state in const [
          TerminalConnectionState.connected(),
          TerminalConnectionState.connecting(),
        ]) {
          test('${half ? 'half of it' : 'all of it'}, a terminal that is '
              '${state.status.name} keeps its connection until it ends', () async {
            server
              ..machinesStatus = HttpStatus.forbidden
              ..settingsFail = !half;
            final (container, whole) = await listing((_, _) => null);
            final running = container.read(
              terminalConnectionStateProvider.notifier,
            )..set(state);
            server
              ..machinesStatus = HttpStatus.ok
              ..settingsFail = false;
            expect(await ask(), ['box']);
            await pumpEventQueue();
            // On its way, and there: neither is an end.
            running.set(const TerminalConnectionState.connected());
            await pumpEventQueue();
            final list = container.read(terminalAvailableServersProvider);
            expect(list.isLoading, isFalse);
            expect(
              (list.hasError, list.value is HalfReadTerminalServers),
              (!half, half),
            );
            running.set(const TerminalConnectionState.disconnected());
            expect(await whole(), ['box']);
          });
        }
      }

      for (final (who, shown, firstLater) in [
        ('a list tries as well, in one order', true, false),
        ('a list tries as well, in the other', true, true),
        ('no list is shown', false, false),
      ]) {
        test('all of it, the server is asked once at each try, where $who', () async {
          server.settingsFail = true;
          final tries = <int>{};
          final container = ProviderContainer(
            retry: (count, error) {
              if (error is! DioException || count > 2) return null;
              if (count == 2) server.settingsFail = false;
              final first = tries.add(count);
              return Duration(milliseconds: first == firstLater ? 2 : 0);
            },
            overrides: [terminalServiceProvider.overrideWithValue(service)],
          );
          addTearDown(container.dispose);
          final back = Completer<void>();
          container.listen(terminalListReadAgainProvider, (_, next) {
            if (next.value != null && !back.isCompleted) back.complete();
          });
          if (shown) {
            container.listen(terminalAvailableServersProvider, (_, _) {});
          } else {
            await expectLater(ask(), throwsA(isA<DioException>()));
          }
          await back.future;
          await pumpEventQueue();
          expect(server.settingsReads, 4);
        });
      }
    });

    test('is not read beside a read whose settings failed', () async {
      final machines = server.holdNext();
      server.settingsFail = true;
      final before = expectLater(ask(), throwsA(isA<DioException>()));
      await machines.reached;
      await server.settingsAnswered.future;
      await pumpEventQueue();
      server.settingsFail = false;
      final after = ask();
      await pumpEventQueue();
      expect(server.reads, 1);
      machines.answerWith(['box']);
      await before;
      expect(await after, ['box']);
      expect(server.reads, 2);
    });

    test('fails for all who share a read that fails, without another try, '
        'and not for those before', () async {
      final first = server.holdNext();
      final before = ask();
      await first.reached;
      final after = [ask(), ask()];
      server.settingsFail = true;
      final failed = Future.wait([
        for (final asked in after)
          expectLater(asked, throwsA(isA<DioException>())),
      ]);
      first.answerWith(['box']);
      expect(await before, ['box']);
      await failed;
      expect(server.settingsReads, 2);

      server.settingsFail = false;
      expect(await ask(), ['box']);
    });

    test('is read after one that failed, for those who asked meanwhile',
        () async {
      final first = server.holdNextSettings();
      final before = expectLater(ask(), throwsA(isA<DioException>()));
      await first.reached;
      final after = ask();
      first.fail();
      await before;
      expect(await after, ['box']);
    });

    test('is read for another session at once, and never given to the one '
        'before', () async {
      final first = server.holdNext();
      final before = ask();
      await first.reached;
      final waiting = expectLater(ask(), throwsA(isA<DioException>()));

      api.updateAuthToken('token-bea');
      server.machines = ["bea's box"];
      expect(await Future.wait([ask()]), [
        ["bea's box"],
      ]);
      expect(server.askedAs, ['Bearer token-ada', 'Bearer token-bea']);

      first.answerWith(["ada's box"]);
      expect(await before, ["ada's box"]);
      await waiting;
      expect(server.reads, 2);
    });
  });

  test('parses chat context availability and saved-chat scoping', () {
    expect(parseTerminalChatContextForTest(null), (
      available: true,
      requiresSavedChat: false,
    ));
    expect(parseTerminalChatContextForTest(const {'chat': false}), (
      available: false,
      requiresSavedChat: false,
    ));
    expect(
      parseTerminalChatContextForTest(const {
        'chat': {'context_id': 'chat_id'},
      }),
      (available: true, requiresSavedChat: true),
    );
    // Open WebUI 0.13.4 lists a terminal template with the scope its
    // machines are made for, and no `contexts`.
    expect(parseTerminalChatContextForTest(null, scope: 'chat'), (
      available: true,
      requiresSavedChat: true,
    ));
    expect(parseTerminalChatContextForTest(null, scope: 'user'), (
      available: true,
      requiresSavedChat: false,
    ));

    final scoped = TerminalServerInfo(
      kind: TerminalServerKind.system,
      selectionId: 'scoped',
      baseUrl: Uri.parse('https://example.test'),
      requiresSavedChatContext: true,
    );
    expect(scoped.isAvailableForChatScope('sidebar-terminal'), isFalse);
    expect(scoped.isAvailableForChatScope('local:draft'), isFalse);
    expect(scoped.isAvailableForChatScope('temporary:socket'), isFalse);
    expect(scoped.isAvailableForChatScope('channel:team'), isFalse);
    expect(scoped.isAvailableForChatScope('saved-chat'), isTrue);
  });
}

/// A server that lists [machines], but for the reads a test holds.
final class _Tab extends TerminalFeatureEnabledNotifier {
  _Tab(this.before);

  final bool before;

  @override
  bool build() => before;

  @override
  void setEnabled(bool enabled) => state = enabled;
}

final class _MachineServer {
  _MachineServer._(this._http);

  final HttpServer _http;
  List<String> machines = ['box'];
  bool settingsFail = false;
  int settingsReads = 0;
  int machinesStatus = HttpStatus.ok;
  String? version = '0.14.3';
  int versionReads = 0;

  /// Whether the web client's page answers in place of the terminals.
  bool page = false;

  /// What an older server's address answers with; null for no such address.
  List<String>? olderMachines;
  Map<String, Object?> settings = {'ui': <String, Object?>{}};

  /// Completed once a read of the settings was answered.
  final settingsAnswered = Completer<void>();

  /// The `Authorization` of each read of the machines.
  final askedAs = <String?>[];
  int get reads => askedAs.length;
  _HeldRead? _held;
  _HeldRead? _heldSettings;
  _HeldRead? _heldConfig;

  String get url => 'http://127.0.0.1:${_http.port}';

  _HeldRead holdNext() => _held = _HeldRead();
  _HeldRead holdNextSettings() => _heldSettings = _HeldRead();
  _HeldRead holdNextConfig() => _heldConfig = _HeldRead();

  static Future<_MachineServer> start() async {
    final http = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final server = _MachineServer._(http);
    http.listen((request) => unawaited(server._answer(request)));
    return server;
  }

  Future<void> close() => _http.close(force: true);

  Future<void> _answer(HttpRequest request) async {
    var status = HttpStatus.ok;
    Object? body;
    switch (request.uri.path) {
      case '/api/config':
        final held = _heldConfig;
        _heldConfig = null;
        await held?.answer;
        versionReads++;
        body = {'version': version};
      case '/api/v1/users/user/settings':
        settingsReads++;
        final held = _heldSettings;
        _heldSettings = null;
        if (held != null) await held.answer;
        if (settingsFail || held != null) {
          status = HttpStatus.internalServerError;
        }
        body = settings;
      case '/api/v1/terminals/':
        final older = olderMachines;
        if (older == null) status = HttpStatus.notFound;
        body = [
          for (final id in older ?? const <String>[]) {'id': id, 'name': id},
        ];
      case '/api/v1/machines/':
        askedAs.add(request.headers.value('authorization'));
        status = machinesStatus;
        final held = _held;
        _held = null;
        final answer = await held?.answer;
        if (held?.dropped ?? false) {
          (await request.response.detachSocket(writeHeaders: false)).destroy();
          return;
        }
        body = [
          for (final id in answer ?? machines) {'id': id, 'name': id},
        ];
    }
    final html = page && request.uri.path.contains(RegExp('machines|terminals'));
    request.response
      ..statusCode = html ? HttpStatus.ok : status
      ..headers.contentType = html ? ContentType.html : ContentType.json
      ..write(html ? '<!doctype html>' : jsonEncode(body));
    await request.response.close();
    if (request.uri.path.endsWith('/settings') &&
        !settingsAnswered.isCompleted) {
      settingsAnswered.complete();
    }
  }
}

/// A read a test answers itself.
final class _HeldRead {
  final _reached = Completer<void>();
  final _answer = Completer<List<String>?>();

  Future<void> get reached => _reached.future;

  Future<List<String>?> get answer {
    _reached.complete();
    return _answer.future;
  }

  void answerWith(List<String> machines) => _answer.complete(machines);
  void fail() => _answer.complete(null);

  /// Its connection breaks without an answer.
  void drop() {
    dropped = true;
    _answer.complete(null);
  }

  bool dropped = false;
}
