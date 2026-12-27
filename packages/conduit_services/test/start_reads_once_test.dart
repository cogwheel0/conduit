@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:conduit_core/database/database_provider.dart'
    show openWebUiCertifiedDatabaseServerProvider;
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart'
    show libreChatHttpAdapterProvider;
import 'package:conduit_core/ports/ports.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show backendConfigProvider, defaultModelProvider;
import 'package:conduit_core/testing.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:json_rpc_2/json_rpc_2.dart' as json_rpc;
import 'package:riverpod/misc.dart' show Override;
import 'package:stream_channel/stream_channel.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_owui_auth_server.dart';

/// A start with a signed-in account, its window asking for all it shows, as
/// the Mac app's does.
void main() {
  // While the account settles its answers have no owner to take them, and
  // after that everything can ask at once: the answers come in either, or
  // have all come when the server tells whose account it is.
  for (final when in ['before', 'as', 'after']) {
    test(
      'one start reads the server settings and its voices once, answered $when the account settles',
      () async {
        final device = _Device();
        final owui = await _openWebUi();
        await device.signIn(owui, ['ada@example.com']);

        owui.requests.clear();
        final answer = Completer<void>();
        if (when == 'after') owui.holdConfig = answer;
        final known = Completer<void>();
        if (when == 'before') owui.holdSessionCheck = known;
        final (:runtime, :window) = await device.open();
        final asked = Future.wait([
          for (final method in const [
            ConduitMethods.authStatus,
            ConduitMethods.directList,
            ConduitMethods.hermesSettings,
            ConduitMethods.serversStatus,
            ConduitMethods.systemCapabilities,
            ConduitMethods.settingsInterface,
            ConduitMethods.modelsList,
            ConduitMethods.terminalServers,
            ConduitMethods.notesList,
          ])
            window.sendRequest(method, <String, Object?>{}),
        ]);
        final settled = Completer<void>();
        final watch = runtime.container.listen(
          openWebUiCertifiedDatabaseServerProvider,
          (_, server) {
            if (server != null && !settled.isCompleted) settled.complete();
          },
          fireImmediately: true,
        );
        if (when == 'before') {
          final answered = Completer<void>();
          final settings = runtime.container.listen(backendConfigProvider, (
            _,
            config,
          ) {
            if (config.value != null && !answered.isCompleted) {
              answered.complete();
            }
          }, fireImmediately: true);
          await answered.future;
          settings.close();
          await pumpEventQueue();
          known.complete();
        }
        await settled.future;
        watch.close();
        await pumpEventQueue();
        answer.complete();
        await asked;
        await runtime.container.read(defaultModelProvider.future);
        await pumpEventQueue();

        int reads(String path) =>
            owui.requests.where((request) => request == 'GET $path').length;
        expect(reads('/api/v1/audio/config'), 1);
        expect(reads('/api/v1/audio/voices'), 1);
        // The suggestions, the server's status and its default model ask on
        // their own, unless a read under way answers them.
        expect(reads('/api/config'), lessThanOrEqualTo(4));

        // Settings › Voice reads anew.
        await window.sendRequest(ConduitMethods.voiceSettings);
        expect(reads('/api/v1/audio/voices'), 2);
      },
    );
  }

  test('at a start and at a switch the terminals are not read each time the '
      'window asks for them', () async {
    final device = _Device();
    final owui = await _openWebUi();
    await device.signIn(owui, ['ada@example.com', 'bea@example.com']);
    int reads(String path) =>
        owui.requests.where((request) => request == 'GET $path').length;

    late final CoreRuntime runtime;
    for (final moment in ['start', 'switch']) {
      owui.requests.clear();
      final machines = owui.holdMachines = Completer<void>();
      final voicesAsked = Completer<void>();
      owui.onRequest = (request) {
        if (request.endsWith('/audio/voices') && !voicesAsked.isCompleted) {
          voicesAsked.complete();
        }
      };
      if (moment == 'start') {
        (:runtime, window: _) = await device.open(follow: true);
      } else {
        await device.switchAccount();
      }
      // The last of the settings, after which the account's features are
      // known and the window has been told of them.
      await voicesAsked.future;
      await runtime.container.read(defaultModelProvider.future);
      await device.quiet();
      final asked = device.asked[ConduitMethods.terminalServers]!;
      expect(asked, greaterThan(1), reason: moment);
      expect(reads('/api/v1/machines/'), 1, reason: moment);

      machines.complete();
      await device.allAnswered();
      // The one after it for all of them, and one for each time the window is
      // still told something later: how often goes by the answers' timing.
      final asks = device.asked[ConduitMethods.terminalServers]!;
      expect(reads('/api/v1/machines/'), lessThan(asks), reason: moment);
      // Each reads the account's settings; so do the memory setting, the
      // models' controls and the default model.
      expect(
        reads('/api/v1/users/user/settings'),
        lessThan(asks + 3),
        reason: moment,
      );
      // After a switch the features can be known twice.
      final voices = lessThanOrEqualTo(moment == 'start' ? 1 : 2);
      expect(reads('/api/v1/audio/config'), voices, reason: moment);
      expect(reads('/api/v1/audio/voices'), voices, reason: moment);
      device.asked.clear();
    }
  });

  test('a LibreChat start reads what the server offers once', () async {
    final libre = FakeLibreChatServer()
      ..addUser(email: 'ada@example.com', password: 'pw-ada')
      ..on(
        'GET',
        '/api/endpoints',
        (_, _) => FakeLibreChatResponse.json({
          'Ollama': {'type': 'custom'},
        }),
      )
      ..on(
        'GET',
        '/api/models',
        (_, _) => FakeLibreChatResponse.json({
          'Ollama': ['kettle-model'],
        }),
      )
      ..on(
        'GET',
        '/api/agents',
        (_, _) =>
            FakeLibreChatResponse.json({'data': <Object>[], 'has_more': false}),
      )
      ..on(
        'GET',
        '/api/roles/(.+)',
        (_, _) => FakeLibreChatResponse.json({
          'name': 'USER',
          'permissions': <String, Object?>{},
        }),
      )
      ..on(
        'GET',
        '/api/search/enable',
        (_, _) => FakeLibreChatResponse.json(false),
      );
    final device = _Device([
      libreChatHttpAdapterProvider.overrideWithValue(libre),
    ]);
    await device.signInToLibreChat(libre);

    libre.requests.clear();
    final offered = Completer<void>();
    libre.beforeAnswer = (request) => switch (request.path) {
      '/api/config' || '/api/endpoints' => offered.future,
      _ => Future<void>.value(),
    };
    await device.open(follow: true);
    await device.quiet();
    offered.complete();
    await device.allAnswered();
    for (final path in ['/api/config', '/api/endpoints']) {
      expect(
        libre.requests.where((request) => request.path == path),
        hasLength(1),
        reason: path,
      );
    }
  });
}

const _users = {
  'ada@example.com': (id: 'user-ada', name: 'Ada', password: 'pw-ada'),
  'bea@example.com': (id: 'user-bea', name: 'Bea', password: 'pw-bea'),
};

Future<FakeOwuiAuthServer> _openWebUi() async {
  final owui = await FakeOwuiAuthServer.start(users: _users)
    ..models = const ['kettle-model']
    ..version = '0.14.3'
    ..accountFeatures = const {
      'enable_calendar': true,
      'enable_channels': true,
      'enable_memories': true,
    };
  addTearDown(owui.close);
  return owui;
}

/// One Mac: what it keeps between starts, and its window.
final class _Device {
  _Device([this._overrides = const <Override>[]]) {
    addTearDown(() => _directory.deleteSync(recursive: true));
  }

  final List<Override> _overrides;
  final _directory = Directory.systemTemp.createTempSync('start-reads');
  final _preferences = InMemoryKeyValueStore();
  final _secureStore = InMemorySecureKeyValueStore();
  late json_rpc.Peer _window;

  /// How often the window asked for each method, and what it waits for.
  final asked = <String, int>{};
  final _waiting = <(String, Future<void>)>[];

  Future<CoreRuntime> _start() => startTestCore(
    _directory,
    preferences: _preferences,
    secureStore: _secureStore,
    overrides: _overrides,
  );

  Future<void> signIn(FakeOwuiAuthServer owui, List<String> emails) async {
    final before = await _start();
    try {
      final accounts = AccountsService(before.container, events: EventBus());
      addTearDown(accounts.dispose);
      final auth = AuthService(before.container);
      addTearDown(auth.dispose);
      for (final email in emails) {
        await accounts.add(
          AddAccount(
            server: ServerDraft(name: 'Lab', url: owui.url),
            force: true,
          ),
        );
        await auth.loginWithPassword(
          PasswordLogin(username: email, password: _users[email]!.password),
        );
      }
    } finally {
      await before.dispose();
    }
  }

  Future<void> signInToLibreChat(FakeLibreChatServer libre) async {
    final before = await _start();
    try {
      final accounts = AccountsService(before.container, events: EventBus());
      addTearDown(accounts.dispose);
      final signedIn =
          await LibreChatService(
            before.container,
            events: EventBus(),
            accounts: accounts,
          ).signIn(
            LibreChatSignIn(
              url: libre.baseUrl,
              email: 'ada@example.com',
              password: 'pw-ada',
            ),
          );
      expect(signedIn.outcome, LibreChatSignInOutcome.signedIn);
    } finally {
      await before.dispose();
    }
  }

  /// Starts the core with its window. With [follow] the window asks for what
  /// the Mac's shows, and again at the events that make it ask.
  Future<({CoreRuntime runtime, json_rpc.Peer window})> open({
    bool follow = false,
  }) async {
    final runtime = await _start();
    addTearDown(runtime.dispose);
    final services = ProtocolServices(
      events: EventBus(),
      system: SystemService(
        paths: testDaemonPaths,
        platform: 'macos',
        daemonVersion: '0.0.0-test',
        requestStop: (_) => fail('nothing here stops the host'),
      ),
      ports: ProtocolHostPorts(window: runtime.window),
    )..attach(runtime.container);
    addTearDown(services.dispose);
    addTearDown(services.closeTransports);
    addTearDown(runtime.beginShutdown);
    final pipe = StreamChannelController<String>(sync: true);
    final session = services.openSession(pipe.local, sessionId: 'main');
    addTearDown(session.close);
    unawaited(session.listen());
    final window = _window = json_rpc.Peer(pipe.foreign);
    addTearDown(window.close);
    if (follow) {
      window.registerMethod('event', (json_rpc.Parameters event) {
        switch (event['event'].asString) {
          case ConduitEvents.accountsChanged || ConduitEvents.authChanged:
            _askSession();
          case ConduitEvents.capabilitiesChanged:
            _askSession();
            _ask(ConduitMethods.terminalServers);
          case ConduitEvents.modelsChanged:
            _ask(ConduitMethods.modelsList);
            _ask(ConduitMethods.composerOptions);
        }
      });
    }
    unawaited(window.listen());
    await window.sendRequest(
      ConduitMethods.systemHandshake,
      HandshakeRequest(
        protocolVersion: kConduitProtocolVersion,
        clientName: 'test',
        clientVersion: '0.0.0',
        windowKind: WindowKind.main,
        locale: 'en',
      ).toJson(),
    );
    await window.sendRequest(ConduitMethods.accountsList);
    if (follow) {
      await window.sendRequest(
        ConduitMethods.eventsSubscribe,
        const EventSubscription().toJson(),
      );
      _askSession();
      _askLists();
    }
    return (runtime: runtime, window: window);
  }

  Future<void> switchAccount() async {
    final list = AccountList.fromJson(
      (await _window.sendRequest(ConduitMethods.accountsList) as Map)
          .cast<String, dynamic>(),
    );
    final other = list.accounts.firstWhere(
      (account) => account.id != list.activeAccountId,
    );
    await _window.sendRequest(
      ConduitMethods.accountsSwitch,
      AccountRef(accountId: other.id).toJson(),
    );
    _askLists();
  }

  void _askSession() => [
    ConduitMethods.accountsList,
    ConduitMethods.authStatus,
    ConduitMethods.serversStatus,
    ConduitMethods.systemCapabilities,
  ].forEach(_ask);

  void _askLists() => [
    ConduitMethods.modelsList,
    ConduitMethods.modelsControls,
    ConduitMethods.terminalServers,
    ConduitMethods.composerOptions,
  ].forEach(_ask);

  void _ask(String method) {
    asked[method] = (asked[method] ?? 0) + 1;
    late final (String, Future<void>) entry;
    entry = (
      method,
      // A read of the account that went is refused.
      _window
          .sendRequest(method, <String, Object?>{})
          .then<void>((_) {}, onError: (Object _) {})
          .whenComplete(() => _waiting.remove(entry)),
    );
    _waiting.add(entry);
  }

  /// Until the window has asked for all it will while the answers a test
  /// holds are out: nothing but what waits for those is left.
  Future<void> quiet() => _answered(
    except: const {
      ConduitMethods.terminalServers,
      ConduitMethods.composerOptions,
      ConduitMethods.modelsList,
      ConduitMethods.modelsControls,
    },
  );

  Future<void> allAnswered() => _answered(except: const {});

  Future<void> _answered({required Set<String> except}) async {
    while (true) {
      await pumpEventQueue();
      final out = [
        for (final (method, answer) in _waiting)
          if (!except.contains(method)) answer,
      ];
      if (out.isEmpty) return;
      await Future.wait(out);
    }
  }
}
