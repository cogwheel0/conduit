import 'dart:async';
import 'dart:convert';

import 'package:checks/checks.dart';
import 'package:conduit/core/services/native_sheet_bridge.dart';
import 'package:conduit/features/settings/pages/hermes_mcp_settings_pages.dart';
import 'package:conduit/features/settings/pages/hermes_settings_pages.dart';
import 'package:conduit/features/settings/settings_page_module.dart';
import 'package:conduit/features/settings/settings_pages.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/platform/flutter_key_value_store.dart';
import 'package:conduit_core/features/hermes/models/hermes_bot.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_connection_profile.dart';
import 'package:conduit_core/features/hermes/models/hermes_toolset.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/providers/hermes_switches.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_transport.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

final AppLocalizations _l10n = lookupAppLocalizations(const Locale('en'));

final class _MockWebSocketChannel extends Mock implements WebSocketChannel {}

final class _MockWebSocketSink extends Mock implements WebSocketSink {}

/// A Desktop Gateway with its dashboard: the gateway answers the MCP RPCs,
/// the dashboard its catalog ([dashboardCatalog], or a 404 when null) and
/// its install. Every RPC and install is recorded.
final class _Hermes implements HttpClientAdapter {
  _Hermes({this.dashboardCatalog, this.gatewayCatalog = const []}) {
    when(() => channel.ready).thenAnswer((_) async {});
    when(() => channel.stream).thenAnswer((_) {
      scheduleMicrotask(
        () => incoming.add(
          jsonEncode({
            'jsonrpc': '2.0',
            'method': 'event',
            'params': {'type': 'gateway.ready', 'payload': {}},
          }),
        ),
      );
      return incoming.stream;
    });
    when(() => channel.sink).thenReturn(sink);
    when(() => sink.close()).thenAnswer((_) async {});
    when(() => sink.add(any())).thenAnswer((invocation) {
      final frame = Map<String, dynamic>.from(
        jsonDecode(invocation.positionalArguments.single as String) as Map,
      );
      final id = frame['id'];
      final method = frame['method'];
      if (id == null || method is! String) return;
      final params = Map<String, dynamic>.from(
        (frame['params'] as Map?) ?? const {},
      );
      rpcs.add((method, params));
      if (failOnce.remove(method)) {
        unawaited(
          Future.sync(() => gates.remove(method)?.future).then(
            (_) => incoming.add(
              jsonEncode({
                'jsonrpc': '2.0',
                'id': id,
                'error': {'code': -32000, 'message': 'Refused'},
              }),
            ),
          ),
        );
        return;
      }
      if (method == 'mcp.servers.list' &&
          failListOnceAdded &&
          (servers.isNotEmpty || calls('mcp.servers.remove').isNotEmpty)) {
        scheduleMicrotask(
          () => incoming.add(
            jsonEncode({
              'jsonrpc': '2.0',
              'id': id,
              'error': {'code': -32000, 'message': 'Unavailable'},
            }),
          ),
        );
        return;
      }
      final result = switch (method) {
        'mcp.servers.list' => {'servers': servers},
        'mcp.catalog' => {'servers': gatewayCatalog},
        'mcp.servers.add' => _added(params['name'] as String),
        'mcp.servers.remove' => _removed(params['name'] as String),
        'session.resume' => {
          'session_id': 'runtime-bot',
          'stored_session_id': 'stored-bot',
          'info': const {'running': false},
          'running': false,
        },
        _ => <String, Object?>{},
      };
      final answer = jsonEncode({'jsonrpc': '2.0', 'id': id, 'result': result});
      final gate = method == 'mcp.servers.add' ? addGate : gates.remove(method);
      if (gate != null) {
        if (method == 'mcp.servers.add') addGate = null;
        unawaited(gate.future.then((_) => incoming.add(answer)));
        return;
      }
      scheduleMicrotask(() => incoming.add(answer));
    });
  }

  /// Holds the next addition's answer until completed, when set.
  Completer<void>? addGate;

  /// Methods whose next call is refused.
  final failOnce = <String>{};

  /// Holds the next answer to each method named until completed.
  final gates = <String, Completer<void>>{};

  /// Holds the next dashboard install until completed, when set.
  Completer<void>? installGate;

  /// Holds the next dashboard catalog read until completed, when set.
  Completer<void>? catalogGate;

  /// The held catalog read reached the dashboard, and was answered.
  final catalogArrived = Completer<void>();
  final catalogAnswered = Completer<void>();

  final List<Map<String, Object?>>? dashboardCatalog;
  final List<Map<String, Object?>> gatewayCatalog;
  final channel = _MockWebSocketChannel();
  final sink = _MockWebSocketSink();
  final incoming = StreamController<dynamic>.broadcast();
  final rpcs = <(String, Map<String, dynamic>)>[];
  final installs = <Object?>[];
  final servers = <Map<String, Object?>>[];

  /// Names whose added server signs in with OAuth.
  final oauth = <String>{};

  /// Names the dashboard installs in the background, listed only later.
  final background = <String>{};

  /// Names the dashboard installs, then answers with an error.
  final failAfterInstall = <String>{};

  /// Whether the server list cannot be read once a server is added.
  var failListOnceAdded = false;

  /// What each switch of a server was sent, and what holds or refuses the next one.
  final switched = <(String, bool)>[];
  Completer<void>? switchGate;
  bool refuseSwitch = false;

  Future<(int, Map<String, Object?>)> _switch(String name, bool on) async {
    switched.add((name, on));
    final (gate, refused) = (switchGate, refuseSwitch);
    switchGate = null;
    refuseSwitch = false;
    await gate?.future;
    if (refused) return (500, {'detail': 'Refused'});
    servers.singleWhere((it) => it['name'] == name)['enabled'] = on;
    return (200, {'ok': true, 'name': name, 'enabled': on});
  }

  Map<String, Object?> _added(String name) {
    servers.add({
      'name': name,
      'transport': 'http',
      'url': 'https://tides.example/mcp',
      'auth': oauth.contains(name) ? 'oauth' : null,
      'enabled': true,
    });
    return {'ok': true, 'name': name};
  }

  Map<String, Object?> _removed(String name) {
    servers.removeWhere((server) => server['name'] == name);
    return {'ok': true};
  }

  List<Map<String, dynamic>> calls(String method) => [
    for (final (sent, params) in rpcs)
      if (sent == method) params,
  ];

  late final service = rebuilt();

  /// A client for this Hermes, as the app builds one again after its token
  /// is refreshed.
  HermesDesktopApiService rebuilt() => HermesDesktopApiService(
    config: HermesConfig(
      enabled: true,
      baseUrl: 'https://hermes.example',
      mode: HermesBackendMode.desktopGateway,
      desktopCredentials: HermesDesktopCredentials(legacyToken: 'token'),
    ),
    dio: Dio()..httpClientAdapter = this,
    rpc: HermesDesktopRpcClient(
      channelFactory: (_, _, {httpClient}) => channel,
    ),
  );

  @override
  void close({bool force = false}) {}

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    if (options.uri.path == '/api/mcp/catalog/install') {
      final gate = installGate;
      installGate = null;
      await gate?.future;
    }
    final catalogGate = options.uri.path == '/api/mcp/catalog'
        ? this.catalogGate
        : null;
    if (catalogGate != null) {
      this.catalogGate = null;
      catalogArrived.complete();
      await catalogGate.future;
    }
    final (status, body) = switch ('${options.method} ${options.uri.path}') {
      final it when it.startsWith('PUT /api/mcp/servers/') => await _switch(
        options.uri.pathSegments[3],
        (options.data as Map)['enabled'] as bool,
      ),
      'GET /api/status' => (
        200,
        {'auth_required': false, 'gateway_running': true},
      ),
      'GET /api/mcp/catalog' when dashboardCatalog != null => (
        200,
        {'entries': dashboardCatalog},
      ),
      'POST /api/mcp/catalog/install' => () {
        installs.add(options.data);
        final name = (options.data as Map)['name'] as String;
        final later = background.contains(name);
        if (!later) _added(name);
        if (failAfterInstall.contains(name)) {
          return (500, {'detail': 'Install failed'});
        }
        return (200, {'ok': true, 'name': name, 'background': later});
      }(),
      _ => (404, {'detail': 'Not Found'}),
    };
    if (catalogGate != null) catalogAnswered.complete();
    return ResponseBody.fromString(
      jsonEncode(body),
      status,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      },
    );
  }

  Future<void> dispose() async {
    service.close();
    await incoming.close();
  }
}

/// The MCP pages as Settings drives them.
final class _Rig {
  _Rig(this.tester, this.container);

  final WidgetTester tester;
  final ProviderContainer container;

  HermesMcpSettingsPages get module => container
      .read(settingsPageModulesProvider)
      .whereType<HermesMcpSettingsPages>()
      .single;

  NativeSheetDetailConfig page(String id) =>
      container.read(settingsPagesProvider)[id]!;

  List<NativeSheetItemConfig> rows(String id) => [
    ...page(id).items,
    for (final section in page(id).sections) ...section.items,
  ];

  Iterable<String> titles(String id) => rows(id).map((row) => row.title);

  Future<void> open(String id) async {
    if (container.read(settingsPagesProvider)[id] == null) {
      container.read(settingsPagesProvider.notifier).register([
        NativeSheetDetailConfig(id: id, title: ''),
      ]);
    }
    await settle(module.hydrate(id, _l10n));
  }

  Future<void> change(String id, [Object? value = true]) =>
      settle(module.handleChange(id, value, _l10n));

  /// Lets what a change left running come to its end.
  Future<void> frames() async {
    for (var i = 0; i < 20; i++) {
      await tester.pump(const Duration(milliseconds: 10));
    }
  }

  Future<void> settle(Future<Object?> work) async {
    var done = false;
    unawaited(work.whenComplete(() => done = true));
    for (var i = 0; i < 500 && !done; i++) {
      await tester.pump(const Duration(milliseconds: 10));
    }
    await work;
  }
}

const _homeConnection = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa';

/// Hermes on, with the Desktop Gateway connection [_homeConnection] in use.
final class _DesktopHome extends HermesConfigController {
  @override
  HermesConfig build() => HermesConfig(
    enabled: true,
    connectionId: _homeConnection,
    baseUrl: 'https://hermes.example',
    mode: HermesBackendMode.desktopGateway,
    desktopCredentials: HermesDesktopCredentials(legacyToken: 'token'),
  );
}

ProviderContainer _container(_Hermes hermes) => ProviderContainer(
  retry: (_, _) => null,
  overrides: [hermesApiServiceProvider.overrideWithValue(hermes.service)],
);

HermesMcpSettingsPages _module(ProviderContainer container) => container
    .read(settingsPageModulesProvider)
    .whereType<HermesMcpSettingsPages>()
    .single;

/// Settings' hydration of page [id], as opening it starts it.
Future<void> _hydrate(ProviderContainer container, String id) {
  if (container.read(settingsPagesProvider)[id] == null) {
    container.read(settingsPagesProvider.notifier).register([
      NativeSheetDetailConfig(id: id, title: ''),
    ]);
  }
  return _module(container).hydrate(id, _l10n);
}

List<String> _rowIds(ProviderContainer container, String id) {
  final page = container.read(settingsPagesProvider)[id]!;
  return [
    for (final row in page.items) row.id,
    for (final section in page.sections)
      for (final row in section.items) row.id,
  ];
}

/// Completes once page [hermesMcpPageId]'s rows satisfy [test].
Future<void> _whenRows(
  ProviderContainer container,
  bool Function(List<String> ids) test,
) {
  final done = Completer<void>();
  late final ProviderSubscription<Object?> watch;
  watch = container.listen<Object?>(settingsPagesProvider, (_, pages) {
    final page = container.read(settingsPagesProvider)[hermesMcpPageId];
    if (page != null &&
        test(_rowIds(container, hermesMcpPageId)) &&
        !done.isCompleted) {
      done.complete();
      watch.close();
    }
  });
  return done.future;
}

String _entryPage(String name) =>
    '$hermesMcpCatalogEntryPagePrefix${Uri.encodeComponent(name)}';

void main() {
  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    PreferencesStore.debugOverride(await FlutterKeyValueStore.load());
  });
  tearDown(PreferencesStore.debugReset);

  /// Opens the MCP page, then the catalog.
  Future<_Rig> openCatalog(WidgetTester tester, _Hermes hermes) async {
    final container = ProviderContainer(
      retry: (_, _) => null,
      overrides: [hermesApiServiceProvider.overrideWithValue(hermes.service)],
    );
    addTearDown(container.dispose);
    final rig = _Rig(tester, container);
    await rig.open(hermesMcpPageId);
    await rig.open(hermesMcpCatalogPageId);
    return rig;
  }

  /// Opens [name]'s catalog page and adds it with [values].
  Future<void> add(
    _Rig rig,
    String name, [
    Map<String, String> values = const {},
  ]) async {
    await rig.open(_entryPage(name));
    for (final MapEntry(:key, :value) in values.entries) {
      await rig.change(hermesMcpRowId('catalog-credential', name, key), value);
    }
    await rig.change(hermesMcpRowId('catalog-add', name));
  }

  // Hermes 1.0 removed its catalog: the page showed an empty catalog whose
  // install Hermes refuses. Adding a server by hand stays. The catalog is
  // read beside the servers, and a slow read never holds their list.
  for (final (dashboard, offered) in [
    (<Map<String, Object?>>[], false),
    (
      <Map<String, Object?>>[
        {'name': 'tide-tables', 'installed': true},
      ],
      true,
    ),
  ]) {
    test('a Hermes ${offered ? 'with' : 'without'} a catalog '
        '${offered ? 'keeps' : 'loses'} Add from Catalog, and its servers '
        'show while the catalog is still read', () async {
      final held = Completer<void>();
      final hermes = _Hermes(dashboardCatalog: dashboard)
        ..servers.add({'name': 'tides', 'transport': 'http', 'enabled': true})
        ..catalogGate = held;
      addTearDown(hermes.dispose);
      final container = _container(hermes);
      addTearDown(container.dispose);
      final serversShown = _whenRows(
        container,
        (ids) => ids.contains(hermesMcpServerPageId('tides')),
      );

      final opened = _hydrate(container, hermesMcpPageId);
      // The servers show while the catalog read is held. (Were the list to
      // wait for it, the read arriving is the last thing that happens.)
      await Future.any([
        serversShown,
        hermes.catalogArrived.future.then((_) => pumpEventQueue()),
      ]);
      var ids = _rowIds(container, hermesMcpPageId);
      check(ids).contains(hermesMcpServerPageId('tides'));
      // Offered until the read says there is no catalog.
      check(ids).contains(hermesMcpCatalogPageId);

      final rowGone = _whenRows(
        container,
        (ids) => !ids.contains(hermesMcpCatalogPageId),
      );
      held.complete();
      await opened;
      await hermes.catalogAnswered.future;
      // Gone once the read is applied; kept, with nothing to wait for, once
      // its answer has been taken in.
      await (offered ? pumpEventQueue() : rowGone);
      ids = _rowIds(container, hermesMcpPageId);
      check(ids).contains(hermesMcpAddPageId);
      check(ids).contains(hermesMcpServerPageId('tides'));
      check(ids.contains(hermesMcpCatalogPageId)).equals(offered);
    });
  }

  test('a catalog read the list started changes nothing once a newer read '
      'answered, or once Settings is gone', () async {
    final dashboard = <Map<String, Object?>>[];
    final held = Completer<void>();
    final hermes = _Hermes(dashboardCatalog: dashboard)..catalogGate = held;
    addTearDown(hermes.dispose);
    final container = _container(hermes);
    addTearDown(container.dispose);
    await _hydrate(container, hermesMcpPageId);
    await hermes.catalogArrived.future;

    // Opening the catalog reads it again, and that read finds an entry.
    dashboard.add({'name': 'tide-tables'});
    await _hydrate(container, hermesMcpCatalogPageId);
    // The list's read, older, then says there is no catalog.
    dashboard.clear();
    held.complete();
    await hermes.catalogAnswered.future;
    await pumpEventQueue();
    check(_rowIds(container, hermesMcpPageId)).contains(hermesMcpCatalogPageId);

    // A read still out when Settings goes ends with nothing to apply (an
    // error thrown then would fail this test).
    final late = Completer<void>();
    final second = _Hermes(dashboardCatalog: const [])..catalogGate = late;
    addTearDown(second.dispose);
    final gone = _container(second);
    var goneDisposed = false;
    addTearDown(() {
      if (!goneDisposed) gone.dispose();
    });
    await _hydrate(gone, hermesMcpPageId);
    await second.catalogArrived.future;
    gone.dispose();
    goneDisposed = true;
    late.complete();
    await second.catalogAnswered.future;
    await pumpEventQueue();
  });

  // A catalog server was added with its name only, so one that needs keys
  // was refused, or added without them.
  testWidgets('asks for what a catalog server needs and adds it with that', (
    tester,
  ) async {
    final hermes = _Hermes(
      dashboardCatalog: [
        {
          'name': 'tide-tables',
          'description': 'Tide times for the coast',
          'installed': false,
          'auth_type': 'api_key',
          'required_env': [
            {
              'name': 'TIDE_API_KEY',
              'prompt': 'Tide tables API key',
              'required': true,
            },
            {
              'name': 'TIDE_REGION',
              'prompt': 'Coast region',
              'required': false,
            },
          ],
        },
      ],
    );
    final rig = await openCatalog(tester, hermes);
    check(rig.rows(hermesMcpCatalogPageId).single.subtitle).equals(
      'Tide times for the coast\n'
      // The optional value is named as optional.
      '${_l10n.hermesMcpCatalogAsks('TIDE_API_KEY, ${_l10n.hermesMcpValueOptional('TIDE_REGION')}')}',
    );
    await rig.open(_entryPage('tide-tables'));
    check(rig.titles(_entryPage('tide-tables')))
      ..contains('Tide tables API key')
      ..contains('Coast region');

    // Required: refused until it is given.
    await add(rig, 'tide-tables', {'TIDE_API_KEY': '  '});
    check(hermes.installs).isEmpty();
    check(rig.titles(_entryPage('tide-tables')))
        .contains(_l10n.hermesMcpFillRequired);

    // Optional: left out when empty.
    await rig.change(
      hermesMcpRowId('catalog-credential', 'tide-tables', 'TIDE_API_KEY'),
      'synthetic-tide-key',
    );
    await rig.change(hermesMcpRowId('catalog-add', 'tide-tables'));

    check(hermes.installs).deepEquals([
      {
        'name': 'tide-tables',
        'enable': true,
        'env': {'TIDE_API_KEY': 'synthetic-tide-key'},
      },
    ]);
    check(hermes.calls('mcp.servers.add')).isEmpty();
    await hermes.dispose();
  });

  testWidgets('a page left before Add adds nothing, and forgets its values', (
    tester,
  ) async {
    final hermes = _Hermes(
      dashboardCatalog: [
        {
          'name': 'tide-tables',
          'installed': false,
          'required_env': [
            {'name': 'TIDE_API_KEY', 'prompt': 'Tide tables API key'},
          ],
        },
      ],
    );
    final rig = await openCatalog(tester, hermes);
    await rig.open(_entryPage('tide-tables'));
    await rig.change(
      hermesMcpRowId('catalog-credential', 'tide-tables', 'TIDE_API_KEY'),
      'synthetic-tide-key',
    );
    rig.module.pageLeft(_entryPage('tide-tables'));
    await rig.change(hermesMcpRowId('catalog-add', 'tide-tables'));

    check(hermes.installs).isEmpty();
    check(hermes.calls('mcp.servers.add')).isEmpty();
    await hermes.dispose();
  });

  testWidgets('a server whose values this connection cannot send is not '
      'offered', (tester) async {
    // No dashboard: the gateway's catalog names what an entry needs, and its
    // add takes no values.
    final hermes = _Hermes(
      gatewayCatalog: [
        {
          'name': 'tide-tables',
          'installed': false,
          'requires': ['TIDE_API_KEY'],
        },
        {'name': 'tide-notes', 'installed': false, 'requires': <String>[]},
      ],
    );
    final rig = await openCatalog(tester, hermes);
    final tables = rig
        .rows(hermesMcpCatalogPageId)
        .singleWhere((row) => row.title == 'tide-tables');
    check(tables.subtitle).equals(_l10n.hermesMcpCatalogNeeds('TIDE_API_KEY'));
    check(tables.disabled).isTrue();

    await add(rig, 'tide-notes');
    check(
      hermes.calls('mcp.servers.add').map((it) => (it['name'], it['preset'])),
    ).deepEquals([('tide-notes', 'tide-notes')]);
    check(hermes.installs).isEmpty();
    await hermes.dispose();
  });

  // Added through the gateway, an entry skipped the setup the dashboard's
  // install runs for it.
  testWidgets('an entry from the dashboard is installed by it', (tester) async {
    final hermes = _Hermes(
      dashboardCatalog: [
        {'name': 'tide-notes', 'installed': false, 'required_env': <Object?>[]},
      ],
    );
    final rig = await openCatalog(tester, hermes);
    await add(rig, 'tide-notes');

    check(hermes.installs).deepEquals([
      {'name': 'tide-notes', 'enable': true, 'env': <String, String>{}},
    ]);
    check(hermes.calls('mcp.servers.add')).isEmpty();
    await hermes.dispose();
  });

  // A failure after the install left the list without the server, so a
  // retry asked for every value again.
  testWidgets('the list shows a server added before a failure', (tester) async {
    final hermes = _Hermes(
      dashboardCatalog: [
        {'name': 'tide-notes', 'installed': false, 'required_env': <Object?>[]},
      ],
    )..failAfterInstall.add('tide-notes');
    final rig = await openCatalog(tester, hermes);
    await add(rig, 'tide-notes');

    check(rig.titles(_entryPage('tide-notes')))
        .contains(_l10n.hermesMcpActionFailed);
    check(rig.titles(hermesMcpPageId))
      ..contains('tide-notes')
      ..not((it) => it.contains(_l10n.hermesMcpNone));
    await hermes.dispose();
  });

  // With the list unreadable after the add, a server that signs in with
  // OAuth was left without signing in, and nothing said so.
  testWidgets('a list that cannot be read still goes on to sign in', (
    tester,
  ) async {
    final hermes = _Hermes(
      dashboardCatalog: [
        {
          'name': 'tide-calendar',
          'installed': false,
          'auth_type': 'oauth',
          'required_env': <Object?>[],
        },
      ],
    )..failListOnceAdded = true;
    final rig = await openCatalog(tester, hermes);
    await add(rig, 'tide-calendar');

    check(hermes.calls('mcp.servers.oauth.start').map((it) => it['name']))
        .deepEquals(['tide-calendar']);
    await hermes.dispose();
  });

  testWidgets('one still installing says so, and when to sign in', (
    tester,
  ) async {
    final hermes =
        _Hermes(
            dashboardCatalog: [
              {
                'name': 'tide-calendar',
                'installed': false,
                'auth_type': 'oauth',
                'required_env': <Object?>[],
              },
            ],
          )
          ..oauth.add('tide-calendar')
          ..background.add('tide-calendar');
    final rig = await openCatalog(tester, hermes);
    await add(rig, 'tide-calendar');

    check(rig.page(hermesMcpPageId).announcement)
        .equals(_l10n.hermesMcpStillInstallingSignIn('tide-calendar'));
    check(hermes.calls('mcp.servers.oauth.start')).isEmpty();
    await hermes.dispose();
  });

  testWidgets('a server that signs in with OAuth goes on to sign in', (
    tester,
  ) async {
    final hermes = _Hermes(
      dashboardCatalog: [
        {
          'name': 'tide-calendar',
          'installed': false,
          'auth_type': 'oauth',
          'required_env': <Object?>[],
        },
      ],
    )..oauth.add('tide-calendar');
    final rig = await openCatalog(tester, hermes);
    await add(rig, 'tide-calendar');

    check(hermes.calls('mcp.servers.oauth.start').map((it) => it['name']))
        .deepEquals(['tide-calendar']);
    // The fake starts no sign-in, so it does not finish: the server is still
    // added, and the page says where to sign in again.
    check(rig.page(hermesMcpPageId).announcement)
        .equals(_l10n.hermesMcpAddedSignInUnfinished('tide-calendar'));
    await hermes.dispose();
  });

  testWidgets('an addition answered after its form was left and opened '
      'again leaves the new form alone', (tester) async {
    final hermes = _Hermes();
    final container = ProviderContainer(
      retry: (_, _) => null,
      overrides: [hermesApiServiceProvider.overrideWithValue(hermes.service)],
    );
    addTearDown(container.dispose);
    final rig = _Rig(tester, container);
    await rig.open(hermesMcpPageId);
    await rig.open(hermesMcpAddPageId);
    await rig.change(hermesMcpRowId('add-name'), 'tide-notes');
    await rig.change(hermesMcpRowId('add-url'), 'https://tides.example/mcp');
    final gate = hermes.addGate = Completer<void>();
    final adding = rig.module.handleChange(hermesMcpRowId('add'), true, _l10n);
    await tester.pump();

    // Left, then Add opened again and filled in, before the answer.
    rig.module.pageLeft(hermesMcpAddPageId);
    await rig.open(hermesMcpAddPageId);
    await rig.change(hermesMcpRowId('add-name'), 'tide-more');
    gate.complete();
    await rig.settle(adding);

    check(container.read(settingsPagesProvider).closeRequests.keys)
        .not((it) => it.contains(hermesMcpAddPageId));
    await rig.change(hermesMcpRowId('add'));
    check(hermes.calls('mcp.servers.add').last['name']).equals('tide-more');
    await hermes.dispose();
  });

  testWidgets('a server removed whose list then cannot be read is still '
      'gone', (tester) async {
    final hermes = _Hermes().._added('tide-notes');
    final container = ProviderContainer(
      retry: (_, _) => null,
      overrides: [hermesApiServiceProvider.overrideWithValue(hermes.service)],
    );
    addTearDown(container.dispose);
    final rig = _Rig(tester, container);
    await rig.open(hermesMcpPageId);
    check(rig.titles(hermesMcpPageId)).contains('tide-notes');

    hermes.failListOnceAdded = true;
    await rig.change(hermesMcpRowId('remove', 'tide-notes'));
    await rig.frames();

    check(hermes.calls('mcp.servers.remove')).length.equals(1);
    check(rig.titles(hermesMcpPageId))
      ..not((it) => it.contains('tide-notes'))
      ..contains(_l10n.hermesMcpLoadFailed);
    await hermes.dispose();
  });

  testWidgets('a server removed is gone at once, and back with its name said '
      'when that is refused', (tester) async {
    final hermes = _Hermes().._added('tide-notes');
    final container = ProviderContainer(
      retry: (_, _) => null,
      overrides: [hermesApiServiceProvider.overrideWithValue(hermes.service)],
    );
    addTearDown(container.dispose);
    final rig = _Rig(tester, container);
    await rig.open(hermesMcpPageId);

    final gate = hermes.gates['mcp.servers.remove'] = Completer<void>();
    hermes.failOnce.add('mcp.servers.remove');
    var done = false;
    unawaited(
      rig.module
          .handleChange(hermesMcpRowId('remove', 'tide-notes'), true, _l10n)
          .whenComplete(() => done = true),
    );
    await tester.pump(const Duration(milliseconds: 10));
    // Settings hands over no other press before that.
    check(done).isTrue();
    check(rig.titles(hermesMcpPageId)).not((it) => it.contains('tide-notes'));
    gate.complete();
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 10));
    }
    check(rig.titles(hermesMcpPageId))
      ..contains('tide-notes')
      ..contains(_l10n.deleteRefused('tide-notes'));
    await hermes.dispose();
  });

  /// The MCP page on a connection a test can switch away from.
  Future<(_Rig, NotifierProvider<_Active, String?>)> onConnection(
    WidgetTester tester,
    _Hermes hermes,
  ) async {
    final active = NotifierProvider<_Active, String?>(_Active.new);
    final container = ProviderContainer(
      retry: (_, _) => null,
      overrides: [
        hermesApiServiceProvider.overrideWithValue(hermes.service),
        hermesActiveConnectionIdProvider.overrideWith(
          (ref) => ref.watch(active),
        ),
      ],
    );
    addTearDown(container.dispose);
    final rig = _Rig(tester, container);
    await rig.open(hermesMcpPageId);
    return (rig, active);
  }

  testWidgets('an install answered after another connection took over goes '
      'on to no sign-in there', (tester) async {
    final hermes = _Hermes(
      dashboardCatalog: [
        {
          'name': 'tide-calendar',
          'installed': false,
          'auth_type': 'oauth',
          'required_env': <Object?>[],
        },
      ],
    )..oauth.add('tide-calendar');
    final (rig, active) = await onConnection(tester, hermes);
    await rig.open(hermesMcpCatalogPageId);
    await rig.open(_entryPage('tide-calendar'));
    final gate = hermes.installGate = Completer<void>();
    final adding = rig.module.handleChange(
      hermesMcpRowId('catalog-add', 'tide-calendar'),
      true,
      _l10n,
    );
    await tester.pump();

    rig.container.read(active.notifier).use('work');
    gate.complete();
    await rig.settle(adding);

    check(hermes.calls('mcp.servers.oauth.start')).isEmpty();
    check(rig.page(hermesMcpPageId).announcement).isNull();
    await hermes.dispose();
  });

  testWidgets('a catalog read across a token refresh is still shown', (
    tester,
  ) async {
    final hermes = _Hermes(
      gatewayCatalog: [
        {'name': 'tide-tables', 'installed': false, 'requires': <String>[]},
      ],
    );
    final client = NotifierProvider<_Client, HermesDesktopApiService?>(
      () => _Client(hermes.service),
    );
    final container = ProviderContainer(
      retry: (_, _) => null,
      overrides: [
        hermesApiServiceProvider.overrideWith((ref) => ref.watch(client)),
      ],
    );
    addTearDown(container.dispose);
    container.listen(hermesApiServiceProvider, (_, _) {});
    final rig = _Rig(tester, container);
    await rig.open(hermesMcpPageId);
    final reading = hermes.gates['mcp.catalog'] = Completer<void>();
    container.read(settingsPagesProvider.notifier).register([
      NativeSheetDetailConfig(id: hermesMcpCatalogPageId, title: ''),
    ]);
    final opening = rig.module.hydrate(hermesMcpCatalogPageId, _l10n);
    await tester.pump();

    // A token refresh builds the client again; the connection is the same.
    container.read(client.notifier).use(hermes.rebuilt());
    await tester.pump();
    reading.complete();
    await rig.settle(opening);

    check(rig.titles(hermesMcpCatalogPageId)).contains('tide-tables');
    await hermes.dispose();
  });

  testWidgets('an install answered after the same connection rebuilt its '
      'client goes on to sign in', (tester) async {
    final hermes = _Hermes(
      dashboardCatalog: [
        {
          'name': 'tide-calendar',
          'installed': false,
          'auth_type': 'oauth',
          'required_env': <Object?>[],
        },
      ],
    )..oauth.add('tide-calendar');
    final client = NotifierProvider<_Client, HermesDesktopApiService?>(
      () => _Client(hermes.service),
    );
    final container = ProviderContainer(
      retry: (_, _) => null,
      overrides: [
        hermesApiServiceProvider.overrideWith((ref) => ref.watch(client)),
      ],
    );
    addTearDown(container.dispose);
    container.listen(hermesApiServiceProvider, (_, _) {});
    final rig = _Rig(tester, container);
    await rig.open(hermesMcpPageId);
    await rig.open(hermesMcpCatalogPageId);
    await rig.open(_entryPage('tide-calendar'));
    final gate = hermes.installGate = Completer<void>();
    final adding = rig.module.handleChange(
      hermesMcpRowId('catalog-add', 'tide-calendar'),
      true,
      _l10n,
    );
    await tester.pump();

    // A token refresh builds the client again; the connection is the same.
    container.read(client.notifier).use(hermes.rebuilt());
    await tester.pump();
    gate.complete();
    await rig.settle(adding);

    check(hermes.calls('mcp.servers.oauth.start').map((it) => it['name']))
        .deepEquals(['tide-calendar']);
    await hermes.dispose();
  });

  testWidgets('a list read overtaken by a failed one leaves the page saying '
      'so', (tester) async {
    final hermes = _Hermes();
    final container = ProviderContainer(
      retry: (_, _) => null,
      overrides: [hermesApiServiceProvider.overrideWithValue(hermes.service)],
    );
    addTearDown(container.dispose);
    final rig = _Rig(tester, container);
    // The first read waits; a second, after an addition, fails.
    final gate = hermes.gates['mcp.servers.list'] = Completer<void>();
    container.read(settingsPagesProvider.notifier).register([
      NativeSheetDetailConfig(id: hermesMcpPageId, title: ''),
    ]);
    final opening = rig.module.hydrate(hermesMcpPageId, _l10n);
    await tester.pump();
    await rig.open(hermesMcpAddPageId);
    await rig.change(hermesMcpRowId('add-name'), 'tide-notes');
    await rig.change(hermesMcpRowId('add-url'), 'https://tides.example/mcp');
    hermes.failListOnceAdded = true;
    await rig.change(hermesMcpRowId('add'));

    gate.complete();
    await rig.settle(opening);

    check(rig.rows(hermesMcpPageId).map((row) => row.id))
        .not((ids) => ids.contains('$hermesMcpPageId-loading'));
    check(rig.rows(hermesMcpPageId).map((row) => row.title))
        .contains(_l10n.hermesMcpLoadFailed);
    await hermes.dispose();
  });

  testWidgets('a list read again that fails keeps the list, with word that '
      'it could not be read', (tester) async {
    final hermes = _Hermes().._added('tide-notes');
    final container = ProviderContainer(
      retry: (_, _) => null,
      overrides: [hermesApiServiceProvider.overrideWithValue(hermes.service)],
    );
    addTearDown(container.dispose);
    final rig = _Rig(tester, container);
    await rig.open(hermesMcpPageId);

    hermes.failListOnceAdded = true;
    await rig.open(hermesMcpPageId);

    final ids = rig.rows(hermesMcpPageId).map((row) => row.id);
    check(ids).contains('$hermesMcpPageId-notice');
    check(rig.titles(hermesMcpPageId)).contains('tide-notes');

    hermes.failListOnceAdded = false;
    await rig.open(hermesMcpPageId);
    check(rig.rows(hermesMcpPageId).map((row) => row.id))
        .not((ids) => ids.contains('$hermesMcpPageId-notice'));
    await hermes.dispose();
  });

  testWidgets('a catalog opened again leads to its entries before it is read '
      'again', (tester) async {
    final hermes = _Hermes(
      gatewayCatalog: [
        {'name': 'tide-tables', 'installed': false, 'requires': <String>[]},
      ],
    );
    final rig = await openCatalog(tester, hermes);
    final entry = _entryPage('tide-tables');
    check(rig.container.read(settingsPagesProvider).contains(entry)).isTrue();

    // Settings closes, forgetting its pages, and opens the catalog again
    // while it is read again.
    rig.module.settingsClosed();
    rig.container.read(settingsPagesProvider.notifier).clear();
    final reading = hermes.gates['mcp.catalog'] = Completer<void>();
    final opening = rig.module.hydrate(hermesMcpCatalogPageId, _l10n);
    await tester.pump(const Duration(milliseconds: 20));

    // Its cached row opens its form already.
    check(rig.container.read(settingsPagesProvider).contains(entry)).isTrue();
    reading.complete();
    await rig.settle(opening);
    await hermes.dispose();
  });

  testWidgets("a catalog read again keeps an entry's form already drawn", (
    tester,
  ) async {
    final hermes = _Hermes(
      gatewayCatalog: [
        {'name': 'tide-tables', 'installed': false, 'requires': <String>[]},
      ],
    );
    final rig = await openCatalog(tester, hermes);
    final entry = _entryPage('tide-tables');
    final drawn = NativeSheetDetailConfig(id: entry, title: 'tide-tables');
    rig.container.read(settingsPagesProvider.notifier).register([drawn]);

    await rig.open(hermesMcpCatalogPageId);

    check(rig.container.read(settingsPagesProvider)[entry]).identicalTo(drawn);
    await hermes.dispose();
  });

  testWidgets('a test answered after another connection took over says '
      'nothing there', (tester) async {
    final hermes = _Hermes().._added('tide-notes');
    final (rig, active) = await onConnection(tester, hermes);
    final server = hermesMcpServerPageId('tide-notes');
    await rig.open(server);
    final gate = hermes.gates['mcp.servers.test'] = Completer<void>();
    final testing = rig.module.handleChange(
      hermesMcpRowId('test', 'tide-notes'),
      true,
      _l10n,
    );
    await tester.pump();

    rig.container.read(active.notifier).use('work');
    await rig.open(hermesMcpPageId);
    gate.complete();
    await rig.settle(testing);

    check(rig.page(hermesMcpPageId).announcement).isNull();
    await hermes.dispose();
  });

  testWidgets('an Add form drawn keeps its values as the list is drawn '
      'again', (tester) async {
    final hermes = _Hermes();
    final (rig, _) = await onConnection(tester, hermes);
    await rig.open(hermesMcpAddPageId);
    final drawn = buildHermesMcpAddPage(_l10n, name: 'tide-notes');
    rig.container.read(settingsPagesProvider.notifier).register([drawn]);

    await rig.open(hermesMcpPageId);

    check(rig.container.read(settingsPagesProvider)[hermesMcpAddPageId])
        .identicalTo(drawn);
    await hermes.dispose();
  });

  testWidgets("another connection's page shows none of the last one's "
      'servers', (tester) async {
    final hermes = _Hermes().._added('tide-notes');
    final active = NotifierProvider<_Active, String?>(_Active.new);
    final container = ProviderContainer(
      retry: (_, _) => null,
      overrides: [
        hermesApiServiceProvider.overrideWithValue(hermes.service),
        hermesActiveConnectionIdProvider.overrideWith(
          (ref) => ref.watch(active),
        ),
      ],
    );
    addTearDown(container.dispose);
    final rig = _Rig(tester, container);
    await rig.open(hermesMcpPageId);
    check(rig.titles(hermesMcpPageId)).contains('tide-notes');

    // Another connection in use, whose list cannot be read.
    container.read(active.notifier).use('work');
    hermes.failListOnceAdded = true;
    await rig.open(hermesMcpPageId);

    check(rig.titles(hermesMcpPageId)).not((it) => it.contains('tide-notes'));
    await hermes.dispose();
  });

  testWidgets('a server added by hand is sent with what was typed, and the '
      'key is not kept', (tester) async {
    final hermes = _Hermes();
    final container = ProviderContainer(
      retry: (_, _) => null,
      overrides: [hermesApiServiceProvider.overrideWithValue(hermes.service)],
    );
    addTearDown(container.dispose);
    final rig = _Rig(tester, container);
    await rig.open(hermesMcpPageId);
    await rig.open(hermesMcpAddPageId);

    await rig.change(hermesMcpRowId('add-name'), 'tide-notes');
    await rig.change(hermesMcpRowId('add-url'), 'https://tides.example/mcp');
    await rig.change(hermesMcpRowId('add-key'), 'synthetic-mcp-key');
    await rig.change(hermesMcpRowId('add'));

    final sent = hermes.calls('mcp.servers.add').single;
    check(sent['name']).equals('tide-notes');
    check(sent.toString())
      ..contains('https://tides.example/mcp')
      ..contains('synthetic-mcp-key');
    check(rig.titles(hermesMcpPageId)).contains('tide-notes');

    // Opened again, the form starts empty.
    await rig.open(hermesMcpAddPageId);
    await rig.change(hermesMcpRowId('add-name'), 'tide-more');
    await rig.change(hermesMcpRowId('add'));
    final calls = hermes.calls('mcp.servers.add');
    check(calls).length.equals(2);
    check(calls.last['name']).equals('tide-more');
    check(calls.last.toString()).not((it) => it.contains('synthetic-mcp-key'));
    await hermes.dispose();
  });

  testWidgets(
    'a server turned off shows so at once, and as Hermes has it where '
    'it refuses',
    (tester) async {
      final hermes = _Hermes()
        .._added('tides')
        .._added('seeds');
      final container = _container(hermes);
      addTearDown(container.dispose);
      final rig = _Rig(tester, container);
      await rig.open(hermesMcpPageId);
      final page = hermesMcpServerPageId('tides');
      await rig.open(page);
      final id = hermesMcpRowId('enabled', 'tides');
      (Object?, String?, bool) row() {
        final row = rig.rows(page).singleWhere((row) => row.id == id);
        return (row.value, row.subtitle, row.disabled);
      }

      String? notice() => rig.page(page).announcement;
      final (on, off) = (
        (true, _l10n.enabledLabel, false),
        (false, _l10n.disabledLabel, false),
      );
      check(row()).equals(on);

      final held = hermes.switchGate = Completer<void>();
      // Settings hands over one change after the other.
      for (final (name, on) in [
        ('tides', false),
        ('tides', true),
        ('tides', false),
        ('seeds', false),
      ]) {
        await rig.change(hermesMcpRowId('enabled', name), on);
      }
      check(row()).equals(off);
      // The other one does not wait for it.
      check(hermes.switched).deepEquals([('tides', false), ('seeds', false)]);
      held.complete();
      await rig.frames();
      check(row()).equals(off);
      check(hermes.switched).length.equals(2);
      check(notice()).isNull();

      hermes.refuseSwitch = true;
      await rig.change(id, true);
      await rig.frames();
      check(row()).equals(off);
      check(notice()).equals(_l10n.hermesMcpActionFailed);
      await hermes.dispose();
    },
  );

  testWidgets('a server turned off that open chats could not be told of stays '
      'off, and the page says so', (tester) async {
    final hermes = _Hermes().._added('tides');
    final container = _container(hermes);
    addTearDown(container.dispose);
    final rig = _Rig(tester, container);
    await rig.open(hermesMcpPageId);
    final page = hermesMcpServerPageId('tides');
    await rig.open(page);
    await rig.settle(
      hermes.service.openBotChat(
        const HermesBot(
          name: 'researcher',
          title: 'Research',
          chatSessionId: 'stored-bot',
        ),
      ),
    );
    hermes.failOnce.add('reload.mcp');
    final id = hermesMcpRowId('enabled', 'tides');
    await rig.change(id, false);
    await rig.frames();

    check(hermes.calls('reload.mcp')).length.equals(1);
    check(rig.rows(page).singleWhere((row) => row.id == id).value)
        .equals(false);
    check(rig.page(page).announcement).equals(_l10n.hermesMcpNotReloaded);

    await rig.change(id, true);
    await rig.frames();
    check(rig.page(page).announcement).isNull();

    // Hermes removed it, though the open chats could not be told.
    hermes.failOnce.add('reload.mcp');
    final gate = hermes.gates['mcp.servers.remove'] = Completer<void>();
    await rig.change(hermesMcpRowId('remove', 'tides'), true);
    // Pressed once more meanwhile, it is the same removal.
    final again = container
        .read(hermesSwitchesProvider)
        .removeMcpServer(hermes.service, 'tides', shows: () {});
    gate.complete();
    await rig.frames();
    check(hermes.calls('mcp.servers.remove')).length.equals(1);
    check(rig.titles(hermesMcpPageId))
      ..not((it) => it.contains('tides'))
      ..contains(_l10n.hermesMcpNotReloaded);
    check(await again).isFalse();
    await hermes.dispose();
  });

  testWidgets('a toolset switched whose list then cannot be read shows the '
      'switch made, with no failure', (tester) async {
    final hermes = _Hermes();
    var reads = 0;
    final container = ProviderContainer(
      retry: (_, _) => null,
      overrides: [
        hermesConfigProvider.overrideWith(_DesktopHome.new),
        hermesApiServiceProvider.overrideWithValue(hermes.service),
        hermesToolsetsProvider.overrideWith((ref) async {
          if (reads++ > 0) throw StateError('offline');
          return const [
            HermesToolset(name: 'search', label: 'Search', enabled: false),
          ];
        }),
        hermesInstalledSkillsProvider.overrideWith((ref) async => const []),
        hermesServerStatusProvider.overrideWith((ref) async => const {}),
        hermesConnectionsProvider.overrideWithValue(const [
          HermesConnectionProfile(
            id: _homeConnection,
            name: 'Home agent',
            baseUrl: 'https://hermes.example',
            mode: HermesBackendMode.desktopGateway,
            documentTrustPrincipalId: 'aaaaaaaa-0000-4000-8000-000000000000',
          ),
        ]),
      ],
    );
    addTearDown(container.dispose);
    final rig = _Rig(tester, container);
    final settings = container
        .read(settingsPageModulesProvider)
        .whereType<HermesSettingsPages>()
        .single;
    Future<void> open(String id) async {
      container.read(settingsPagesProvider.notifier).register([
        NativeSheetDetailConfig(id: id, title: ''),
      ]);
      await rig.settle(settings.hydrate(id, _l10n));
    }

    final key = Uri.encodeComponent(_homeConnection);
    await open(hermesConnectionPageId(_homeConnection));
    final server = '$hermesConnectionServerPagePrefix$key';
    await open(server);
    final toolset = hermesConnectionRowId('toolset', key, 'search');
    NativeSheetItemConfig? row() =>
        rig.rows(server).where((item) => item.id == toolset).firstOrNull;
    check(row()?.value).equals(false);

    // It shows at once, and a press more is not lost.
    final held = hermes.gates['tools.configure'] = Completer<void>();
    for (final on in [true, false, true]) {
      await rig.settle(settings.handleChange(toolset, on, _l10n));
    }
    check(row()?.value).equals(true);
    check(row()?.disabled).equals(false);
    held.complete();
    await rig.frames();

    check(hermes.calls('tools.configure')).length.equals(1);
    check(row()?.value).equals(true);
    check(rig.page(server).announcement)
        .not((it) => it.equals(_l10n.hermesToolsetUpdateFailed));
    check(rig.titles(server))
        .not((it) => it.contains(_l10n.hermesToolsetUpdateFailed));

    hermes.failOnce.add('tools.configure');
    await rig.settle(settings.handleChange(toolset, false, _l10n));
    await rig.frames();
    check(row()?.value).equals(true);
    check(rig.page(server).announcement)
        .equals(_l10n.hermesToolsetUpdateFailed);
    await hermes.dispose();
  });

  testWidgets('a key saved as its page is left sends nothing', (tester) async {
    final hermes = _Hermes();
    final container = ProviderContainer(
      retry: (_, _) => null,
      overrides: [hermesApiServiceProvider.overrideWithValue(hermes.service)],
    );
    addTearDown(container.dispose);
    final rig = _Rig(tester, container);
    await rig.open(hermesMcpPageId);
    final keyPage = '$hermesMcpKeyPagePrefix${Uri.encodeComponent('tides')}';
    await rig.open(keyPage);
    await rig.change(hermesMcpRowId('key', 'tides'), 'synthetic-mcp-key');

    final saving = rig.module.handleChange(
      hermesMcpRowId('key-save', 'tides'),
      true,
      _l10n,
    );
    // Left while Save draws it busy: its key goes with it.
    rig.module.pageLeft(keyPage);
    await rig.settle(saving);

    check(hermes.calls('mcp.servers.set_api_key')).isEmpty();
    await hermes.dispose();
  });

  testWidgets('a catalog entry left is not installed by a late Add', (
    tester,
  ) async {
    final hermes = _Hermes(
      gatewayCatalog: [
        {'name': 'tide-notes', 'installed': false, 'requires': <String>[]},
      ],
    );
    final rig = await openCatalog(tester, hermes);
    await rig.open(_entryPage('tide-notes'));
    rig.module.pageLeft(_entryPage('tide-notes'));

    await rig.change(hermesMcpRowId('catalog-add', 'tide-notes'));

    check(hermes.calls('mcp.servers.add')).isEmpty();
    check(hermes.installs).isEmpty();
    await hermes.dispose();
  });

  testWidgets('an addition refused keeps no key for the next try', (
    tester,
  ) async {
    final hermes = _Hermes()..failOnce.add('mcp.servers.add');
    final container = ProviderContainer(
      retry: (_, _) => null,
      overrides: [hermesApiServiceProvider.overrideWithValue(hermes.service)],
    );
    addTearDown(container.dispose);
    final rig = _Rig(tester, container);
    await rig.open(hermesMcpPageId);
    await rig.open(hermesMcpAddPageId);
    await rig.change(hermesMcpRowId('add-name'), 'tide-notes');
    await rig.change(hermesMcpRowId('add-url'), 'https://tides.example/mcp');
    await rig.change(hermesMcpRowId('add-key'), 'synthetic-mcp-key');

    await rig.change(hermesMcpRowId('add'));
    check(rig.titles(hermesMcpAddPageId)).contains(_l10n.hermesMcpActionFailed);
    // Drawn again, as in another language, the form is as it was.
    await rig.open(hermesMcpAddPageId);
    check(rig.titles(hermesMcpAddPageId)).contains(_l10n.hermesMcpActionFailed);
    // Tried again as it stands: the key, refused once, is not sent again.
    await rig.change(hermesMcpRowId('add'));

    final calls = hermes.calls('mcp.servers.add');
    check(calls).length.equals(2);
    check(calls.first.toString()).contains('synthetic-mcp-key');
    check(calls.last.toString()).not((it) => it.contains('synthetic-mcp-key'));
    await hermes.dispose();
  });

  testWidgets('a key typed for one connection is not sent to another', (
    tester,
  ) async {
    final hermes = _Hermes();
    final active = NotifierProvider<_Active, String?>(_Active.new);
    final container = ProviderContainer(
      retry: (_, _) => null,
      overrides: [
        hermesApiServiceProvider.overrideWithValue(hermes.service),
        hermesActiveConnectionIdProvider.overrideWith(
          (ref) => ref.watch(active),
        ),
      ],
    );
    addTearDown(container.dispose);
    container.listen(hermesActiveConnectionIdProvider, (_, _) {});
    final rig = _Rig(tester, container);
    await rig.open(hermesMcpPageId);
    await rig.open(hermesMcpAddPageId);
    await rig.change(hermesMcpRowId('add-name'), 'tide-notes');
    await rig.change(hermesMcpRowId('add-key'), 'synthetic-mcp-key');

    // A notification puts another connection in use before Add.
    container.read(active.notifier).use('work');
    await rig.change(hermesMcpRowId('add'));

    check(hermes.calls('mcp.servers.add')).isEmpty();
    // The secret is in no page that outlives the form.
    final add = container.read(settingsPagesProvider)[hermesMcpAddPageId]!;
    check([
      for (final item in [
        ...add.items,
        for (final section in add.sections) ...section.items,
      ])
        item.value,
    ]).not((it) => it.contains('synthetic-mcp-key'));
    await hermes.dispose();
  });
}

/// The Hermes connection in use, switched by a test.
/// The client in use, rebuilt by a test as a token refresh does.
final class _Client extends Notifier<HermesDesktopApiService?> {
  _Client(this.first);

  final HermesDesktopApiService first;

  @override
  HermesDesktopApiService? build() => first;

  void use(HermesDesktopApiService service) => state = service;
}

final class _Active extends Notifier<String?> {
  @override
  String? build() => 'home';

  void use(String id) => state = id;
}
