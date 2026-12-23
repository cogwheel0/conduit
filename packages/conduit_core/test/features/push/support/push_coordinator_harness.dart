part of '../push_coordinator_test.dart';

const _owui = OpenWebUiPushTarget(
  accountId: 'acct-1',
  label: 'ada@example.com',
);
const _owui2 = OpenWebUiPushTarget(
  accountId: 'acct-2',
  label: 'bob@example.com',
);
const _hermes = HermesPushTarget(
  connectionId: 'conn-1',
  label: 'Home Hermes',
  baseUrl: 'https://hermes.test',
  mode: HermesBackendMode.responsesApi,
  credentialsRevision: 'rev-1',
);

// ---------------------------------------------------------------------------
// Harness
// ---------------------------------------------------------------------------

/// A subscription's reply events, which every target lists by default.
const _replies = ['reply', 'reply_failed'];

/// The kinds only an Open WebUI account subscribes to, which a Hermes
/// connection always holds back.
const _openWebUiOnly = ['channel', 'calendar'];

/// A scheduled task's kinds, finished and failed, which come and go together.
const _tasks = ['cron', 'cron_failed'];

final _sessionProvider = NotifierProvider<_Session, String?>(_Session.new);

final class _Session extends Notifier<String?> {
  @override
  String? build() => null;

  void set(String? accountId) => state = accountId;
}

final _targetsProvider = NotifierProvider<_TargetList, List<PushTarget>>(
  _TargetList.new,
);

final class _TargetList extends Notifier<List<PushTarget>> {
  static List<PushTarget> initial = const [];

  @override
  List<PushTarget> build() => initial;

  void set(List<PushTarget> targets) => state = targets;
}

final class _Settings extends AppSettingsNotifier {
  @override
  AppSettings build() => const AppSettings(notificationsEnabled: false);

  void set(AppSettings settings) => state = settings;
}

final class _Lifecycle implements AppLifecyclePort {
  final _changes = StreamController<AppLifecyclePhase>.broadcast();

  @override
  AppLifecyclePhase? current = AppLifecyclePhase.resumed;

  @override
  Stream<AppLifecyclePhase> get changes => _changes.stream;

  /// The app comes back to the foreground.
  void resume() {
    current = AppLifecyclePhase.resumed;
    _changes.add(AppLifecyclePhase.resumed);
  }
}

/// A test on fake time: the coordinator's timeouts and [_Harness.until]'s
/// wait never race a busy machine. Nothing here leaves memory.
void _test(String description, Future<void> Function() body) =>
    test(description, () {
      onFakeTime(() async {
        try {
          await body();
        } finally {
          // Its timers stop with it: the fake hour runs on.
          _Harness.last?.dispose();
        }
      });
    });

/// Runs [body] on fake time, for the push clock to follow ([_clockOf]).
void _onFakeClock(
  void Function(FakeAsync async, T Function<T>(Future<T>) run) body,
) {
  fakeAsync((async) {
    T run<T>(Future<T> future) {
      T? result;
      future.then((value) => result = value);
      async.elapse(const Duration(seconds: 1));
      return result as T;
    }

    body(async, run);
  });
}

DateTime Function() _clockOf(FakeAsync async) =>
    () => async.getClock(DateTime(2026, 12, 22)).now();

final class _Harness {
  _Harness._(this.container, this.log, this.platform, this.factory, this.relay);

  static const timings = PushTimings(
    testTimeout: Duration(milliseconds: 300),
    testPollInterval: Duration(milliseconds: 10),
    unsubscribeTimeout: Duration(milliseconds: 200),
    signOutTimeout: Duration(milliseconds: 400),
    releaseWait: Duration(milliseconds: 50),
    restartPollInterval: Duration(milliseconds: 10),
    restartPollTimeout: Duration(milliseconds: 500),
  );

  /// The harness the current test started last, disposed after it.
  static _Harness? last;

  final ProviderContainer container;
  final List<String> log;
  final _Platform platform;
  final _Factory factory;
  final _Relay relay;
  late final _Lifecycle lifecycle;
  _Gateway get gateway => factory.gateway;

  static Future<_Harness> start({
    required List<PushTarget> targets,
    bool relay = true,
    bool fcm = false,
    bool unifiedPush = false,
    bool realHermes = false,
    bool keepPreferences = false,
    bool startCoordinator = true,
    _Platform? platform,
    Map<String, _Server> servers = const {},
    PushTimings timings = timings,
    DateTime Function()? clock,
  }) async {
    if (!keepPreferences) {
      PreferencesStore.debugOverride(InMemoryKeyValueStore());
    }
    final log = <String>[];
    final fake = platform ?? _Platform(log);
    fake.log = log;
    if (fcm || unifiedPush) {
      fake.transports = [
        if (fcm) PushTransport.fcm,
        if (unifiedPush) PushTransport.unifiedPush,
      ];
      if (unifiedPush) fake.distributors = ['org.unifiedpush.distributor.ntfy'];
    }
    final factory = _Factory(log, fake, realHermes: realHermes)
      ..servers.addAll(servers);
    for (final target in targets) {
      factory.addServer(target);
    }
    final relayAdapter = _Relay();
    final lifecycle = _Lifecycle();
    _TargetList.initial = targets;
    final container = ProviderContainer(
      overrides: [
        pushPlatformPortProvider.overrideWithValue(fake),
        appLifecycleProvider.overrideWithValue(lifecycle),
        pushRelayClientProvider.overrideWithValue(
          relay
              ? PushRelayClient(
                  baseUrl: 'https://relay.test',
                  dio: Dio()..httpClientAdapter = relayAdapter,
                )
              : null,
        ),
        pushBackendFactoryProvider.overrideWithValue(factory),
        pushTargetsProvider.overrideWith(
          (ref) async => ref.watch(_targetsProvider),
        ),
        pushTimingsProvider.overrideWithValue(timings),
        if (clock != null) pushClockProvider.overrideWithValue(clock),
        pushDeviceDescriptionProvider.overrideWithValue(
          const PushDeviceDescription(label: 'iOS', platform: 'ios'),
        ),
        appSettingsProvider.overrideWith(_Settings.new),
        pushActiveOpenWebUiSessionProvider.overrideWith(
          (ref) => ref.watch(_sessionProvider),
        ),
      ],
    );
    final harness = _Harness._(container, log, fake, factory, relayAdapter)
      ..lifecycle = lifecycle;
    factory.current = (scope) =>
        container.read(_targetsProvider).where((t) => t.scope == scope).firstOrNull;
    last = harness;
    if (!startCoordinator) return harness;
    container.listen(pushCoordinatorProvider, (_, _) {});
    await container.read(pushTargetsProvider.future);
    await pumpEventQueue();
    await harness.until(() => harness.state.targets.length == targets.length);
    return harness;
  }

  PushCoordinator get coordinator =>
      container.read(pushCoordinatorProvider.notifier);
  PushState get state => container.read(pushCoordinatorProvider);
  _Settings get settings =>
      container.read(appSettingsProvider.notifier) as _Settings;
  PushSettingsStore get settingsStore => const PushSettingsStore();

  PushTargetState target(String scope) => state.targets[scope]!;
  PushStatus status(String scope) => target(scope).status;
  PushSubscriptionRecord record(String scope) =>
      settingsStore.records()[scope] ?? const PushSubscriptionRecord();
  _Server server(PushTarget target) => factory.servers[_serverKey(target)]!;

  bool allOn() => state.targets.values.every((t) => t.status == PushStatus.on);

  void setTargets(List<PushTarget> targets) {
    for (final target in targets) {
      factory.addServer(target);
    }
    container.read(_targetsProvider.notifier).set(targets);
  }

  /// Waits for [condition] on the test's fake time ([_test]), so [timeout]
  /// never depends on how busy the machine is.
  Future<void> until(
    bool Function() condition, {
    Duration timeout = const Duration(seconds: 5),
  }) async {
    const step = Duration(milliseconds: 5);
    for (var waited = Duration.zero; !condition(); waited += step) {
      if (waited >= timeout) {
        throw TimeoutException('condition not met; log: $log');
      }
      await Future<void>.delayed(step);
    }
  }

  /// Waits for a held subscribe ([_Server.subscribeGate]); its sid.
  Future<String> subscribeWaiting() async {
    bool waiting(String line) => line.startsWith('subscribe-waiting');
    await until(() => log.any(waiting));
    return log.lastWhere(waiting).split(' ').last;
  }

  bool _disposed = false;

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    container.dispose();
  }
}

final class _PlatformError implements Exception {
  _PlatformError(this.code);
  final String code;
}

final class _Platform implements PushPlatformPort {
  _Platform(this.log);

  List<String> log;
  List<PushTransport> transports = [PushTransport.apns];
  bool permission = true;
  String token = 'aa' * 32;
  Object? tokenError;
  final subscriptions = <String, PushSubscriptionKeys>{};
  final nonces = <String, List<String>>{};
  List<String> distributors = const [];
  final _upCounts = <String, int>{};
  PushDisplayConfig? config;
  int _next = 0;
  final _events = StreamController<PushPlatformEvent>.broadcast();

  void emit(PushPlatformEvent event) => _events.add(event);

  @override
  Future<List<PushTransport>> availableTransports() async => transports;

  int prompts = 0;

  /// What a non-prompting check answers; null means the platform can't tell.
  bool? Function()? permissionStatus;

  @override
  Future<bool> requestPermission() async {
    prompts++;
    return permission;
  }

  @override
  Future<bool?> hasPermission() async =>
      permissionStatus == null ? permission : permissionStatus!();

  /// Holds [currentToken] until completed.
  Completer<void>? tokenGate;

  @override
  Future<PushDeviceToken?> currentToken(PushTransport transport) async {
    final gate = tokenGate;
    if (gate != null) {
      log.add('token-waiting $transport');
      await gate.future;
    }
    final error = tokenError;
    if (error != null) throw error;
    return PushDeviceToken(
      transport: transport,
      token: token,
      app: 'app.test',
      env: 'dev',
    );
  }

  /// Holds [createSubscription] until completed.
  Completer<void>? createGate;

  @override
  Future<PushSubscriptionKeys> createSubscription(
    String scope, {
    Duration age = Duration.zero,
  }) async {
    final gate = createGate;
    if (gate != null) {
      log.add('create-waiting $scope');
      await gate.future;
    }
    final sid = 'sid${_next++}'.padRight(22, '_');
    log.add('create $scope');
    return subscriptions[sid] = PushSubscriptionKeys(
      sid: sid,
      scope: scope,
      p256dh: 'P256-$sid',
      auth: 'AUTH-$sid',
      createdAt: DateTime.now().subtract(age),
    );
  }

  /// Holds the next [listSubscriptions] until completed.
  Completer<void>? listGate;

  @override
  Future<List<PushSubscriptionKeys>> listSubscriptions() async {
    final gate = listGate;
    if (gate != null) {
      listGate = null;
      log.add('list-waiting');
      await gate.future;
    }
    return subscriptions.values.toList();
  }

  @override
  Future<void> setEndpoint(
    String sid,
    String endpoint,
    PushTransport transport,
  ) async {
    final keys = subscriptions[sid];
    if (keys == null) return;
    subscriptions[sid] = PushSubscriptionKeys(
      sid: sid,
      scope: keys.scope,
      p256dh: keys.p256dh,
      auth: keys.auth,
      createdAt: keys.createdAt,
      endpoint: endpoint,
      transport: transport,
    );
  }

  @override
  Future<void> deleteSubscription(String sid) async {
    log.add('delete $sid');
    subscriptions.remove(sid);
  }

  @override
  Future<void> setConfig(PushDisplayConfig config) async =>
      this.config = config;

  @override
  Future<bool> claimNotification(
    String dedupKey, {
    String? localNotificationId,
    DateTime? alertsAt,
  }) async => true;

  @override
  Future<void> releaseNotification(
    String dedupKey, {
    required String localNotificationId,
  }) async {}

  @override
  Future<void> cancelScope(String scope) async => log.add('cancelScope $scope');

  @override
  Future<PushTap?> takeLaunchTap() async => null;

  @override
  Future<List<String>> takeVerifiedNonces(String sid) async =>
      nonces.remove(sid) ?? const [];

  /// Thrown by [unifiedPushDistributors], when set.
  Object? distributorsError;

  @override
  Future<List<String>> unifiedPushDistributors() async {
    final error = distributorsError;
    if (error != null) throw error;
    return distributors;
  }

  @override
  Future<String?> registerUnifiedPush(String sid, String distributor) async {
    log.add('registerUp $sid $distributor');
    final count = (_upCounts[sid] ?? 0) + 1;
    _upCounts[sid] = count;
    return 'https://up.test/$sid/$count';
  }

  @override
  Future<void> unregisterUnifiedPush(String sid) async =>
      log.add('unregisterUp $sid');

  /// Holds [releaseTransport] until completed.
  Completer<void>? releaseGate;

  @override
  Future<void> releaseTransport(PushTransport transport) async {
    final gate = releaseGate;
    if (gate != null) {
      log.add('release-waiting ${transport.name}');
      await gate.future;
    }
    log.add('release ${transport.name}');
  }

  @override
  Stream<PushPlatformEvent> get events => _events.stream;
}

enum _Delivery { event, poll, foreground, never }

final class _Server {
  _Server(this.scope);

  final String scope;
  PushProbe probe = const PushProbe.ready();
  PushProbe? probeAfterInstall;

  /// What an update answers, when not [probeAfterInstall]'s version.
  String? updateAnswers;

  /// While set, a probe waits for it before it answers.
  Completer<void>? probeGate;

  /// How often the server was probed.
  int probes = 0;

  /// While set, an update waits for it before it asks to write.
  Completer<void>? updateGate;

  /// Whether an update's own read rules it out.
  bool updateDeclines = false;
  PushProbe? probeAfterSubscribeError;

  /// Answers ready after this many more probes.
  int? readyAfterProbes;
  final subscriptions = <String, PushServerSubscription>{};
  _Delivery delivery = _Delivery.event;
  PushTestDispatch? Function(String nonce)? dispatch;
  PushServerDiagnostics? diagnostics;
  PushBackendException? subscribeError;
  PushBackendException? installError;
  bool unsubscribeHangs = false;

  /// While set, a removal comes back: the subscription stays, and the
  /// unsubscribe fails as Open WebUI's does once its read-back finds it
  /// again.
  bool unsubscribeComesBack = false;

  /// While set, a subscribe waits for it before it lands on the server.
  Completer<void>? subscribeGate;

  /// While set, an unsubscribe waits for it.
  Completer<void>? unsubscribeGate;
  final unsubscribes = <String>[];

  /// The device id of every subscribe that landed, in order.
  final dids = <String>[];
  int installs = 0;
  int tests = 0;
  int subscribes = 0;
}

final class _Backend implements PushBackend, PushPluginUpdatable {
  _Backend(this.server, this.log, this.platform);

  final _Server server;
  final List<String> log;
  final _Platform platform;

  @override
  Future<PushProbe> probe() async {
    log.add('probe ${server.scope}');
    final remaining = server.readyAfterProbes;
    if (remaining != null) {
      if (remaining <= 0) {
        server.readyAfterProbes = null;
        server.probe = const PushProbe.ready();
      } else {
        server.readyAfterProbes = remaining - 1;
      }
    }
    // What it read before it was held is what it answers.
    server.probes++;
    final answer = server.probe;
    await server.probeGate?.future;
    return answer;
  }

  @override
  Future<void> install() async {
    server.installs++;
    final error = server.installError;
    if (error != null) throw error;
    final next = server.probeAfterInstall;
    if (next != null) server.probe = next;
  }

  /// As the real backends do, an update answers what the server then
  /// reports ([_Server.probeAfterInstall]).
  @override
  Future<String?> updatePlugin(
    String carried,
    bool Function() mayWrite,
  ) async {
    await server.updateGate?.future;
    if (server.updateDeclines || !mayWrite()) return null;
    server.installs++;
    final error = server.installError;
    if (error != null) throw error;
    final next = server.probeAfterInstall;
    if (next != null) server.probe = next;
    return server.updateAnswers ?? next?.pluginVersion;
  }

  @override
  Future<PushTestDispatch?> subscribe(
    PushServerSubscription subscription, {
    String? testNonce,
  }) async {
    final error = server.subscribeError;
    if (error != null) {
      final next = server.probeAfterSubscribeError;
      if (next != null) server.probe = next;
      throw error;
    }
    final gate = server.subscribeGate;
    if (gate != null) {
      log.add('subscribe-waiting ${server.scope} ${subscription.sid}');
      await gate.future;
    }
    server.subscribes++;
    server.dids.add(subscription.did);
    log.add('subscribe ${server.scope} ${subscription.sid}');
    server.subscriptions[subscription.sid] = subscription;
    if (testNonce == null) return null;
    server.tests++;
    _deliver(subscription.sid, testNonce);
    return server.dispatch?.call(testNonce) ?? const PushTestDispatch();
  }

  void _deliver(String sid, String nonce) {
    switch (server.delivery) {
      case _Delivery.event:
        Timer.run(() => platform.emit(PushTestReceivedEvent(sid, nonce)));
      case _Delivery.poll:
        platform.nonces[sid] = [nonce];
      case _Delivery.foreground:
        Timer.run(
          () => platform.emit(
            PushForegroundEvent(
              PushMessage(
                sid: sid,
                scope: server.scope,
                payloadJson: jsonEncode({'v': 1, 'k': 'test', 'n': nonce}),
              ),
            ),
          ),
        );
      case _Delivery.never:
        break;
    }
  }

  @override
  Future<void> unsubscribe(String sid) async {
    if (server.unsubscribeHangs) await Completer<void>().future;
    final gate = server.unsubscribeGate;
    if (gate != null) {
      log.add('unsubscribe-waiting $sid');
      await gate.future;
    }
    log.add('unsubscribe ${server.scope} $sid');
    server.unsubscribes.add(sid);
    if (server.unsubscribeComesBack) {
      throw const PushBackendException(
        PushFailure(PushFailureReason.subscriptionLost),
      );
    }
    server.subscriptions.remove(sid);
  }

  @override
  Future<PushTestDispatch> requestTest(
    PushServerSubscription subscription,
    String nonce,
  ) async =>
      await subscribe(subscription, testNonce: nonce) ??
      const PushTestDispatch();

  @override
  Future<PushServerDiagnostics?> diagnose(String sid) async =>
      server.diagnostics;

  @override
  void close() {}
}

/// Which fake server a target reaches: an Open WebUI account has one, a
/// Hermes connection one per server identity (address, mode, profile, key).
String _serverKey(PushTarget target) => switch (target) {
  OpenWebUiPushTarget() => target.scope,
  HermesPushTarget() => '${target.scope}|${target.serverIdentity}',
};

/// Resolves backends the way the app's factory does: a Hermes target reaches
/// the server its connection's settings name now, and an older target only
/// through settings retained while they were current.
final class _Factory implements PushBackendFactory {
  _Factory(this.log, this.platform, {required this.realHermes});

  final List<String> log;
  final _Platform platform;
  final bool realHermes;
  final servers = <String, _Server>{};
  final openErrors = <String, PushBackendException>{};
  final gateway = _Gateway();
  final jobs = _Jobs();

  /// The target as the app lists it now, standing for the connection's
  /// saved settings.
  PushTarget? Function(String scope) current = (_) => null;
  final retained = <String>{};
  final notificationWrites = <String>[];
  Object? notificationWriteError;

  void addServer(PushTarget target) =>
      servers.putIfAbsent(_serverKey(target), () => _Server(target.scope));

  /// Backends opened, each a new client (and for a dashboard, a new service).
  int opens = 0;

  /// While set, the next backend opened waits for it.
  Completer<void>? openGate;

  /// The gateway as each Hermes backend opened with [realHermes] reaches it,
  /// in order, saying whether that backend was closed.
  final adapters = <_ClosingAdapter>[];

  @override
  Future<PushBackend> open(PushTarget target) async {
    opens++;
    final gate = openGate;
    openGate = null;
    await gate?.future;
    final error = openErrors[target.scope];
    if (error != null) throw error;
    if (target is HermesPushTarget) {
      final now = current(target.scope);
      final key = _serverKey(target);
      if (now != null && _serverKey(now) == key) {
        retained.add(key);
      } else if (!retained.contains(key)) {
        throw const PushBackendException(
          PushFailure(
            PushFailureReason.serverRejected,
            detail: 'connection_changed',
          ),
        );
      }
    }
    if (realHermes && target is HermesPushTarget) {
      gateway.platform = platform;
      final adapter = _ClosingAdapter(gateway);
      adapters.add(adapter);
      return HermesApiPushBackend(
        root: 'https://hermes.test',
        dio: Dio()..httpClientAdapter = adapter,
      );
    }
    return _Backend(servers[_serverKey(target)]!, log, platform);
  }

  @override
  Future<void> retain(PushTarget target) async {
    final now = current(target.scope);
    if (now != null && _serverKey(now) == _serverKey(target)) {
      retained.add(_serverKey(target));
    }
  }

  @override
  Future<HermesBackendService> openHermesService(String connectionId) async =>
      jobs;

  @override
  Future<void> setOpenWebUiNotificationsEnabled(
    String accountId, {
    required bool enabled,
    bool onlyIfUnset = false,
  }) async {
    final error = notificationWriteError;
    if (error != null) throw error;
    notificationWrites.add(
      '$accountId $enabled${onlyIfUnset ? ' if unset' : ''}',
    );
  }
}

/// [_Gateway] as one opened backend reaches it: closed with that backend.
final class _ClosingAdapter implements HttpClientAdapter {
  _ClosingAdapter(this._gateway);

  final _Gateway _gateway;
  bool closed = false;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<List<int>>? requestStream,
    Future<void>? cancelFuture,
  ) => _gateway.fetch(options, requestStream, cancelFuture);

  @override
  void close({bool force = false}) => closed = true;
}

/// The Hermes gateway's push route, answering ops like the plugin.
final class _Gateway implements HttpClientAdapter {
  _Platform? platform;
  final bodies = <Map<String, dynamic>>[];

  /// The error the plugin answers a `watch` with.
  String? watchError;

  /// The version the plugin's `hello` reports.
  String pluginVersion = '1.0.0';

  /// When set, `hello` answers only once it completes.
  Future<void>? helloHeld;

  /// When set, `subscribe` answers only once it completes.
  Future<void>? subscribeHeld;

  /// When set, a `test` op's push reaches the device only once it completes.
  Future<void>? testDeliveryHeld;

  /// The error the plugin answers an `unwatch` with, once [unwatchHeld]
  /// completes.
  String? unwatchError;
  Future<void>? unwatchHeld;

  /// When set, `unsubscribe` answers only once it completes.
  Future<void>? unsubscribeHeld;

  /// The version Hermes reports on `/health`.
  String hermesVersion = '0.23.6';

  /// Whether `hello` answers that the plugin isn't ready.
  bool helloFails = false;

  /// Whether `/health` fails, so Hermes's own version can't be read.
  bool healthFails = false;

  final _arrivals = <(String, Completer<void>)>[];

  /// Completes when the next [op] reaches the gateway.
  Future<void> next(String op) {
    final arrived = Completer<void>();
    _arrivals.add((op, arrived));
    return arrived.future;
  }

  List<String> get ops => [for (final body in bodies) body['op'] as String];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<List<int>>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    if (options.method == 'GET' && options.path.endsWith('/health')) {
      return ResponseBody.fromString(
        jsonEncode({'status': 'ok', 'version': hermesVersion}),
        healthFails ? 503 : 200,
        headers: {
          Headers.contentTypeHeader: [Headers.jsonContentType],
        },
      );
    }
    final body = jsonDecode(options.data as String) as Map<String, dynamic>;
    bodies.add(body);
    for (final arrival in [..._arrivals]) {
      if (arrival.$1 != body['op']) continue;
      _arrivals.remove(arrival);
      arrival.$2.complete();
    }
    if (body['op'] == 'hello') await helloHeld;
    if (body['op'] == 'subscribe') await subscribeHeld;
    if (body['op'] == 'unwatch') await unwatchHeld;
    if (body['op'] == 'unsubscribe') await unsubscribeHeld;
    final result = switch (body['op']) {
      'hello' when helloFails => {'ok': false},
      'hello' => {'ok': true, 'plugin': 'conduit', 'version': pluginVersion},
      'test' => {'ok': true, 'push_status': 201},
      'watch' when watchError != null => {'ok': false, 'error': watchError},
      'unwatch' when unwatchError != null => {
        'ok': false,
        'error': unwatchError,
      },
      _ => {'ok': true},
    };
    if (body['op'] == 'test') {
      final sid = body['sid'] as String;
      final nonce = body['nonce'] as String;
      void deliver() => platform?.emit(PushTestReceivedEvent(sid, nonce));
      final held = testDeliveryHeld;
      held == null
          ? Timer.run(deliver)
          : unawaited(held.then((_) => deliver()));
    }
    return ResponseBody.fromString(
      jsonEncode(result),
      200,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

final class _Jobs implements HermesBackendService {
  final updates = <String, String?>{};

  /// Each job's `deliver` as the server has it, by job id.
  final stored = <String, Object?>{};

  @override
  Future<List<Map<String, dynamic>>> listJobs() async => [
    for (final entry in stored.entries)
      {
        'id': entry.key,
        'prompt': 'p',
        'schedule': '0 9 * * *',
        'deliver': ?entry.value,
      },
  ];

  @override
  Future<void> updateJob(
    String id, {
    String? name,
    String? prompt,
    String? schedule,
    bool? enabled,
    String? deliver,
  }) async {
    updates[id] = deliver;
    stored[id] = deliver;
  }

  @override
  void close() {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// The relay: hands out endpoints sealed with its active key id.
final class _Relay implements HttpClientAdapter {
  int activeKid = 1;
  int registerStatus = 200;

  /// While set, a registration waits for it.
  Completer<void>? registerGate;
  final registrations = <Map<String, dynamic>>[];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<List<int>>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    if (options.uri.path == '/v1/info') {
      return _json({
        'proto': 1,
        'active_kid': activeKid,
        'max_body': 2134,
        'providers': ['apns', 'fcm'],
      });
    }
    await registerGate?.future;
    if (registerStatus != 200) {
      return _json({'error': 'app_not_allowed'}, registerStatus);
    }
    final body = jsonDecode(options.data as String) as Map<String, dynamic>;
    registrations.add(body);
    final sealed = base64Url
        .encode([1, activeKid, registrations.length, ...List.filled(40, 7)])
        .replaceAll('=', '');
    return _json({
      'endpoint': 'https://relay.test/v1/push/$sealed',
      'kid': activeKid,
    });
  }

  ResponseBody _json(Object body, [int status = 200]) =>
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
