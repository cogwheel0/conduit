import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart'
    show currentUserProvider2;
import 'package:conduit_core/features/visualizations/visualization_frame.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/src/visualization_pages.dart';
import 'package:dio/dio.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

final _active = NotifierProvider<_Active, ApiService?>(_Active.new);

final class _Active extends Notifier<ApiService?> {
  @override
  ApiService? build() => null;

  void set(ApiService? api) => state = api;
}

/// A sign-in of the account's, another once it is renewed.
final _session = NotifierProvider<_Session, Object>(_Session.new);

final class _Session extends Notifier<Object> {
  @override
  Object build() => Object();

  void renew() => state = Object();
}

/// Answers with a script naming its address, once [held] lets it, or not at
/// all.
final class _Server implements HttpClientAdapter {
  final asked = <String>[];
  bool away = false;
  Future<void>? held;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    asked.add('${options.uri}');
    await held;
    if (away) throw const SocketException('Network is unreachable');
    return ResponseBody.fromString('/* ${options.uri} */', 200);
  }

  @override
  void close({bool force = false}) {}
}

void main() {
  late _Server server;
  late ProviderContainer container;
  late VisualizationPages pages;
  late Future<void> Function(String? id, {String? at}) use;
  late Future<String> rule;

  setUp(() {
    server = _Server();
    container = ProviderContainer(
      overrides: [
        apiServiceProvider.overrideWith((ref) => ref.watch(_active)),
        activeServerProvider.overrideWith(
          (ref) async => ref.watch(_active)?.serverConfig,
        ),
        currentUserProvider2.overrideWith((ref) {
          final id = ref.watch(_active)?.serverConfig.id;
          return id == null
              ? null
              : User(id: 'ava-$id', username: 'ava', email: '', role: 'user');
        }),
        openWebUiAuthSessionEpochProvider.overrideWith(
          (ref) => ref.watch(_session),
        ),
      ],
    );
    addTearDown(container.dispose);
    rule = Future.value('');
    pages = VisualizationPages(container, () => rule);
    use = (id, {at}) async {
      ApiService? api;
      if (id != null) {
        final workers = WorkerManager();
        addTearDown(workers.dispose);
        api = ApiService(
          serverConfig: ServerConfig(
            id: id,
            name: id,
            url: 'https://${at ?? id}.example',
          ),
          workerManager: workers,
          authToken: 'made-up',
        )..dio.httpClientAdapter = server;
        addTearDown(api.dispose);
      }
      container.read(_active.notifier).set(api);
      await container.read(activeServerProvider.future);
    };
  });

  const query = VisualizationPageQuery(title: 'Tides');
  const chart = VisualizationLibraryQuery(library: 'chartjs');
  final unavailable = throwsA(
    isA<RpcError>().having((e) => e.args, 'args', {
      'reason': 'librariesUnavailable',
    }),
  );

  test('a page is the core\'s, held to no host, under the names the Mac\'s web '
      'view has', () async {
    await use('harbour');
    final page = await pages.page(query);
    Map<String, dynamic> fixture(String name) => jsonDecode(
      File('../conduit_core/test/fixtures/$name').readAsStringSync(),
    ) as Map<String, dynamic>;
    final names = fixture('mcp_apps/desktop_page.json');
    expect(
      page.html,
      visualizationHostPage(
        title: 'Tides',
        bridge: names['bridge'] as String,
        deliverName: names['deliverName'] as String,
      ),
    );
    expect(page.frameScripts, names['frameScripts']);
    final held = (fixture('web_embed/host_rules.json')['cases'] as List).first;
    expect(jsonDecode(page.contentRules), (held as Map)['rules']);
  });

  test(
    "a page is under the rule of the server's admin, once it is known",
    () async {
      await use('harbour');
      final known = Completer<String>();
      rule = known.future;
      var made = false;
      final page = pages.page(query)..then((_) => made = true).ignore();
      await pumpEventQueue();
      expect(made, isFalse);
      known.complete("img-src 'none'");
      expect((await page).html, contains('img-src &amp;#39;none&amp;#39;'));
    },
  );

  test('a page is given also when the sign-in is renewed meanwhile', () async {
    await use('harbour');
    final (known, answer) = (Completer<String>(), Completer<void>());
    rule = known.future;
    server.held = answer.future;
    final page = pages.page(query);
    final library = pages.library(chart);
    await pumpEventQueue();
    expect(server.asked, [endsWith('/chart.umd.min.js')]);
    container.read(_session.notifier).renew();
    known.complete('');
    await pumpEventQueue();
    expect(server.asked.skip(1), [endsWith('/purify.min.js')]);
    container.read(_session.notifier).renew();
    answer.complete();
    expect((await page).purifier, contains('harbour.example'));
    expect((await library).source, contains('harbour.example'));
  });

  test("the last account's rule makes no page for the next", () async {
    await use('harbour');
    final known = Completer<String>();
    rule = known.future;
    final refused = expectLater(
      pages.page(query),
      throwsA(
        isA<RpcError>().having(
          (e) => e.code,
          'code',
          ConduitErrorCodes.sessionExpired,
        ),
      ),
    );
    await pumpEventQueue();
    await use('pier');
    known.complete('');
    await refused;
    expect(server.asked, isEmpty);
  });

  test(
    'the scripts are read once for an account, and anew for another',
    () async {
      await use('harbour');
      await pages.page(query);
      final page = await pages.page(query);
      final library = await pages.library(chart);
      expect(await pages.library(chart), library);
      expect(server.asked, [
        'https://harbour.example/visualizations/purify.min.js',
        'https://harbour.example/visualizations/chart.umd.min.js',
      ]);

      await use('harbour-second', at: 'harbour');
      await pages.page(query);
      await pages.library(chart);
      expect(server.asked.skip(2), server.asked.take(2));

      await use('pier');
      final next = await pages.page(query);
      expect(next.purifier, isNot(page.purifier));
      expect(server.asked.last, startsWith('https://pier.example/'));

      await use(null);
      await expectLater(pages.page(query), unavailable);
    },
  );

  test('a server that gives none is said, and asked again', () async {
    await use('harbour');
    server.away = true;
    await expectLater(pages.page(query), unavailable);
    await expectLater(pages.library(chart), unavailable);
    server.away = false;
    expect((await pages.page(query)).purifier, isNotEmpty);
  });

  test(
    'a script read for the last account is not handed to the next',
    () async {
      await use('harbour');
      final answer = Completer<void>();
      server.held = answer.future;
      final page = pages.page(query);
      final refused = expectLater(
        page,
        throwsA(
          isA<RpcError>().having(
            (e) => e.code,
            'code',
            ConduitErrorCodes.sessionExpired,
          ),
        ),
      );
      await pumpEventQueue();
      expect(server.asked, [endsWith('/purify.min.js')]);
      await use('pier');
      answer.complete();
      await refused;
    },
  );

  test('no other script is given', () async {
    await use('harbour');
    for (final name in ['purifier', '../app.js', '']) {
      await expectLater(
        pages.library(VisualizationLibraryQuery(library: name)),
        throwsA(
          isA<RpcError>().having(
            (e) => e.code,
            'code',
            ConduitErrorCodes.invalidParams,
          ),
        ),
      );
    }
    expect(server.asked, isEmpty);
  });
}
