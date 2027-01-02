import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_project.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/providers/hermes_session_news.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_transport.dart';
import 'package:conduit_core/features/hermes/services/hermes_project_places_store.dart';
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/app_lifecycle.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/ports/log_sink.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/host_ports.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:conduit_core/testing/fake_app_lifecycle.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:dio/dio.dart';
import 'package:fake_async/fake_async.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import 'support/edit_gateway.dart';

/// Lists [ids], newest first.
final class _Sessions implements HttpClientAdapter {
  List<String> ids = ['a', 'b', 'c'];
  int reads = 0;

  @override
  void close({bool force = false}) {}

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final list = options.uri.path == '/api/sessions';
    if (list) reads++;
    return ResponseBody.fromString(
      jsonEncode(
        list
            ? {
                'sessions': [
                  for (final (index, id) in ids.indexed)
                    {'id': id, 'title': id, 'last_active': 90000 - index},
                ],
              }
            : {'auth_required': false, 'gateway_running': true},
      ),
      200,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      },
    );
  }
}

Map<String, Object?> _project(
  String id,
  List<Object?> chats, {
  String? name,
  bool found = false,
  Object? color,
}) => {
  'id': id,
  'label': name ?? id,
  'isAuto': found,
  'color': color,
  'sessionCount': chats.length,
  'sessionIds': chats,
};

Map<String, Object?> _home(List<Object?> chats) => {
  'id': '__no_project__',
  'label': 'Home',
  'isNoProject': true,
  'sessionIds': chats,
};

const _second = Duration(seconds: 1);

/// What a gateway that looks at new folders took for its first tree.
const _slow = Duration(seconds: 12);

void main() {
  group('the places that a tree names', () {
    Map<String, String?>? read(List<Object?> projects) =>
        hermesProjectPlacesFrom({'projects': projects})
            ?.map((chat, project) => MapEntry(chat, project?.name));

    test('a chat is where it is named first, in a project somebody made before '
        'one that was found', () {
      check(
        read([
          _home(['a', 'x']),
          _project('/srv/pier', ['a', 'b'], name: 'pier', found: true),
          _project('p1', ['b', 'c', 'c'], name: 'Harbour'),
          _project('p2', ['c'], name: 'Garden'),
          // The same project again.
          _project('p1', ['d'], name: 'Another name'),
        ]),
      ).isNotNull().deepEquals({
        'b': 'Harbour',
        'c': 'Harbour',
        'd': 'Harbour',
        'a': 'pier',
        'x': null,
      });
    });

    test('what of it can\'t be read is left out', () {
      check(
        read([
          null,
          'pier',
          7,
          {'id': 'p0'},
          _project('', ['a']),
          _project('p1', ['a'], name: '  '),
          _project('p2', ['a'], name: 'x' * 5000),
          {..._project('p3', const []), 'sessionIds': 'a'},
          {..._project('p4', ['a']), 'id': 4},
          _project('p5', [null, 3, '', 'no id\n', 'x' * 5000, 'a']),
        ]),
      ).isNotNull().deepEquals({'a': 'p5'});
    });

    test('two folders that differ by a space are two projects', () {
      final places = hermesProjectPlacesFrom({
        'projects': [
          _project('/srv/orchard', ['a'], name: 'orchard', found: true),
          _project('/srv/orchard ', ['b'], name: 'orchard ', found: true),
        ],
      })!;
      check(places['a']!.id).equals('/srv/orchard');
      check(places['b']!.id).equals('/srv/orchard ');
      check(places['b']!.name).equals('orchard');
    });

    test('a colour is one only where it can be drawn', () {
      for (final (color, kept) in [
        ('#3b82f6', '#3b82f6'),
        ('red', null),
        ('#3b82f6; x', null),
        (7, null),
        (null, null),
      ]) {
        final places = hermesProjectPlacesFrom({
          'projects': [
            _project('p1', ['a'], color: color),
          ],
        });
        check(because: '$color', places!['a']!.color).equals(kept);
      }
    });

    test('one that names no chats at all is an older Hermes\'s', () {
      check(
        read([
          {'id': 'p1', 'label': 'Harbour', 'sessionCount': 3},
        ]),
      ).isNull();
      check(read([])).isNotNull().isEmpty();
    });

    for (final broken in [null, 'x', <Object?>[], {'projects': 'x'}]) {
      test('$broken is no tree', () {
        check(() => hermesProjectPlacesFrom(broken)).throws<FormatException>();
      });
    }
  });

  late InMemoryKeyValueStore store;
  setUp(() {
    store = InMemoryKeyValueStore();
    PreferencesStore.debugOverride(store);
    addTearDown(PreferencesStore.debugReset);
  });

  final config = HermesConfig(
    enabled: true,
    baseUrl: 'https://hermes.example',
    connectionId: 'conn-1',
    mode: HermesBackendMode.desktopGateway,
    desktopAuthKind: HermesDesktopAuthKind.legacyToken,
    desktopCredentials: HermesDesktopCredentials(legacyToken: 'token'),
  );

  /// The list on the screen, with the gateway answering `projects.tree` by [tree].
  void shown(
    void Function(
      FakeAsync async,
      EditGateway gateway,
      _Sessions rest,
      ProviderContainer container,
    )
    body, {
    bool on = true,
    Object? Function()? tree,
    bool holds = false,
  }) => fakeAsync((async) {
    final gateway = EditGateway()
      ..handler = (method, _) =>
          method == 'projects.tree' ? (tree ?? () => null)() : null;
    if (holds) gateway.holds['projects.tree'] = Completer();
    final rest = _Sessions();
    final service = HermesDesktopApiService(
      config: config,
      dio: Dio()..httpClientAdapter = rest,
      rpc: HermesDesktopRpcClient(
        channelFactory: (_, _, {httpClient}) => gateway.channel,
      ),
    );
    final container = ProviderContainer(
      overrides: [
        hermesApiServiceProvider.overrideWith((ref) {
          followHermesSessionNews(ref, service);
          return service;
        }),
        appLifecycleProvider.overrideWithValue(FakeAppLifecycle()),
      ],
    );
    container
      ..read(appSettingsProvider.notifier)
      ..listen(hermesProjectsProvider, (_, _) {});
    async.flushMicrotasks();
    if (on) {
      unawaited(
        container
            .read(appSettingsProvider.notifier)
            .setHermesGroupByProject(true),
      );
      async.flushMicrotasks();
    }
    container.listen(hermesSessionsProvider, (_, _) {});
    async.elapse(_second);
    body(async, gateway, rest, container);
    container.dispose();
    service.close();
    async.elapse(const Duration(minutes: 2));
  });

  int trees(EditGateway gateway) =>
      gateway.sent.where((f) => f['method'] == 'projects.tree').length;

  /// The groups as the list would show them: those without a place first.
  List<Object?>? groups(ProviderContainer container) {
    final arranged = container
        .read(hermesProjectsProvider.notifier)
        .arrange(container.read(hermesSessionsProvider).value!);
    if (arranged == null) return null;
    return [
      for (final chat in arranged.unplaced) chat.id,
      for (final group in arranged.groups)
        '${group.project?.name ?? '-'}: '
            '${group.sessions.map((chat) => chat.id).join(' ')}',
    ];
  }

  void tell(
    EditGateway gateway,
    String type, [
    Object? payload,
    String session = '',
  ]) =>
      gateway.incoming.add(
        jsonEncode({
          'jsonrpc': '2.0',
          'method': 'event',
          'params': {
            'type': type,
            'session_id': session,
            'payload': payload ?? const <String, Object?>{},
          },
        }),
      );

  Map<String, Object?> changed(String id, {required bool moved}) => {
    'changes': [
      {
        'session_ids': [id],
        'full_refresh': false,
        'tree_changed': moved,
      },
    ],
  };

  test('switched off, Hermes is asked for nothing new, whatever it tells', () {
    shown(on: false, (async, gateway, rest, container) {
      check(rest.reads).equals(1);
      // Not even a socket is opened for it.
      check(gateway.sent).isEmpty();
      check(groups(container)).isNull();
      unawaited(
        (container.read(hermesApiServiceProvider)! as HermesDesktopApiService)
            .pendingDecisionsForSession('a'),
      );
      async.elapse(_second);
      final before = gateway.sent.length;
      tell(gateway, 'projects.changed');
      tell(gateway, 'sessions.changed', changed('a', moved: true));
      async.elapse(const Duration(minutes: 1));
      check(rest.reads).equals(2);
      check([
        for (final frame in gateway.sent.skip(before)) frame['method'],
      ]).every((it) => it.equals('gateway.ping'));
      check(groups(container)).isNull();
      check(store.getStringList(PreferenceKeys.hermesProjectPlaces)).isNull();
    });
  });

  test('the list is there before the tree, and is grouped once that is', () {
    shown(
      holds: true,
      tree: () => {
        'projects': [
          _home(['b']),
          _project('p1', ['a'], name: 'Harbour'),
        ],
      },
      (async, gateway, rest, container) {
        check(container.read(hermesSessionsProvider).value!).length.equals(3);
        check(trees(gateway)).equals(1);
        check(groups(container)).isNull();
        async.elapse(_slow);
        check(groups(container)).isNull();
        gateway.holds['projects.tree']!.complete();
        async.elapse(_second);
        // The tree leaves 'c' out, as it does a messenger's chats.
        check(groups(container)).isNotNull().deepEquals(['Harbour: a', '-: b c']);
      },
    );
  });

  test('a start shows the places kept, and a chat begun since above them until '
      'Hermes has said where it belongs', () {
    Object? tree = {
      'projects': [
        _project('p1', ['a', 'b'], name: 'Harbour', color: '#3b82f6'),
        _home(['c']),
      ],
    };
    shown(tree: () => tree, (async, gateway, rest, container) {
      check(groups(container)).isNotNull().deepEquals(['Harbour: a b', '-: c']);
    });
    tree = {
      'projects': [
        _project('p1', ['a', 'b', 'new'], name: 'Harbour'),
        _home(['c']),
      ],
    };
    shown(holds: true, tree: () => tree, (async, gateway, rest, container) {
      check(groups(container)).isNotNull().deepEquals(['Harbour: a b', '-: c']);
      gateway.holds['projects.tree']!.complete();
      async.flushMicrotasks();
      gateway.holds['projects.tree'] = Completer<void>();
      rest.ids = ['new', 'a', 'b', 'c'];
      container.invalidate(hermesSessionsProvider);
      async.elapse(const Duration(milliseconds: 1));
      check(groups(container))
          .isNotNull()
          .deepEquals(['new', 'Harbour: a b', '-: c']);
      async.elapse(const Duration(seconds: 11));
      gateway.holds['projects.tree']!.complete();
      async.elapse(_second);
      check(groups(container))
          .isNotNull()
          .deepEquals(['Harbour: new a b', '-: c']);
    });
  });

  test('a tree is asked for again where something moved, and for no step of an '
      'answer', () {
    shown(
      tree: () => {
        'projects': [
          _project('p1', ['a', 'b', 'c'], name: 'Harbour'),
        ],
      },
      (async, gateway, rest, container) {
        check(trees(gateway)).equals(1);
        for (var step = 0; step < 30; step++) {
          tell(gateway, 'sessions.changed', changed('a', moved: false));
          async.elapse(const Duration(seconds: 4));
        }
        check(rest.reads).isGreaterThan(5);
        check(trees(gateway)).equals(1);

        tell(gateway, 'sessions.changed', changed('a', moved: true));
        async.elapse(const Duration(seconds: 11));
        check(trees(gateway)).equals(2);

        // Ten at once are one, and one more ten seconds later.
        for (var i = 0; i < 10; i++) {
          tell(gateway, 'projects.changed');
        }
        async.elapse(const Duration(minutes: 1));
        check(trees(gateway)).isLessOrEqual(4);
        final now = trees(gateway);
        async.elapse(const Duration(minutes: 10));
        check(trees(gateway)).equals(now);
      },
    );
  });

  test('a chat that moves while it is answered is in its place before the '
      'answer ends', () {
    var moved = false;
    shown(
      tree: () => {
        'projects': [
          _project('p1', ['a', if (!moved) 'b', 'c'], name: 'Harbour'),
          if (moved) _project('p2', ['b'], name: 'Garden'),
        ],
      },
      (async, gateway, rest, container) {
        check(groups(container)).isNotNull().deepEquals(['Harbour: a b c']);
        tell(gateway, 'session.info', {'running': true}, 'b');
        async.elapse(const Duration(seconds: 20));
        moved = true;
        tell(gateway, 'sessions.changed', changed('b', moved: true));
        async.elapse(_second);
        check(rest.reads, because: 'the list waits for the end').equals(1);
        check(
          groups(container),
        ).isNotNull().deepEquals(['Harbour: a c', 'Garden: b']);

        // One begun just now isn't listed yet: the list will ask, for it too.
        tell(gateway, 'session.info', {'running': true}, 'new');
        async.elapse(const Duration(seconds: 20));
        final asked = trees(gateway);
        tell(gateway, 'sessions.changed', changed('new', moved: true));
        async.elapse(const Duration(seconds: 20));
        check(trees(gateway)).equals(asked);

        // Nobody looks.
        (container.read(appLifecycleProvider) as FakeAppLifecycle).emit(
          AppLifecyclePhase.paused,
        );
        tell(gateway, 'sessions.changed', changed('b', moved: true));
        async.elapse(const Duration(seconds: 20));
        check(trees(gateway)).equals(asked);
      },
    );
  });

  test('a tree asked for before grouping was off and on again says nothing over '
      'the newer one', () {
    final names = ['Old', 'New'];
    Object? tree() => {
      'projects': [
        _project('p1', ['a', 'b', 'c'], name: names.removeAt(0)),
      ],
    };
    shown(holds: true, tree: tree, (async, gateway, rest, container) {
      final settings = container.read(appSettingsProvider.notifier);
      check(trees(gateway)).equals(1);
      final late = gateway.holds.remove('projects.tree')!;
      for (final on in [false, true]) {
        unawaited(settings.setHermesGroupByProject(on));
        async.elapse(_second);
      }
      check(trees(gateway)).equals(2);
      check(groups(container)).isNotNull().deepEquals(['New: a b c']);
      late.complete();
      async.elapse(_second);
      check(groups(container)).isNotNull().deepEquals(['New: a b c']);
      check(
        HermesProjectPlacesStore.of(hermesSetAsideScope(config))!['a']!.name,
      ).equals('New');
    });
  });

  test('a gateway that was too old is asked as it is back, though the list was '
      'read just now', () {
    Object? answer = {
      'projects': [
        {'id': 'p1', 'label': 'Harbour', 'sessionCount': 3},
      ],
    };
    shown(tree: () => answer, (async, gateway, rest, container) {
      check(container.read(hermesProjectsProvider).tooOld).isTrue();
      answer = {
        'projects': [
          _project('p1', ['a', 'b', 'c'], name: 'Harbour'),
        ],
      };
      tell(gateway, 'gateway.ready');
      async.elapse(const Duration(seconds: 11));
      check(rest.reads).equals(1);
      check(container.read(hermesProjectsProvider).tooOld).isFalse();
      check(groups(container)).isNotNull().deepEquals(['Harbour: a b c']);
    });
  });

  test('a gateway that is back after long is asked once its list is read again, '
      'for the chats of that', () {
    shown(
      tree: () => {
        'projects': [
          _project('p1', ['a', 'b', 'c', 'new'], name: 'Harbour'),
        ],
      },
      (async, gateway, rest, container) {
        async.elapse(const Duration(minutes: 2));
        final asked = trees(gateway);
        rest.ids = ['new', 'a', 'b', 'c'];
        tell(gateway, 'gateway.ready');
        async.elapse(_second);
        check(trees(gateway)).equals(asked + 1);
        check(groups(container)).isNotNull().deepEquals(['Harbour: new a b c']);
      },
    );
  });

  test('nothing is asked for while the app is away, and what is due as it is '
      'back', () {
    shown(
      tree: () => {
        'projects': [
          _project('p1', ['a', 'b', 'c'], name: 'Harbour'),
        ],
      },
      (async, gateway, rest, container) {
        final app = container.read(appLifecycleProvider) as FakeAppLifecycle;
        // Put off, as the last is not ten seconds ago; then the app goes.
        tell(gateway, 'projects.changed');
        async.elapse(_second);
        check(trees(gateway)).equals(1);
        app.emit(AppLifecyclePhase.paused);
        async.elapse(const Duration(seconds: 30));
        check(trees(gateway)).equals(1);
        app.emit(AppLifecyclePhase.resumed);
        async.elapse(_second);
        check(rest.reads).equals(1);
        check(trees(gateway)).equals(2);
      },
    );
  });

  test('the projects stand still while one is written in, and are in order '
      'again when somebody comes back', () {
    shown(
      tree: () => {
        'projects': [
          _project('p1', ['a'], name: 'Harbour'),
          _project('p2', ['b'], name: 'Garden'),
          _project('p3', ['d'], name: 'Pier'),
          _home(['c']),
        ],
      },
      (async, gateway, rest, container) {
        check(groups(container))
            .isNotNull()
            .deepEquals(['Harbour: a', 'Garden: b', '-: c']);
        rest.ids = ['c', 'b', 'd', 'a'];
        container.invalidate(hermesSessionsProvider);
        async.elapse(const Duration(seconds: 12));
        check(groups(container)).isNotNull().deepEquals([
          'Harbour: a',
          'Garden: b',
          'Pier: d',
          '-: c',
        ]);
        async.elapse(const Duration(minutes: 1));
        check(groups(container)).isNotNull().deepEquals([
          'Garden: b',
          'Pier: d',
          'Harbour: a',
          '-: c',
        ]);
      },
    );
  });

  for (final often in [true, false]) {
    test('the project with the newest chat is on top within a minute while the '
        'list is open, ${often ? 'however often it is' : 'though it is not'} '
        'asked for', () {
      shown(
        tree: () => {
          'projects': [
            _project('p1', ['a'], name: 'Harbour'),
            _project('p2', ['b'], name: 'Garden'),
            _home(['c']),
          ],
        },
        (async, gateway, rest, container) {
          // A window: it asks as it opens, and when it is told.
          List<Object?>? window = groups(container);
          container.listen(
            hermesProjectsProvider,
            (_, _) => window = groups(container),
          );
          check(window).isNotNull().deepEquals(['Harbour: a', 'Garden: b', '-: c']);
          rest.ids = ['b', 'a', 'c'];
          container.invalidate(hermesSessionsProvider);
          async.elapse(const Duration(seconds: 12));
          window = groups(container);
          check(window).isNotNull().deepEquals(['Harbour: a', 'Garden: b', '-: c']);
          for (var i = 0; i < 5; i++) {
            async.elapse(const Duration(seconds: 10));
            if (often) window = groups(container);
          }
          check(window).isNotNull().deepEquals(['Garden: b', 'Harbour: a', '-: c']);
        },
      );
    });
  }

  group('a tree that can\'t be read leaves the list as it is:', () {
    for (final (what, answer) in <(String, Object? Function())>[
      ('broken', () => {'projects': 'x'}),
      ('refused', () => throw const GatewayRefusal(5061, 'no such table')),
      ('too deep', () {
        Object? deep = 'x';
        for (var i = 0; i < 300; i++) {
          deep = [deep];
        }
        return {'projects': deep};
      }),
      ('larger than a frame may be', () => {'projects': 'x' * 3000000}),
    ]) {
      test(what, () {
        shown(tree: answer, (async, gateway, rest, container) {
          async.elapse(const Duration(seconds: 50));
          check(container.read(hermesSessionsProvider).value!).length.equals(3);
          check(groups(container)).isNull();
          check(container.read(hermesProjectsProvider).tooOld).isFalse();
          // The next is asked for no sooner than a minute after it.
          final asked = trees(gateway);
          check(asked).equals(1);
          for (var i = 0; i < 4; i++) {
            container.invalidate(hermesSessionsProvider);
            async.elapse(const Duration(seconds: 1));
          }
          check(trees(gateway)).equals(asked);
          async.elapse(const Duration(seconds: 30));
          check(trees(gateway)).equals(asked + 1);
        });
      });
    }

    test('one from before stays', () {
      var broken = false;
      shown(
        tree: () => broken
            ? {'projects': 'x'}
            : {
                'projects': [
                  _project('p1', ['a', 'b', 'c'], name: 'Harbour'),
                ],
              },
        (async, gateway, rest, container) {
          broken = true;
          tell(gateway, 'projects.changed');
          async.elapse(const Duration(seconds: 20));
          check(trees(gateway)).equals(2);
          check(groups(container)).isNotNull().deepEquals(['Harbour: a b c']);
        },
      );
    });
  });

  for (final (what, answer) in <(String, Object? Function())>[
    ('has no such call', () => throw const GatewayRefusal(-32601, 'unknown')),
    (
      'doesn\'t name its chats',
      () => {
        'projects': [
          {'id': 'p1', 'label': 'Harbour', 'sessionCount': 2},
        ],
      },
    ),
  ]) {
    test('a gateway that $what is said to be too old, and asked once', () {
      shown(tree: answer, (async, gateway, rest, container) {
        check(container.read(hermesProjectsProvider).tooOld).isTrue();
        check(groups(container)).isNull();
        for (var i = 0; i < 5; i++) {
          container.invalidate(hermesSessionsProvider);
          async.elapse(const Duration(seconds: 15));
        }
        check(trees(gateway)).equals(1);
      });
    });
  }

  test('of 2,000 chats in 312 projects it keeps those listed', () {
    final big = {
      'projects': [
        for (var p = 0; p < 312; p++)
          {
            ..._project('/srv/repo$p', [
              for (var c = p; c < 2000; c += 312) 'chat$c',
            ], name: 'repo$p', found: true),
            'repos': [
              {
                'id': '/srv/repo$p',
                'groups': [
                  {'id': 'main', 'sessions': <Object?>[]},
                ],
              },
            ],
            'previewSessions': [
              for (var c = 0; c < 3; c++)
                {'id': 'chat${p + c}', 'preview': 'x' * 400, 'cwd': '/srv/r$p'},
            ],
          },
      ],
    };
    check(hermesProjectPlacesFrom(big)).isNotNull().length.equals(2000);
    shown(tree: () => big, (async, gateway, rest, container) {
      check(groups(container)).isNotNull().deepEquals(['-: a b c']);
      rest.ids = [for (var c = 0; c < 100; c++) 'chat$c'];
      container.invalidate(hermesSessionsProvider);
      async.elapse(const Duration(seconds: 12));
      check(groups(container)).isNotNull().length.equals(100);
      final kept = HermesProjectPlacesStore.of(hermesSetAsideScope(config));
      check(kept).isNotNull().length.equals(100);
      check(store.getStringList(PreferenceKeys.hermesProjectPlaces)!.single)
          .has((it) => it.length, 'characters')
          .isLessThan(20000);
    });
  });

  for (final refused in const [
    PreferenceKeys.hermesProjectPlaces,
    PreferenceKeys.hermesClosedProjects,
  ]) {
    test("with $refused refused, the rest of a connection's projects is "
        'forgotten, and the failure told', () async {
      var refuses = false;
      PreferencesStore.debugOverride(
        InMemoryKeyValueStore(),
        writeInterceptor: (_, key, _) async =>
            refuses && key == refused ? false : null,
      );
      addTearDown(PreferencesStore.debugReset);
      for (final scope in ['gone', 'stays']) {
        await HermesProjectPlacesStore.keep(scope, {
          'tides': HermesProject.of('/srv/pier', 'Harbour', null),
        });
        await HermesProjectPlacesStore.keepClosed(scope, {'/srv/pier'});
      }
      refuses = true;
      await check(
        HermesProjectPlacesStore.clearScopes((scope) => scope == 'gone'),
      ).throws<StateError>();
      final placesRefused = refused == PreferenceKeys.hermesProjectPlaces;
      check(HermesProjectPlacesStore.of('gone') != null).equals(placesRefused);
      check(HermesProjectPlacesStore.closed('gone').isNotEmpty)
          .equals(!placesRefused);
      check(HermesProjectPlacesStore.of('stays')).isNotNull();
      check(HermesProjectPlacesStore.closed('stays')).isNotEmpty();
    });
  }

  test('back on a connection before its closed projects are written, they are as they '
      'were left', () async {
    final written = Completer<void>();
    final kept = InMemoryKeyValueStore();
    PreferencesStore.debugOverride(
      kept,
      writeInterceptor: (_, _, _) => written.future.then((_) => null),
    );
    addTearDown(PreferencesStore.debugReset);
    Future<void> close(String scope, Set<String> ids) =>
        HermesProjectPlacesStore.keepClosed(scope, ids);
    final writes = [
      HermesProjectPlacesStore.keep('home', {'tides': null}),
      close('home', {'p1'}),
      close('away', {'p9'}),
      close('home', {'p1', ''}),
    ];
    check(HermesProjectPlacesStore.closed('home')).deepEquals({'p1', ''});
    check(HermesProjectPlacesStore.closed('away')).deepEquals({'p9'});
    check(HermesProjectPlacesStore.of('home')).isNotNull();
    writes.add(
      HermesProjectPlacesStore.clearScopes((scope) => scope == 'away'),
    );
    check(HermesProjectPlacesStore.closed('away')).isEmpty();
    check(kept.getStringList(PreferenceKeys.hermesClosedProjects)).isNull();
    written.complete();
    await Future.wait(writes);
    check(HermesProjectPlacesStore.closed('home')).deepEquals({'p1', ''});
    check(HermesProjectPlacesStore.closed('away')).isEmpty();
    check(kept.getStringList(PreferenceKeys.hermesClosedProjects)!)
        .length
        .equals(1);
  });

  test('a closed project opens for the chat on screen as that turns out to be in it, '
      'and once', () {
    var inHarbour = ['a'];
    var inNone = ['b'];
    shown(
      tree: () => {
        'projects': [
          _project('p1', inHarbour, name: 'Harbour'),
          _home(inNone),
        ],
      },
      (async, gateway, rest, container) {
        container.listen(hermesClosedProjectsProvider, (_, _) {});
        final closed = container.read(hermesClosedProjectsProvider.notifier);
        Set<String> shut() => container.read(hermesClosedProjectsProvider);
        final harbour = HermesProject.of('p1', 'Harbour', null);
        closed
          ..toggle(harbour)
          ..toggle(null);
        void open(String id) {
          container
              .read(activeConversationProvider.notifier)
              .set(
                Conversation(
                  id: 'local:hermes_$id',
                  title: id,
                  createdAt: DateTime(2026),
                  updatedAt: DateTime(2026),
                ),
              );
          async.flushMicrotasks();
        }

        void listAgain() {
          container.invalidate(hermesSessionsProvider);
          async.elapse(const Duration(seconds: 12));
        }

        // A new chat, which has no place yet.
        rest.ids = ['new', 'a', 'b', 'c'];
        container.invalidate(hermesSessionsProvider);
        async.flushMicrotasks();
        open('new');
        check(shut()).deepEquals({'p1', ''});
        inHarbour = ['new', 'a'];
        listAgain();
        check(shut()).deepEquals({''});
        check(
          HermesProjectPlacesStore.closed(hermesSetAsideScope(config)),
        ).deepEquals({''});

        // Closed over it, it stays so, whatever else moves.
        closed.toggle(harbour);
        inNone = ['b', 'c'];
        tell(gateway, 'projects.changed');
        async.elapse(const Duration(seconds: 12));
        check(shut()).deepEquals({'', 'p1'});
        rest.ids = ['a', 'b', 'c'];
        listAgain();
        rest.ids = ['new', 'a', 'b', 'c'];
        listAgain();
        check(shut()).deepEquals({'', 'p1'});

        // Moved by Hermes, it opens the other.
        inHarbour = ['a'];
        inNone = ['new', 'b', 'c'];
        tell(gateway, 'projects.changed');
        async.elapse(const Duration(seconds: 12));
        check(shut()).deepEquals({'p1'});

        // And so does one that is opened.
        open('a');
        check(shut()).isEmpty();
      },
    );
  });

  for (final onScreen in [true, false]) {
    test('a project closed over the chat on screen opens for it again once that was left '
        'and is opened again${onScreen ? '' : ', though the list is away meanwhile'}, and '
        'not as the list is missing for a moment', () {
      shown(
        tree: () => {
          'projects': [
            _project('p1', ['a'], name: 'Harbour'),
          ],
        },
        (async, gateway, rest, container) {
          var list = container.listen(hermesClosedProjectsProvider, (_, _) {});
          void away() => list.close();
          void back() {
            list = container.listen(hermesClosedProjectsProvider, (_, _) {});
            async.flushMicrotasks();
          }

          final chats = container.read(activeConversationProvider.notifier);
          void open(String id) {
            chats.set(
              Conversation(
                id: id,
                title: id,
                createdAt: DateTime(2026),
                updatedAt: DateTime(2026),
              ),
            );
            async.flushMicrotasks();
          }

          final harbour = HermesProject.of('p1', 'Harbour', null);
          for (final leave in [chats.clear, () => open('saved-chat')]) {
            open('local:hermes_a');
            check(list.read()).isEmpty();
            container.read(hermesClosedProjectsProvider.notifier).toggle(harbour);

            // Read again, or opened as it is: it isn't left.
            rest.ids = ['b'];
            container.invalidate(hermesSessionsProvider);
            async.elapse(const Duration(seconds: 12));
            rest.ids = ['a', 'b'];
            container.invalidate(hermesSessionsProvider);
            async.elapse(const Duration(seconds: 12));
            open('local:hermes_a');
            check(list.read()).deepEquals({'p1'});

            if (!onScreen) away();
            leave();
            async.flushMicrotasks();
            if (onScreen) check(list.read()).deepEquals({'p1'});
            open('local:hermes_a');
            if (!onScreen) back();
            check(list.read()).isEmpty();
          }
        },
      );
    });
  }

  test('switched off again, nothing of it is kept', () {
    shown(
      tree: () => {
        'projects': [
          _project('p1', ['a'], name: 'Harbour'),
        ],
      },
      (async, gateway, rest, container) {
        check(HermesProjectPlacesStore.of(hermesSetAsideScope(config)))
            .isNotNull();
        final closed = container.read(hermesClosedProjectsProvider.notifier);
        final harbour = HermesProject.of('p1', 'Harbour', null);
        for (final project in [harbour, null, harbour, harbour]) {
          closed.toggle(project);
        }
        async.elapse(_second);
        check(HermesProjectPlacesStore.closed(hermesSetAsideScope(config)))
            .deepEquals({'', 'p1'});
        unawaited(
          container
              .read(appSettingsProvider.notifier)
              .setHermesGroupByProject(false),
        );
        async.elapse(_second);
        check(groups(container)).isNull();
        check(container.read(hermesClosedProjectsProvider)).isEmpty();
        for (final key in [
          PreferenceKeys.hermesProjectPlaces,
          PreferenceKeys.hermesClosedProjects,
        ]) {
          check(store.getStringList(key)).isNotNull().isEmpty();
        }
      },
    );
  });

  test('no log has the name, the id or the chats of a project', () {
    final lines = <String>[];
    DebugLogger.sink = _Lines(lines);
    addTearDown(() => DebugLogger.sink = const NullLogSink());
    for (final tree in <Object? Function()>[
      () => {
        'projects': [
          _project('/srv/secret-pier', ['secret-a'], name: 'Secret pier'),
        ],
      },
      () => throw const GatewayRefusal(5061, 'no /srv/secret-pier'),
      () => {'projects': 'Secret pier'},
    ]) {
      shown(tree: tree, (async, gateway, rest, container) {
        rest.ids = ['secret-a', 'b'];
        container.invalidate(hermesSessionsProvider);
        async.elapse(const Duration(minutes: 2));
      });
    }
    check(lines.any((line) => line.contains('projects-unread'))).isTrue();
    check(lines.join('\n').toLowerCase()).not((it) => it.contains('secret'));
  });
}

final class _Lines implements LogSink {
  _Lines(this.lines);

  final List<String> lines;

  @override
  bool get isVerbose => true;

  @override
  void write(
    LogLevel level,
    String message, {
    String? scope,
    Object? error,
    StackTrace? stackTrace,
  }) => lines.add('$message $error');
}
