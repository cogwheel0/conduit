/// Changing how a LibreChat server is reached: checked the way it will be
/// reached once saved, for every account on it, a reply asked about first.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show libreChatRepliesRunProvider, stopLibreChatRunsOnProvider;
import 'package:conduit_core/features/direct_connections/models/direct_connection_profile.dart';
import 'package:conduit_core/features/direct_connections/providers/direct_connection_providers.dart';
import 'package:conduit_core/features/hermes/models/hermes_connection_profile.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/librechat/models/librechat_account.dart';
import 'package:conduit_core/features/librechat/models/librechat_cookies.dart';
import 'package:conduit_core/features/librechat/models/librechat_server.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart';
import 'package:conduit_core/features/librechat/providers/librechat_server_routing.dart';
import 'package:conduit_core/features/librechat/services/librechat_auth_service.dart';
import 'package:conduit_core/features/librechat/services/librechat_probe.dart';
import 'package:conduit_core/features/librechat/services/librechat_registry_store.dart';
import 'package:conduit_core/features/tailscale/models/tailscale_models.dart';
import 'package:conduit_core/features/tailscale/providers/tailscale_overrides_sync.dart';
import 'package:conduit_core/features/tailscale/services/saved_servers_always_marker.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_router.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/ports/secure_key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/testing.dart' show FakeLibreChatServer;
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

const _reef = 'http://reef.internal.lan:3080';
final _asked = Uri.parse('$_reef/api/convos');

final class _Direct extends DirectConnectionProfilesController {
  @override
  Future<List<DirectConnectionProfile>> build() async => const [];
}

/// Every connection the app opens: noted, and answered by [server] whatever
/// host it names.
final class _Dials extends HttpOverrides {
  _Dials(this.server);
  final HttpServer server;
  final List<String> dialed = [];

  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      super.createHttpClient(context)
        ..connectionFactory = (uri, proxyHost, proxyPort) {
          dialed.add('${uri.host}:${uri.port}');
          return Socket.startConnect(server.address, server.port);
        };
}

/// Secure storage whose reads wait while [hold] is set.
final class _HeldStore extends InMemorySecureKeyValueStore {
  Future<void>? hold;
  void Function()? onHeld;

  @override
  Future<String?> read({required String key}) async {
    if (hold case final hold?) {
      onHeld?.call();
      await hold;
    }
    return super.read(key: key);
  }
}

LibreChatAccount _account(
  String id, {
  String url = _reef,
  ServerTailscaleRouting routing = ServerTailscaleRouting.always,
}) => LibreChatAccount(
  id: '${LibreChatAccount.idPrefix}$id',
  userId: id,
  server: LibreChatServer(
    baseUrl: url,
    customHeaders: const {'X-Gate': 'open'},
    tailscaleRouting: routing,
  ),
);

void main() {
  late _Dials dials;
  late Object answer;
  late int status;
  late List<String> requests;

  /// Done once a change has asked, before it waits to write, about replies.
  late Completer<void> saveQueued;
  final wren = _account('wren').id;

  setUp(() async {
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    SavedServersAlwaysMarker.debugReset();
    status = 200;
    requests = [];
    saveQueued = Completer<void>();
    answer = FakeLibreChatServer().startupConfig;
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((request) {
      requests.add(request.uri.path);
      request.response
        ..statusCode = status
        ..headers.contentType = ContentType.json
        ..write(jsonEncode(answer))
        ..close();
    });
    dials = _Dials(server);
    TailscaleRouter.instance.updateState(
      config: const TailscaleConfig(),
      status: const TailscaleStatus(),
    );
    addTearDown(TailscaleRouter.instance.reset);
    addTearDown(PreferencesStore.debugReset);
  });

  /// The app with [accounts] saved, while Tailscale is off.
  Future<ProviderContainer> run(
    List<LibreChatAccount> accounts, {
    List<HermesConnectionProfile> hermes = const [],
    bool Function()? isReplying,
    String? replyingOn,
    void Function(Iterable<String> accountIds)? onStop,
    InMemorySecureKeyValueStore? secure,
    List<Map<String, Object?>> unreadable = const [],
  }) async {
    secure ??= InMemorySecureKeyValueStore();
    final store = LibreChatRegistryStore(secure);
    await store.update((_) => LibreChatRegistry(accounts: accounts));
    if (unreadable.isNotEmpty) {
      const key = LibreChatRegistryStore.key;
      final document = jsonDecode((await secure.read(key: key))!) as Map;
      (document['accounts'] as List).addAll(unreadable);
      await secure.write(key: key, value: jsonEncode(document));
    }
    final container = ProviderContainer(
      overrides: [
        libreChatRegistryStoreProvider.overrideWithValue(store),
        serverConfigsProvider.overrideWith((ref) async => const []),
        openWebUiSavedAddressesProvider.overrideWith((ref) async => const []),
        directConnectionProfilesProvider.overrideWith(_Direct.new),
        hermesConnectionsProvider.overrideWithValue(hermes),
        libreChatRepliesRunProvider.overrideWithValue((ids) {
          if (!saveQueued.isCompleted) saveQueued.complete();
          return (isReplying?.call() ?? replyingOn != null) &&
              ids.contains(replyingOn ?? wren);
        }),
        stopLibreChatRunsOnProvider.overrideWithValue((ids) => onStop?.call(ids)),
      ],
    );
    addTearDown(container.dispose);
    container.listen(tailscaleServerOverridesSyncProvider, (_, _) {});
    await container.read(libreChatRegistryProvider.future);
    await container.read(openWebUiSavedAddressesProvider.future);
    await container.read(directConnectionProfilesProvider.future);
    container.read(tailscaleServerOverridesSyncProvider);
    return container;
  }

  Future<LibreChatRoutingOutcome> save(
    ProviderContainer container,
    ServerTailscaleRouting routing, {
    bool stopReplies = false,
    bool Function()? stillWanted,
  }) => HttpOverrides.runWithHttpOverrides(
    () => saveLibreChatRouting(
      container,
      accountId: wren,
      routing: routing,
      stopReplies: stopReplies,
      stillWanted: stillWanted,
    ),
    TailscaleHttpOverrides(previous: dials),
  );

  List<ServerTailscaleRouting> routings(ProviderContainer container) => [
    for (final account
        in container.read(libreChatRegistryProvider).requireValue.accounts)
      account.server.tailscaleRouting,
  ];

  TailscaleRouteDecision route(ProviderContainer container) {
    container.read(tailscaleServerOverridesSyncProvider);
    return TailscaleRouter.instance.decide(_asked);
  }

  for (final routing in [
    ServerTailscaleRouting.auto,
    ServerTailscaleRouting.never,
  ]) {
    test('Always to ${routing.name} is saved with Tailscale off, for every '
        'account on the server and no other', () async {
      final container = await run([
        _account('wren'),
        _account('finch'),
        _account('tern', url: 'http://tide.internal.lan'),
      ]);
      check(route(container)).isA<TailscaleRefusedRoute>();

      check(await save(container, routing))
          .equals(LibreChatRoutingOutcome.saved);

      check(dials.dialed.toSet()).deepEquals({'reef.internal.lan:3080'});
      check(routings(container))
          .deepEquals([routing, routing, ServerTailscaleRouting.always]);
      check(route(container)).isA<TailscaleDirectRoute>();
      // Nothing else about how it is reached changes.
      final server = container
          .read(libreChatRegistryProvider)
          .requireValue
          .accounts
          .first
          .server;
      check(server.customHeaders).deepEquals({'X-Gate': 'open'});
    });
  }

  test('Always cannot be saved while Tailscale is off, and nothing is '
      'dialled', () async {
    final container = await run([
      _account('wren', routing: ServerTailscaleRouting.auto),
    ]);

    await check(save(container, ServerTailscaleRouting.always))
        .throws<TailscaleRouteRefused>(
          (it) => it.has((e) => e.always, 'always').isTrue(),
        );

    check(dials.dialed).isEmpty();
    check(routings(container)).deepEquals([ServerTailscaleRouting.auto]);
  });

  test('Automatic is refused, with nothing dialled, while another connection '
      'keeps the address at Always', () async {
    final container = await run(
      [_account('wren')],
      hermes: [
        HermesConnectionProfile(
          id: 'shed',
          name: 'Shed',
          documentTrustPrincipalId: 'shed',
          baseUrl: _reef,
          tailscaleRouting: ServerTailscaleRouting.always,
        ),
      ],
    );

    await check(save(container, ServerTailscaleRouting.auto))
        .throws<TailscaleRouteRefused>();

    check(dials.dialed).isEmpty();
    check(routings(container)).deepEquals([ServerTailscaleRouting.always]);
  });

  test(
    'a server that does not answer as LibreChat keeps its setting',
    () async {
      final container = await run([_account('wren')]);

      status = 503;
      check(await save(container, ServerTailscaleRouting.auto))
          .equals(LibreChatRoutingOutcome.unreachable);
      status = 200;
      answer = {'name': 'Something else'};
      check(await save(container, ServerTailscaleRouting.auto))
          .equals(LibreChatRoutingOutcome.notLibreChat);

      check(routings(container)).deepEquals([ServerTailscaleRouting.always]);
      check(route(container)).isA<TailscaleRefusedRoute>();
    },
  );

  test('a sign-in asks a saved server as it is saved at each step', () async {
    final container = await run([
      _account('wren', routing: ServerTailscaleRouting.never),
    ]);
    LibreChatServer server() => container
        .read(libreChatRegistryProvider)
        .requireValue
        .asSaved(const LibreChatServer(baseUrl: _reef));
    Future<LibreChatProbeResult> asks() => HttpOverrides.runWithHttpOverrides(
      () => probeLibreChatServer(server()),
      TailscaleHttpOverrides(previous: dials),
    );
    check(await asks()).isA<LibreChatProbeFound>();
    dials.dialed.clear();

    await container
        .read(libreChatRegistryProvider.notifier)
        .setRouting(_reef, ServerTailscaleRouting.always);
    container.read(tailscaleServerOverridesSyncProvider);

    check(await asks()).isA<LibreChatProbeUnreachable>();
    check(dials.dialed).isEmpty();
  });

  /// What each step of a sign-in to [server] failed with, null when the
  /// server took it.
  Future<List<Object?>> steps(LibreChatServer server) =>
        HttpOverrides.runWithHttpOverrides(() async {
          final auth = LibreChatAuthService(server);
          addTearDown(auth.close);
          Future<Object?> failure(Future<Object?> step) =>
              step.then<Object?>((_) => null, onError: (Object e) => e);
          return [
            switch (await probeLibreChatServer(server)) {
              LibreChatProbeUnreachable(:final error) => error,
              _ => null,
            },
            await failure(auth.signIn(email: 'wren@reef', password: 'pw')),
            await failure(
              auth.verifyTwoFactor(tempToken: 'token', code: '246810'),
            ),
            await failure(
              auth.sessionFromCookies(
                const LibreChatCookies().apply(
                  ['refreshToken=r1'],
                  now: DateTime.utc(2026),
                ),
              ),
            ),
          ];
        }, TailscaleHttpOverrides(previous: dials));
  // Each but the first after the question whether it may go to http.
  const allSteps = [
    '/api/config',
    '/api/auth/login',
    '/api/auth/login',
    '/api/auth/2fa/verify-temp',
    '/api/auth/2fa/verify-temp',
    '/api/auth/refresh',
    '/api/auth/refresh',
  ];

  test('a sign-in to a saved Direct only server goes direct beside one on its '
      'origin set to Always', () async {
    final container = await run([
      _account('wren', url: '$_reef/a', routing: ServerTailscaleRouting.never),
      _account('finch', url: '$_reef/b'),
    ]);
    final registry = container.read(libreChatRegistryProvider).requireValue;

    await steps(registry.asSaved(const LibreChatServer(baseUrl: '$_reef/b')));
    check(requests).isEmpty();
    await steps(registry.asSaved(const LibreChatServer(baseUrl: '$_reef/a')));
    check(requests).deepEquals([for (final step in allSteps) '/a$step']);
  });

  test('a server not saved yet is asked by the routing picked for it at every '
      'step of the sign-in', () async {
    final container = await run([]);
    final registry = container.read(libreChatRegistryProvider).requireValue;
    LibreChatServer picked(
      String url, [
      ServerTailscaleRouting routing = ServerTailscaleRouting.auto,
    ]) => registry.asSaved(
      LibreChatServer(baseUrl: url, tailscaleRouting: routing),
    );

    // Always, with Tailscale off: refused, and nothing leaves.
    final always = picked(_reef, ServerTailscaleRouting.always);
    for (final error in await steps(always)) {
      check(alwaysRefusalIn(error!)).isNotNull();
    }
    check(dials.dialed).isEmpty();

    // Direct only, at a tailnet name Automatic would keep for Tailscale.
    TailscaleRouter.instance.updateState(
      config: const TailscaleConfig(enabled: true),
      status: const TailscaleStatus(
        state: TailscaleConnectionState.needsLogin,
      ),
    );
    const tailnet = 'http://reef.tide.ts.net:3080';
    await steps(picked(tailnet));
    check(dials.dialed).isEmpty();
    await steps(picked(tailnet, ServerTailscaleRouting.never));
    check(dials.dialed.toSet()).deepEquals({'reef.tide.ts.net:3080'});
    check(requests).deepEquals(allSteps);
  });

  test('a sign-in never changes a saved server, whatever was picked, until its '
      'last account is gone', () async {
    final container = await run([_account('wren')]);
    final accounts = container.read(libreChatRegistryProvider.notifier);
    LibreChatServer asked() => container
        .read(libreChatRegistryProvider)
        .requireValue
        .asSaved(
          const LibreChatServer(
            baseUrl: _reef,
            tailscaleRouting: ServerTailscaleRouting.never,
          ),
        );
    Future<void> signIn(String id) => accounts.save(
      _account(id).copyWith(server: asked()),
    );

    check(asked().tailscaleRouting).equals(ServerTailscaleRouting.always);
    check(asked().customHeaders).deepEquals({'X-Gate': 'open'});
    await signIn('finch');
    check(routings(container)).deepEquals([
      ServerTailscaleRouting.always,
      ServerTailscaleRouting.always,
    ]);
    check(route(container)).isA<TailscaleRefusedRoute>();

    await accounts.remove(wren);
    await accounts.remove(_account('finch').id);
    await signIn('wren');
    check(routings(container)).deepEquals([ServerTailscaleRouting.never]);
  });

  test('Always to Automatic is checked as Automatic beside an account that '
      'cannot be read', () async {
    final container = await run(
      [_account('wren')],
      unreadable: [
        {'id': 'librechat:tern'},
      ],
    );
    check(route(container)).isA<TailscaleRefusedRoute>();

    check(await save(container, ServerTailscaleRouting.auto))
        .equals(LibreChatRoutingOutcome.saved);
    check(route(container)).isA<TailscaleDirectRoute>();
  });

  test('a change keeps the accounts it could not read as they are stored, '
      'and one on the server follows it', () async {
    const tide = 'http://tide.internal.lan';
    Map<String, Object?> unread(String id, String url, String routing) => {
      'id': 'librechat:$id',
      'server': {'baseUrl': url, 'tailscaleRouting': routing},
      'fromAnotherVersion': true,
    };
    final secure = InMemorySecureKeyValueStore();
    final container = await run(
      [_account('wren')],
      secure: secure,
      unreadable: [
        unread('finch', _reef, 'always'),
        unread('tern', tide, 'always'),
      ],
    );

    check(await save(container, ServerTailscaleRouting.auto))
        .equals(LibreChatRoutingOutcome.saved);

    final raw = await secure.read(key: LibreChatRegistryStore.key);
    check((jsonDecode(raw!) as Map)['accounts'] as List).deepEquals([
      _account('wren', routing: ServerTailscaleRouting.auto).toJson(),
      unread('finch', _reef, 'auto'),
      unread('tern', tide, 'always'),
    ]);
    check(route(container)).isA<TailscaleDirectRoute>();
    check(TailscaleRouter.instance.decide(Uri.parse(tide)))
        .isA<TailscaleRefusedRoute>();
  });

  test('asking for what the accounts that can be read have already still '
      'frees a server that one it could not read holds at Always', () async {
    final container = await run(
      [_account('wren', routing: ServerTailscaleRouting.auto)],
      unreadable: [
        {
          'id': 'librechat:finch',
          'server': {'baseUrl': _reef, 'tailscaleRouting': 'always'},
        },
      ],
    );
    check(route(container)).isA<TailscaleRefusedRoute>();

    check(await save(container, ServerTailscaleRouting.auto))
        .equals(LibreChatRoutingOutcome.saved);

    check(route(container)).isA<TailscaleDirectRoute>();
  });

  const tailnet = 'http://reef.tide.ts.net:3080';
  for (final (name, at, from, to, sibling, always, asks) in const [
    ('to Always', _reef, 'auto', 'always', 'auto', false, true),
    ('to Always, both on Tailscale already', tailnet, 'auto', 'always', 'auto',
      false, false),
    ('to Automatic beside one set to Always', _reef, 'never', 'auto', 'never',
      true, true),
    ('to Automatic beside one set to Always, of one that is on Tailscale',
      _reef, 'never', 'auto', 'auto', true, false),
    ('to Direct only', _reef, 'auto', 'never', 'auto', false, false),
  ]) {
    test('changing one server $name ${asks ? 'asks about' : 'leaves alone'} '
        'a reply of another at its host and port', () async {
      const set = ServerTailscaleRouting.fromStorage;
      final finch = _account('finch', url: '$at/b', routing: set(sibling));
      final stopped = <Set<String>>[];
      final container = await run(
        [
          _account('wren', url: '$at/a', routing: set(from)),
          finch,
          if (always) _account('tern', url: '$at/c'),
        ],
        replyingOn: finch.id,
        onStop: (ids) => stopped.add(ids.toSet()),
      );
      TailscaleRouter.instance.updateState(
        config: const TailscaleConfig(enabled: true),
        status: TailscaleStatus(
          state: TailscaleConnectionState.connected,
          proxyPort: dials.server.port,
          proxyUsername: 'user',
          proxyPassword: 'secret',
          proxyTailnetUsername: 'tailnet',
        ),
      );
      container.read(tailscaleServerOverridesSyncProvider);
      // The connection its reply arrives over, kept open.
      final client = TailscaleHttpOverrides().createHttpClient(null)
        ..connectionFactory = (uri, proxyHost, proxyPort) =>
            Socket.startConnect(dials.server.address, dials.server.port);
      addTearDown(() => client.close(force: true));
      applyTailscaleProxyToHttpClient(client, explicitOverride: set(sibling));
      final reply = await client.getUrl(Uri.parse('$at/b/api/reply'));
      await (await reply.close()).drain<void>();

      check(await save(container, set(to))).equals(
        asks
            ? LibreChatRoutingOutcome.replyRunning
            : LibreChatRoutingOutcome.saved,
      );
      if (!asks) return;
      check(await save(container, set(to), stopReplies: true))
          .equals(LibreChatRoutingOutcome.saved);
      check(stopped.expand((it) => it).toSet()).deepEquals({wren, finch.id});
    });
  }

  for (final (name, begins, stopReplies, outcome) in [
    ('the editor is left', false, false, LibreChatRoutingOutcome.left),
    ('the editor is left', false, true, LibreChatRoutingOutcome.left),
    ('a reply begins', true, false, LibreChatRoutingOutcome.replyRunning),
    ('a reply begins', true, true, LibreChatRoutingOutcome.saved),
  ]) {
    test('${outcome.name} when $name while the change waits to be written'
        '${stopReplies ? ', stopping replies agreed' : ''}', () async {
      final secure = _HeldStore();
      var open = true;
      var replying = false;
      final stopped = <Set<String>>[];
      final container = await run(
        [_account('wren')],
        secure: secure,
        isReplying: () => replying,
        onStop: (ids) => stopped.add(ids.toSet()),
      );
      final release = Completer<void>();
      final held = Completer<void>();
      secure
        ..hold = release.future
        ..onHeld = () {
          if (!held.isCompleted) held.complete();
        };

      final saving = save(
        container,
        ServerTailscaleRouting.auto,
        stopReplies: stopReplies,
        stillWanted: () => open,
      );
      await held.future;
      begins ? replying = true : open = false;
      secure.hold = null;
      release.complete();

      check(await saving).equals(outcome);
      final saved = outcome == LibreChatRoutingOutcome.saved;
      check(stopped).deepEquals([if (saved) {wren}]);
      check(routings(container)).deepEquals([
        saved ? ServerTailscaleRouting.auto : ServerTailscaleRouting.always,
      ]);
    });
  }

  test('a change refused as it is written writes nothing: an account that '
      'could not be read stays saved', () async {
    final secure = _HeldStore();
    var open = true;
    final container = await run(
      [_account('wren')],
      secure: secure,
      unreadable: [
        {'id': 'librechat:tern'},
      ],
    );
    final before = await secure.read(key: LibreChatRegistryStore.key);
    final release = Completer<void>();
    final held = Completer<void>();
    secure
      ..hold = release.future
      ..onHeld = () {
        if (!held.isCompleted) held.complete();
      };

    final saving = save(
      container,
      ServerTailscaleRouting.auto,
      stillWanted: () => open,
    );
    await held.future;
    open = false;
    secure.hold = null;
    release.complete();

    check(await saving).equals(LibreChatRoutingOutcome.left);
    check(await secure.read(key: LibreChatRegistryStore.key)).equals(before);
  });

  test('a reply that begins while the accounts that cannot be read are read is '
      'asked about', () async {
    final secure = _HeldStore();
    var replying = false;
    final container = await run(
      [_account('wren')],
      secure: secure,
      isReplying: () => replying,
      unreadable: [
        {'id': 'librechat:tern'},
      ],
    );
    // The last read before the write: whatever begins in it is still seen.
    var reads = 0;
    secure
      ..hold = Future<void>.value()
      ..onHeld = () {
        if (++reads == 2) replying = true;
      };

    check(await save(container, ServerTailscaleRouting.auto))
        .equals(LibreChatRoutingOutcome.replyRunning);
    check(routings(container)).deepEquals([ServerTailscaleRouting.always]);
  });

  for (final agreed in [false, true]) {
    test('a reply of an account added while the change waits to be written is '
        '${agreed ? 'stopped' : 'asked about'} too', () async {
      final secure = _HeldStore();
      final finch = _account('finch');
      final stopped = <Set<String>>[];
      final container = await run(
        [_account('wren')],
        secure: secure,
        replyingOn: finch.id,
        onStop: (ids) => stopped.add(ids.toSet()),
      );
      final release = Completer<void>();
      final held = Completer<void>();
      secure
        ..hold = release.future
        ..onHeld = () {
          if (!held.isCompleted) held.complete();
        };

      // Another sign-in's save, ahead of the change in the queue.
      final adding = container
          .read(libreChatRegistryProvider.notifier)
          .save(finch);
      await held.future;
      final saving = save(
        container,
        ServerTailscaleRouting.auto,
        stopReplies: agreed,
      );
      await saveQueued.future;
      secure.hold = null;
      release.complete();
      await adding;

      check(await saving).equals(
        agreed
            ? LibreChatRoutingOutcome.saved
            : LibreChatRoutingOutcome.replyRunning,
      );
      check(stopped).deepEquals([if (agreed) {wren, finch.id}]);
    });
  }

  test('nothing is saved once the account is gone, removed while the change '
      'waits to be written', () async {
    final secure = _HeldStore();
    final container = await run([
      _account('wren'),
      _account('finch'),
    ], secure: secure);
    final release = Completer<void>();
    final held = Completer<void>();
    secure
      ..hold = release.future
      ..onHeld = () {
        if (!held.isCompleted) held.complete();
      };

    final removing = container
        .read(libreChatRegistryProvider.notifier)
        .remove(wren);
    await held.future;
    final saving = save(container, ServerTailscaleRouting.auto);
    await saveQueued.future;
    secure.hold = null;
    release.complete();
    await removing;

    check(await saving).equals(LibreChatRoutingOutcome.accountGone);
    check(routings(container)).deepEquals([ServerTailscaleRouting.always]);
  });

  test('a reply being written is stopped only once agreed, and none on another '
      'server', () async {
    final stopped = <Set<String>>[];
    var replying = true;
    final container = await run(
      [
        _account('wren'),
        _account('finch'),
        _account('tern', url: 'http://tide.internal.lan'),
      ],
      isReplying: () => replying,
      onStop: (ids) {
        stopped.add(ids.toSet());
        replying = false;
      },
    );

    check(await save(container, ServerTailscaleRouting.auto))
        .equals(LibreChatRoutingOutcome.replyRunning);
    check(stopped).isEmpty();
    check(routings(container).toSet())
        .deepEquals({ServerTailscaleRouting.always});

    check(await save(container, ServerTailscaleRouting.auto, stopReplies: true))
        .equals(LibreChatRoutingOutcome.saved);
    check(stopped).deepEquals([
      {wren, _account('finch').id},
    ]);
  });
}
