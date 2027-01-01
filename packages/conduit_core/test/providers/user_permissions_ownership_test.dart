import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:conduit_core/auth/api_auth_interceptor.dart'
    show ApiAuthSnapshot;
import 'package:conduit_core/features/automations/providers/automation_providers.dart';
import 'package:conduit_core/features/calendar/providers/calendar_providers.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/voice_call/voice_call_eligibility.dart';
import 'package:conduit_core/features/integrations/providers/personal_connections_providers.dart';
import 'package:conduit_core/features/notifications/providers/notification_target_providers.dart';
import 'package:conduit_core/features/tools/providers/tools_providers.dart';
import 'package:conduit_core/models/backend_config.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/features/workspace/providers/workspace_capabilities_provider.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:conduit_core/providers/host_ports.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/connectivity_service.dart'
    show isOnlineProvider;
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/persistence/account_scoped_preferences.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/app_lifecycle.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/testing/fake_app_lifecycle.dart';
import 'package:dio/dio.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import '../support/on_fake_time.dart';

const _accountA = User(
  id: 'account-a',
  username: 'A',
  email: 'a@example.test',
  role: 'user',
);
const _accountB = User(
  id: 'account-b',
  username: 'B',
  email: 'b@example.test',
  role: 'user',
);

class _Account extends Notifier<User?> {
  @override
  User? build() => _accountA;

  void signInAs(User user) => state = user;
}

final _accountProvider = NotifierProvider<_Account, User?>(_Account.new);

class _Epoch extends Notifier<Object> {
  @override
  Object build() => Object();

  /// A new sign-in session: another account, or the same one signing back in.
  void rotate() => state = Object();
}

final _epochProvider = NotifierProvider<_Epoch, Object>(_Epoch.new);

class _Online extends Notifier<bool> {
  @override
  bool build() => true;

  void set({required bool online}) => state = online;
}

final _onlineProvider = NotifierProvider<_Online, bool>(_Online.new);

/// A client without its server's settings.
class _Nameless implements ApiService {
  _Nameless(this._api);

  final ApiService _api;

  @override
  ApiAuthSnapshot captureAuthSnapshot() => _api.captureAuthSnapshot();

  @override
  Future<Map<String, dynamic>> getUserPermissions({
    ApiAuthSnapshot? authSnapshot,
  }) async => _policyDenies;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// An Open WebUI server's permissions route, answering per bearer token. It
/// sits behind the real [ApiService] auth interceptor, so what it records is
/// what the server would have received.
class _PermissionsAdapter implements HttpClientAdapter {
  /// What each bearer token is told; a token not listed gets `{}`.
  final Map<String, Map<String, dynamic>> bodies = {};

  /// Bearer tokens whose read fails with a server error.
  final Set<String> failing = {};

  /// Bearer tokens whose answer is held until the gate is completed.
  final Map<String, Completer<void>> gates = {};

  final Map<String, Completer<void>> _arrived = {};

  /// The `Authorization` header of every read that reached the wire.
  final List<String?> bearers = [];

  int get calls => bearers.length;

  Future<void> arrival(String bearer) =>
      (_arrived[bearer] ??= Completer<void>()).future;

  ResponseBody _json(Object body, {int status = 200}) =>
      ResponseBody.fromString(
        jsonEncode(body),
        status,
        headers: {
          Headers.contentTypeHeader: ['application/json; charset=utf-8'],
        },
      );

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelOnError,
  ) async {
    final bearer = options.headers['Authorization'] as String?;
    bearers.add(bearer);
    final arrived = _arrived[bearer ?? ''] ??= Completer<void>();
    if (!arrived.isCompleted) arrived.complete();
    final gate = gates[bearer];
    if (gate != null) await gate.future;
    if (failing.contains(bearer)) {
      return _json(const <String, dynamic>{}, status: 500);
    }
    return _json(bodies[bearer] ?? const <String, dynamic>{});
  }

  @override
  void close({bool force = false}) {}
}

/// Account A may edit everything (it is simply not told otherwise); account B
/// has chat controls switched off.
const _policyAllows = <String, dynamic>{
  'chat': {'controls': true},
};
const _policyDenies = <String, dynamic>{
  'chat': {'controls': false},
};

/// Every feature an account can have switched off, off.
const _allOff = <String, dynamic>{
  'features': {'image_generation': false, 'web_search': false},
  'chat': {'stt': false, 'call': false},
};

/// Every feature an account has only when it is granted, granted.
const _allGranted = <String, dynamic>{
  'features': {
    'automations': true,
    'calendar': true,
    'webhooks': true,
    'direct_tool_servers': true,
    'code_interpreter': true,
  },
  'chat': {'temporary': true, 'temporary_enforced': true},
};

/// The server's configuration, with everything on but what [picturesAndSearch]
/// says. Read again by hand, it is held until [answer].
class _Config extends BackendConfigNotifier {
  _Config({this.picturesAndSearch = true});

  final bool picturesAndSearch;
  Completer<void>? _again;

  void answer() => _again!.complete();

  /// How often the server was asked again.
  int refreshes = 0;

  @override
  Future<void> refresh({bool firstWillDo = false}) async => refreshes++;

  @override
  Future<BackendConfig?> build() async {
    if (_again == null) {
      _again = Completer<void>();
    } else {
      await _again!.future;
    }
    return BackendConfig(
      serverId: 'same-server',
      enableImageGeneration: picturesAndSearch,
      enableWebSearch: picturesAndSearch,
      enableAutomations: true,
      enableCalendar: true,
      enableUserWebhooks: true,
      enableDirectIntegrations: true,
      enableCodeInterpreter: true,
      codeInterpreterEngine: 'jupyter',
    );
  }
}

final _resolvedCall = FutureProvider<VoiceCallEligibility>(
  resolveVoiceCallEligibility,
);

void main() {
  late ApiService api;
  late _PermissionsAdapter adapter;
  late _Config config;
  late FakeAppLifecycle lifecycle;

  setUp(() {
    // A store that another file left would keep one test's answer for the next.
    PreferencesStore.debugReset();
    api = ApiService(
      serverConfig: const ServerConfig(
        id: 'same-server',
        name: 'Same',
        url: 'https://example.test',
      ),
      workerManager: WorkerManager(),
    );
    adapter = _PermissionsAdapter();
    config = _Config();
    lifecycle = FakeAppLifecycle();
    addTearDown(lifecycle.dispose);
    api.dio.httpClientAdapter = adapter;
    adapter.bodies['Bearer token-a'] = _policyAllows;
    adapter.bodies['Bearer token-b'] = _policyDenies;
    api.updateAuthToken('token-a');
  });

  ProviderContainer container() {
    final c = ProviderContainer(
      overrides: [
        apiServiceProvider.overrideWithValue(api),
        reviewerModeProvider.overrideWithValue(false),
        appLifecycleProvider.overrideWithValue(lifecycle),
        primaryAccountKindProvider.overrideWithValue(
          PrimaryAccountKind.openWebUi,
        ),
        authTokenProvider3.overrideWithValue('token-a'),
        backendConfigProvider.overrideWith(() => config),
        isOnlineProvider.overrideWith((ref) => ref.watch(_onlineProvider)),
        activeServerProvider.overrideWith((ref) async => api.serverConfig),
        isAuthenticatedProvider2.overrideWithValue(true),
        selectedTerminalIdProvider.overrideWithValue(null),
        currentUserProvider2.overrideWith((ref) => ref.watch(_accountProvider)),
        openWebUiAuthSessionEpochProvider.overrideWith(
          (ref) => ref.watch(_epochProvider),
        ),
        selectedModelProvider.overrideWithValue(
          const Model(id: 'tide', name: 'Tide'),
        ),
        authNavigationStateProvider.overrideWithValue(
          AuthNavigationState.authenticated,
        ),
      ],
    );
    addTearDown(c.dispose);
    c.listen(userPermissionsProvider, (_, _) {});
    c.listen(openWebUiChatSettingsAccessProvider, (_, _) {});
    return c;
  }

  /// B signs in on the same server: same API object, a new token, account and
  /// session.
  void switchToB(ProviderContainer c) {
    api.updateAuthToken('token-b');
    c.read(_accountProvider.notifier).signInAs(_accountB);
    c.read(_epochProvider.notifier).rotate();
  }

  test(
    'a switched account on the same API reads its own permissions',
    () async {
      final c = container();
      final a = await c.read(userPermissionsProvider.future);
      expect((a['chat'] as Map)['controls'], true);

      switchToB(c);

      final b = await c.read(userPermissionsProvider.future);
      expect((b['chat'] as Map)['controls'], false);
      expect(adapter.bearers, ['Bearer token-a', 'Bearer token-b']);
    },
  );

  test(
    'chat settings access comes from the shared read, not a second request',
    () async {
      final c = container();

      final access = await c.read(openWebUiChatSettingsAccessProvider.future);
      await c.read(userPermissionsProvider.future);

      expect(access.canEditAnything, isTrue);
      expect(adapter.calls, 1);

      switchToB(c);

      final next = await c.read(openWebUiChatSettingsAccessProvider.future);
      expect(next.canEditAnything, isFalse);
      expect(adapter.bearers, ['Bearer token-a', 'Bearer token-b']);
    },
  );

  test('a late answer for the previous account is never the next one\'s '
      'policy', () async {
    adapter.gates['Bearer token-a'] = Completer<void>();
    final c = container();
    final lateA = c.read(userPermissionsProvider.future);
    final lateAccessA = c.read(openWebUiChatSettingsAccessProvider.future);
    await adapter.arrival('Bearer token-a');

    // B signs in while A's request is still on the wire.
    switchToB(c);
    final b = await c.read(userPermissionsProvider.future);
    expect((b['chat'] as Map)['controls'], false);

    // Now A's answer ("allowed") finally arrives.
    adapter.gates['Bearer token-a']!.complete();
    final settledA = await lateA.then<Map<String, dynamic>?>(
      (value) => value,
      onError: (Object _) => null,
    );
    final settledAccessA = await lateAccessA;

    // Whatever A's own future became, it did not carry A's policy to B...
    expect((settledA?['chat'] as Map?)?['controls'], isNot(true));
    expect(settledAccessA.canEditAnything, isFalse);
    // ...and B's provider state is still B's.
    final current = c.read(userPermissionsProvider).requireValue;
    expect((current['chat'] as Map)['controls'], false);
    expect(
      (await c.read(openWebUiChatSettingsAccessProvider.future))
          .canEditAnything,
      isFalse,
    );
  });

  test(
    'the same user signing back in reads again under the new session',
    () async {
      final c = container();
      expect(
        (await c.read(openWebUiChatSettingsAccessProvider.future))
            .canEditAnything,
        isTrue,
      );

      // Same account, same API: only the token (and so the session) is new, and
      // the server now answers differently for it.
      adapter.bodies['Bearer token-a2'] = _policyDenies;
      api.updateAuthToken('token-a2');
      c.read(_epochProvider.notifier).rotate();

      final perms = await c.read(userPermissionsProvider.future);
      expect((perms['chat'] as Map)['controls'], false);
      expect(
        (await c.read(openWebUiChatSettingsAccessProvider.future))
            .canEditAnything,
        isFalse,
      );
      expect(adapter.bearers, ['Bearer token-a', 'Bearer token-a2']);
    },
  );

  test('a read prepared before the token rotated is refused at dispatch, '
      'not sent as the next account', () async {
    final c = container();

    // Built under A's token, but the token changes before the request is
    // dispatched: the request carries A's frozen snapshot and is refused.
    final prepared = c.read(userPermissionsProvider.future);
    api.updateAuthToken('token-b');

    await expectLater(prepared, throwsA(isA<DioException>()));
    expect(adapter.calls, 0);
  });

  group('what one account has switched off is not hidden from the next', () {
    List<bool> offered(ProviderContainer c) => [
      c.read(imageGenerationAvailableProvider),
      c.read(openWebUiImageGenerationSwitchedOnProvider),
      c.read(dictationAllowedProvider),
      c.read(voiceCallAllowedProvider),
      c.read(webSearchAvailableProvider),
      c.read(openWebUiWebSearchSwitchedOnProvider),
    ];
    const none = [false, false, false, false, false, false];
    const all = [true, true, true, true, true, true];

    Future<ProviderContainer> accountA() async {
      adapter.bodies['Bearer token-a'] = _allOff;
      final c = container();
      await c.read(userPermissionsProvider.future);
      expect(offered(c), none);
      return c;
    }

    test('while its own permissions are read, nor when they fail', () async {
      final c = await accountA();
      final gate = adapter.gates['Bearer token-b'] = Completer<void>();
      adapter.failing.add('Bearer token-b');
      switchToB(c);
      expect(offered(c), all);
      await adapter.arrival('Bearer token-b');
      expect(offered(c), all);

      gate.complete();
      await expectLater(
        c.read(userPermissionsProvider.future),
        throwsA(isA<DioException>()),
      );
      expect(offered(c), all);
    });

    // An account change invalidates the permissions, before or after the
    // account itself changes.
    for (final first in [true, false]) {
      test('though they are read again by hand '
          '${first ? 'before' : 'after'} the change', () async {
        final c = await accountA();
        final gate = adapter.gates['Bearer token-b'] = Completer<void>();
        if (first) c.invalidate(userPermissionsProvider);
        switchToB(c);
        if (!first) c.invalidate(userPermissionsProvider);
        expect(offered(c), all);
        await adapter.arrival('Bearer token-b');
        expect(offered(c), all);
        gate.complete();
        await c.read(userPermissionsProvider.future);
      });
    }

    test('nor what its server switched off while that is read again', () async {
      config = _Config(picturesAndSearch: false);
      final c = container();
      await c.read(activeServerProvider.future);
      await c.read(backendConfigProvider.future);
      await c.read(userPermissionsProvider.future);
      const switchedOff = [false, false, true, true, false, false];
      expect(offered(c), switchedOff);
      c.invalidate(backendConfigProvider);
      expect(offered(c), all);
      config.answer();
      await c.read(backendConfigProvider.future);
      expect(offered(c), switchedOff);
    });

    test('but stays hidden from it while its permissions are read again, and '
        'when that fails', () async {
      final c = await accountA();
      final gate = adapter.gates['Bearer token-a'] = Completer<void>();
      adapter.failing.add('Bearer token-a');
      c.invalidate(userPermissionsProvider);
      expect(offered(c), none);
      gate.complete();
      await expectLater(
        c.read(userPermissionsProvider.future),
        throwsA(isA<DioException>()),
      );
      expect(offered(c), none);
    });

    test('and its own answer then counts', () async {
      final c = await accountA();
      adapter.bodies['Bearer token-b'] = _allOff;
      switchToB(c);
      expect(offered(c), all);
      await c.read(userPermissionsProvider.future);
      expect(offered(c), none);
    });

    for (final allowed in [true, false]) {
      test('a call from outside waits for the answer that '
          '${allowed ? 'allows' : 'refuses'} it', () async {
        final c = await accountA();
        adapter.bodies['Bearer token-b'] = {
          'chat': {'call': allowed},
        };
        final gate = adapter.gates['Bearer token-b'] = Completer<void>();
        switchToB(c);
        var answered = false;
        final call = c.read(_resolvedCall.future).whenComplete(() {
          answered = true;
        });
        await adapter.arrival('Bearer token-b');
        await pumpEventQueue();
        expect(answered, isFalse);
        gate.complete();
        expect((await call).canStart, allowed);
      });
    }
  });

  group('what one account was granted is not the next one\'s', () {
    Map<String, bool> granted(ProviderContainer c) => {
      'code interpreter': c.read(codeInterpreterBlockProvider) == null,
      'scheduled tasks': c.read(automationsAvailableProvider),
      'calendar': c.read(calendarAvailableProvider),
      'webhooks': c.read(notificationTargetsAvailableProvider),
      'personal connections':
          c.read(personalConnectionsAccessProvider).block == null,
      'only temporary chats': c.read(temporaryChatEnforcedProvider),
    };
    final grants = isA<Map<String, bool>>().having(
      (it) => it.values.toSet(),
      'all granted',
      {true},
    );
    final waits = isA<Map<String, bool>>().having(
      (it) => it.values.toSet(),
      'all still unknown',
      {false},
    );

    test('but stays its own while its permissions are read again', () async {
      adapter.bodies['Bearer token-a'] = _allGranted;
      final c = container();
      await c.read(backendConfigProvider.future);
      await c.read(userPermissionsProvider.future);
      expect(granted(c), grants);
      adapter.gates['Bearer token-a'] = Completer<void>();
      c.invalidate(userPermissionsProvider);
      expect(granted(c), grants);
    });

    for (final first in [true, false]) {
      test('while its permissions are read again by hand '
          '${first ? 'before' : 'after'} the change', () async {
        adapter.bodies['Bearer token-a'] = _allGranted;
        adapter.bodies['Bearer token-b'] = _allGranted;
        final c = container();
        await c.read(backendConfigProvider.future);
        await c.read(userPermissionsProvider.future);
        expect(granted(c), grants);

        final gate = adapter.gates['Bearer token-b'] = Completer<void>();
        if (first) c.invalidate(userPermissionsProvider);
        switchToB(c);
        if (!first) c.invalidate(userPermissionsProvider);
        expect(granted(c), waits);
        await adapter.arrival('Bearer token-b');
        expect(granted(c), waits);
        gate.complete();
        await c.read(userPermissionsProvider.future);
        expect(granted(c), grants);
      });
    }
  });

  group('read again during a session', () {
    const a = 'Bearer token-a';

    /// The app was away for [minutes] and is back.
    Future<void> backAfter(num minutes) async {
      lifecycle.emit(AppLifecyclePhase.paused);
      await Future<void>.delayed(Duration(seconds: (minutes * 60).round()));
      lifecycle.emit(AppLifecyclePhase.resumed);
      await Future<void>.delayed(const Duration(seconds: 1));
    }

    /// What a reader of the permissions sees from now on.
    List<AsyncValue<Object?>> seen(ProviderContainer c) {
      final values = <AsyncValue<Object?>>[];
      c.listen<AsyncValue<Object?>>(
        userPermissionsProvider,
        (_, next) => values.add(next),
      );
      return values;
    }

    Future<ProviderContainer> signedIn() async {
      final c = container();
      c.listen(accountPermissionsProvider, (_, _) {});
      await c.read(userPermissionsProvider.future);
      return c;
    }

    test(
      'a change is there once the app is back, and nothing loads or is '
      'told twice',
      () => onFakeTime(() async {
        final c = await signedIn();
        final values = seen(c);

        await backAfter(3);
        expect(adapter.calls, 2);
        expect(values, isEmpty, reason: 'the same answer');

        adapter.bodies[a] = _allGranted;
        await backAfter(1);
        expect(adapter.calls, 2, reason: 'read a minute ago');

        final gate = adapter.gates[a] = Completer<void>();
        await backAfter(2);
        expect(adapter.calls, 3);
        expect(values, isEmpty);
        expect(c.read(accountPermissionsProvider), _policyAllows);
        gate.complete();
        await pumpEventQueue();
        expect(values.single.isLoading, isFalse);
        expect(values.single.value, _allGranted);
        expect(c.read(accountPermissionsProvider), _allGranted);
        expect(c.read(temporaryChatEnforcedProvider), isTrue);
      }),
    );

    test(
      'a read that fails keeps the answer, and the next return asks '
      'again',
      () => onFakeTime(() async {
        final c = await signedIn();
        final values = seen(c);
        adapter
          ..bodies[a] = _allGranted
          ..failing.add(a);
        await backAfter(3);
        expect(adapter.calls, 2);
        expect(values, isEmpty);

        adapter.failing.clear();
        await backAfter(0);
        expect(values.single.value, _allGranted);
      }),
    );

    test(
      'the server\'s settings are read with them, also where that fails',
      () => onFakeTime(() async {
        final c = await signedIn();
        await c.read(backendConfigProvider.future);
        await backAfter(1);
        expect(config.refreshes, 0, reason: 'read a minute ago');
        await backAfter(3);
        expect(config.refreshes, 1);

        c.listen(isOnlineProvider, (_, _) {});
        c.read(_onlineProvider.notifier).set(online: false);
        await Future<void>.delayed(const Duration(minutes: 1));
        c.read(_onlineProvider.notifier).set(online: true);
        await Future<void>.delayed(const Duration(seconds: 1));
        expect(config.refreshes, 2, reason: 'however short it was gone');

        adapter.failing.add(a);
        readOffersAgain(c);
        await pumpEventQueue();
        expect(config.refreshes, 3);
        expect(adapter.calls, 4);
      }),
    );

    test(
      'the server saying so is not held back, also while a read runs',
      () => onFakeTime(() async {
        final c = await signedIn();
        final rereads = c.read(userPermissionsRereadsProvider);
        final gate = adapter.gates[a] = Completer<void>();
        final first = rereads.changed();
        await pumpEventQueue();
        expect(adapter.calls, 2);
        var told = false;
        final second = rereads.changed().whenComplete(() => told = true);
        unawaited(rereads.mayHaveChanged());
        final next = adapter.gates[a] = Completer<void>();
        gate.complete();
        await pumpEventQueue();
        expect(adapter.calls, 3);
        expect(told, isFalse, reason: 'its own read is still out');

        adapter.bodies[a] = _allGranted;
        next.complete();
        await second;
        expect(c.read(accountPermissionsProvider), _allGranted);
        await first;
        expect(adapter.calls, 3);
      }),
    );

    test(
      'an answer for the account before is dropped',
      () => onFakeTime(() async {
        final c = await signedIn();
        adapter.bodies[a] = _allGranted;
        final gate = adapter.gates[a] = Completer<void>();
        final late = c.read(userPermissionsRereadsProvider).changed();
        await pumpEventQueue();
        expect(adapter.calls, 2);
        switchToB(c);
        await c.read(userPermissionsProvider.future);
        final values = seen(c);
        gate.complete();
        await late;
        await pumpEventQueue();
        expect(values, isEmpty);
        expect(c.read(accountPermissionsProvider), _policyDenies);
      }),
    );

    test(
      'memories and the workspace follow, with no request of their own',
      () => onFakeTime(() async {
        final c = await signedIn();
        await c.read(activeServerProvider.future);
        c.listen(memoriesPermittedProvider, (_, _) {});
        c.listen(workspaceCapabilitiesProvider, (_, _) {});
        expect(await c.read(memoriesPermittedProvider.future), isTrue);
        Future<bool> prompts() async =>
            (await c.read(workspaceCapabilitiesProvider.future)).prompts.manage;
        expect(await prompts(), isFalse);

        adapter.bodies[a] = const {
          'features': {'memories': false},
          'workspace': {'prompts': true},
        };
        await c.read(userPermissionsRereadsProvider).changed();
        expect(await c.read(memoriesPermittedProvider.future), isFalse);
        expect(await prompts(), isTrue);
        expect(adapter.calls, 2);
      }),
    );

    test(
      'a workspace whose first read failed is there once a retry gets '
      'through',
      () => onFakeTime(() async {
        adapter
          ..failing.add(a)
          ..bodies[a] = const {
            'workspace': {'prompts': true},
          };
        final c = container();
        await c.read(activeServerProvider.future);
        c.listen(workspaceCapabilitiesProvider, (_, _) {});
        await pumpEventQueue();
        expect(c.read(workspaceCapabilitiesProvider).hasError, isTrue);

        adapter.failing.clear();
        await Future<void>.delayed(const Duration(minutes: 1));
        expect(
          c.read(workspaceCapabilitiesProvider).value?.prompts.manage,
          isTrue,
        );
      }),
    );

    test(
      'the return to the app reads what the account that took over could '
      'not',
      () => onFakeTime(() async {
        final c = await signedIn();
        adapter.failing.add('Bearer token-b');
        switchToB(c);
        await c
            .read(userPermissionsProvider.future)
            .then<void>((_) {}, onError: (_) {});
        adapter.failing.clear();
        await backAfter(1);
        expect(c.read(accountPermissionsProvider), _policyDenies);
      }),
    );

    test(
      'so does the return after a change that could not be read',
      () => onFakeTime(() async {
        final c = await signedIn();
        adapter
          ..bodies[a] = _allGranted
          ..failing.add(a);
        await c.read(userPermissionsRereadsProvider).changed();
        adapter.failing.clear();
        await backAfter(1);
        expect(c.read(accountPermissionsProvider), _allGranted);
      }),
    );

    test(
      'a read for the account before that fails late leaves the time of '
      'the next one\'s answer',
      () => onFakeTime(() async {
        final c = await signedIn();
        final gate = adapter.gates[a] = Completer<void>();
        adapter.failing.add(a);
        final late = c.read(userPermissionsRereadsProvider).changed();
        await pumpEventQueue();
        switchToB(c);
        await c.read(userPermissionsProvider.future);
        gate.complete();
        await late;
        final calls = adapter.calls;
        await backAfter(1);
        expect(adapter.calls, calls);
      }),
    );
  });

  group('kept on the device', () {
    const a = 'Bearer token-a';
    setUp(() => PreferencesStore.debugOverride(InMemoryKeyValueStore()));
    tearDown(PreferencesStore.debugReset);

    /// The rows an account has only when it is granted them.
    List<bool> rows(ProviderContainer c) => [
      c.read(calendarAvailableProvider),
      c.read(automationsAvailableProvider),
      c.read(notificationTargetsAvailableProvider),
      c.read(workspaceCapabilitiesProvider).asData?.value.prompts.manage ??
          false,
    ];

    /// The app is started and hears what [body] says, and is started again
    /// while the server fails.
    Future<ProviderContainer> startedAgain(Map<String, dynamic> body) async {
      adapter.bodies[a] = body;
      final before = container();
      await before.read(userPermissionsProvider.future);
      before.dispose();
      adapter.failing.add(a);
      config = _Config();
      final c = container();
      await c.read(backendConfigProvider.future);
      await c.read(activeServerProvider.future);
      return c;
    }

    test('what was offered stays through a start without the server, until it '
        'says otherwise', () async {
      final gate = Completer<void>();
      final starting = startedAgain(const {
        ..._allGranted,
        'workspace': {'prompts': true},
      });
      await adapter.arrival(a);
      adapter.gates[a] = gate;
      final c = await starting;
      expect(rows(c), everyElement(isTrue));
      expect(accountPermissionsSaid(c.read), isFalse);
      gate.complete();
      await pumpEventQueue();
      expect(c.read(userPermissionsProvider).hasError, isTrue);
      expect(rows(c), everyElement(isTrue));

      adapter
        ..failing.clear()
        ..bodies[a] = const {};
      await c.read(userPermissionsRereadsProvider).mayHaveChanged();
      expect(rows(c), everyElement(isFalse));
      expect(accountPermissionsSaid(c.read), isTrue);

      // Signed in once more, it is the newer word that counts.
      adapter.failing.add(a);
      c.read(_epochProvider.notifier).rotate();
      expect(accountPermissionsSaid(c.read), isFalse);
      expect(rows(c), everyElement(isFalse));
    });

    test('gives way to the first answer after the start', () async {
      adapter.bodies[a] = const {
        ..._allGranted,
        'workspace': {'prompts': true},
      };
      final before = container();
      await before.read(userPermissionsProvider.future);
      before.dispose();
      adapter.bodies[a] = const {
        'features': {'memories': false},
      };
      final gate = adapter.gates[a] = Completer<void>();
      config = _Config();
      final c = container();
      await c.read(backendConfigProvider.future);
      await c.read(activeServerProvider.future);
      for (final shown in [
        workspaceCapabilitiesProvider,
        memoriesPermittedProvider,
      ]) {
        c.listen(shown, (_, _) {});
      }
      expect(rows(c), everyElement(isTrue));
      expect(c.read(memoriesPermittedProvider).value, isTrue);
      gate.complete();
      await pumpEventQueue();
      expect(rows(c), everyElement(isFalse));
      expect(c.read(memoriesPermittedProvider).value, isFalse);
    });

    test('breaks nothing where no client can be made, or one that names no '
        'server', () async {
      ProviderContainer withClient(ApiService Function() client) {
        final c = ProviderContainer(
          overrides: [
            apiServiceProvider.overrideWith((ref) => client()),
            currentUserProvider2.overrideWithValue(_accountA),
            openWebUiAuthSessionEpochProvider.overrideWith((ref) => 1),
          ],
        );
        addTearDown(c.dispose);
        return c;
      }

      final none = withClient(() => throw StateError('no server'));
      expect(none.read(accountPermissionsProvider), isNull);
      final nameless = withClient(() => _Nameless(api));
      expect(nameless.read(accountPermissionsProvider), isNull);
      expect(
        await nameless.read(userPermissionsProvider.future),
        _policyDenies,
      );
      expect(nameless.read(accountPermissionsProvider), _policyDenies);
    });

    test('is nobody else\'s, and goes with the account', () async {
      final c = await startedAgain(_allGranted);
      expect(c.read(accountPermissionsProvider), _allGranted);
      adapter.failing.add('Bearer token-b');
      switchToB(c);
      expect(c.read(accountPermissionsProvider), isNull);
      c.dispose();

      await clearOpenWebUiAccountPreferences('same-server');
      config = _Config();
      expect(container().read(accountPermissionsProvider), isNull);
    });

    for (final (name, before, may) in [
      ('what was never said', null, true),
      ('a yes from before', true, true),
      ('a no from before', false, false),
    ]) {
      fakeTimeTest('sharing goes by $name when there is no answer in time', () async {
        final c = before == null
            ? container()
            : await startedAgain({
                'chat': {'share': before},
              });
        adapter.gates[a] = Completer<void>();
        c.invalidate(userPermissionsProvider);
        final state = await lookUpChatShareLink(
          c,
          Conversation(
            id: 'chat-1',
            title: 'Tides',
            createdAt: DateTime(2026),
            updatedAt: DateTime(2026),
          ),
          askServer: false,
        );
        expect(state.canPublish, may);
      });
    }

    test(
      'a no that failed to be read again is asked for before it is told',
      () async {
        final c = await startedAgain(const {
          'chat': {'share': false},
        });
        await pumpEventQueue();
        expect(c.read(openWebUiChatActionOfferedProvider('share')), isFalse);
        adapter
          ..failing.clear()
          ..bodies[a] = const {
            'chat': {'share': true},
          };
        final share = openWebUiChatActionAllowedProvider('share');
        expect(await allowedNow(c.read, share), isTrue);
      },
    );
  });

  group('a failed read is not a successful empty answer', () {
    test(
      'it surfaces as an error and chat settings access fails closed',
      () async {
        adapter.failing.add('Bearer token-a');
        final c = container();

        await expectLater(
          c.read(userPermissionsProvider.future),
          throwsA(isA<DioException>()),
        );
        final access = await c.read(openWebUiChatSettingsAccessProvider.future);
        expect(access.canEditSystemPrompt, isFalse);
        expect(access.canEditParameters, isFalse);
      },
    );

    test('an answer that is empty counts while it is read again', () async {
      adapter.bodies['Bearer token-a'] = const <String, dynamic>{};
      final c = container();
      await c.read(userPermissionsProvider.future);
      expect(c.read(accountPermissionsProvider), isEmpty);
      adapter.gates['Bearer token-a'] = Completer<void>();
      c.invalidate(userPermissionsProvider);
      expect(c.read(accountPermissionsProvider), isEmpty);
    });

    test('a successful answer that omits the flags still allows', () async {
      adapter.bodies['Bearer token-a'] = const <String, dynamic>{};
      final c = container();

      expect(await c.read(userPermissionsProvider.future), isEmpty);
      final access = await c.read(openWebUiChatSettingsAccessProvider.future);
      expect(access.canEditSystemPrompt, isTrue);
      expect(access.canEditParameters, isTrue);
    });

    test(
      'no chat action is off until the server says so, and it is asked again '
      'when the connection is back',
      () async {
        const a = 'Bearer token-a';
        final gate = adapter.gates[a] = Completer<void>();
        adapter
          ..failing.add(a)
          ..bodies[a] = const {
            'chat': {'export': false, 'import': true},
          };
        final c = container();
        final export = openWebUiChatActionAllowedProvider('export');
        c.listen(export, (_, _) {});
        final offered = <bool>[];
        c.listen(
          openWebUiChatActionOfferedProvider('export'),
          (_, allowed) => offered.add(allowed),
          fireImmediately: true,
        );
        final forPress = c.read(export.future);
        gate.complete();
        expect(await forPress, isTrue);
        expect(await c.read(openWebUiChatImportAllowedProvider.future), isTrue);
        expect(offered, everyElement(isTrue));
        expect(adapter.calls, 1);

        adapter.failing.clear();
        c.listen(isOnlineProvider, (_, _) {});
        c.read(_onlineProvider.notifier).set(online: false);
        await pumpEventQueue();
        expect(adapter.calls, 1);
        c.read(_onlineProvider.notifier).set(online: true);
        await pumpEventQueue();
        expect(adapter.calls, 2);
        expect(offered.last, isFalse);
        expect(await c.read(openWebUiChatImportAllowedProvider.future), isTrue);
      },
    );

    test('feature availability keeps its assume-available fallback', () async {
      adapter.failing.add('Bearer token-a');
      final c = container();
      await expectLater(
        c.read(userPermissionsProvider.future),
        throwsA(isA<DioException>()),
      );

      expect(c.read(imageGenerationAvailableProvider), isTrue);
    });
  });
}
