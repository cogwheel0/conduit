@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/conduit_core.dart' show InMemoryKeyValueStore;
import 'package:conduit_core/models/interface_settings.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/persistence/last_interface_settings.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/testing.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:dio/dio.dart';
import 'package:fake_async/fake_async.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

final class _Online extends Notifier<bool> {
  @override
  bool build() => true;

  set now(bool value) => state = value;
}

final _online = NotifierProvider<_Online, bool>(_Online.new);

/// A server that can't be reached while it is [away].
final class _MayBeAway implements HttpClientAdapter {
  _MayBeAway(Map<String, dynamic> initial)
    : _server = FakeUserSettingsServer(initial);

  final FakeUserSettingsServer _server;
  void Function(bool now)? reachable;
  bool _away = false;

  /// While set, it takes a request and doesn't answer.
  Completer<void>? silent;

  set away(bool value) {
    _away = value;
    reachable?.call(!value);
  }

  /// Holds back the answer to the next request for the settings, as they are then.
  Completer<void> Function()? holdNext;

  /// Only its `/api/config` can't be read.
  bool configAway = false;

  /// What it sets for every user.
  Map<String, dynamic> defaults = const {'widescreenMode': true};

  set settings(Map<String, dynamic> value) => _server.settings = value;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    await silent?.future;
    final config = options.path.endsWith('/api/config');
    if (_away || config && configAway) {
      throw DioException.connectionError(
        requestOptions: options,
        reason: 'away',
      );
    }
    if (!config) {
      final held = holdNext?.call();
      holdNext = null;
      final answer = await _server.fetch(options, requestStream, cancelFuture);
      await held?.future;
      return answer;
    }
    return ResponseBody.fromString(
      jsonEncode({
        'ui': {'default_interface_settings': defaults},
      }),
      200,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      },
    );
  }

  @override
  void close({bool force = false}) => _server.close(force: force);
}

/// `settings.interface` and `settings.setInterface` over an Open WebUI
/// account whose settings document lives in memory.
void main() {
  test('the Interface settings are read from and written to the '
      "account's ui, and every window is told", () async {
    final server = FakeUserSettingsServer(<String, dynamic>{
      'ui': <String, dynamic>{
        'theme': 'dark',
        'chatBubble': false,
        'title': <String, dynamic>{'auto': false},
      },
    });
    final api = ApiService(
      serverConfig: const ServerConfig(
        id: 'interface',
        name: 'Interface',
        url: 'https://example.test',
      ),
      workerManager: WorkerManager(),
      authToken: 'account-a',
    );
    api.dio.httpClientAdapter = server;
    final container = ProviderContainer(
      overrides: [apiServiceProvider.overrideWith((ref) => api)],
    );
    addTearDown(container.dispose);
    final events = EventBus();
    var told = 0;
    events.attach('window', (envelope) {
      if (envelope.event == ConduitEvents.settingsInterfaceChanged) told++;
    });
    final settings = CoreSettingsService(container, events: events);
    addTearDown(settings.dispose);

    final read = await settings.interface();
    check(read.available).isTrue();
    check(read.chatBubble).isFalse();
    check(read.titleAutoGenerate).isFalse();
    check(read.autoTags).isTrue();
    check(read.chatDirection).equals(ChatTextDirectionDto.auto);
    check(read.detectArtifacts).isTrue();
    await pumpEventQueue();
    check(told, because: 'the first word of the server').equals(1);

    final saved = await settings.setInterface(
      const InterfaceSettingsPatch(
        autoTags: false,
        widescreenMode: true,
        multiModelTabs: true,
        chatDirection: ChatTextDirectionDto.rightToLeft,
        responseAutoPlayback: true,
        setImageCompressionSize: true,
        imageCompressionWidth: 1024,
        detectArtifacts: false,
      ),
    );
    await pumpEventQueue();
    check(told, because: 'the change').equals(2);

    check(server.settings['ui'] as Map<String, dynamic>).deepEquals(
      <String, dynamic>{
        'theme': 'dark',
        'chatBubble': false,
        'title': <String, dynamic>{'auto': false},
        'autoTags': false,
        'widescreenMode': true,
        'displayMultiModelResponsesInTabs': true,
        'chatDirection': 'RTL',
        'responseAutoPlayback': true,
        'imageCompressionSize': <String, dynamic>{'width': 1024, 'height': ''},
        'detectArtifacts': false,
      },
    );
    check(saved.detectArtifacts).isFalse();
    check(saved.autoTags).isFalse();
    check(saved.widescreenMode).isTrue();
    check(saved.multiModelTabs).isTrue();
    check(saved.chatDirection).equals(ChatTextDirectionDto.rightToLeft);
    check(saved.imageCompressionWidth).equals(1024);
    check(saved.imageCompressionHeight).isNull();
    check(await settings.interface()).equals(saved);
  });

  test(
    'a change asked under one account is never written under the next '
    'one, even when it signs in while the server defaults are read',
    () async {
      final server = FakeUserSettingsServer(<String, dynamic>{
        'ui': <String, dynamic>{'chatBubble': true},
      })..gateFirstGet();
      final api = ApiService(
        serverConfig: const ServerConfig(
          id: 'interface',
          name: 'Interface',
          url: 'https://example.test',
        ),
        workerManager: WorkerManager(),
        authToken: 'account-a',
      );
      api.dio.httpClientAdapter = server;
      final container = ProviderContainer(
        overrides: [apiServiceProvider.overrideWith((ref) => api)],
      );
      addTearDown(container.dispose);
      final settings = CoreSettingsService(container);

      final change = settings.setInterface(
        const InterfaceSettingsPatch(chatBubble: false),
      );
      await server.firstGetEntered.future;
      api.updateAuthToken('account-b');
      server.releaseFirstGet.complete();

      await check(change).throws<Object>();
      check(server.log.where((r) => r.method == 'POST')).isEmpty();
      check(server.settings['ui'] as Map<String, dynamic>)
          .deepEquals(<String, dynamic>{'chatBubble': true});
    },
  );

  test('two quick changes are saved in the order they were made', () {
    fakeAsync((async) {
      final server = FakeUserSettingsServer(<String, dynamic>{
        'ui': <String, dynamic>{'chatBubble': true},
      })..gateFirstGet();
      final api = ApiService(
        serverConfig: const ServerConfig(
          id: 'interface',
          name: 'Interface',
          url: 'https://example.test',
        ),
        workerManager: WorkerManager(),
        authToken: 'account-a',
      );
      api.dio.httpClientAdapter = server;
      final container = ProviderContainer(
        overrides: [apiServiceProvider.overrideWith((ref) => api)],
      );
      addTearDown(container.dispose);
      final settings = CoreSettingsService(container);
      final saved = <bool>[];

      settings
          .setInterface(const InterfaceSettingsPatch(chatBubble: false))
          .then((s) => saved.add(s.chatBubble));
      async.elapse(Duration.zero);
      check(server.firstGetEntered.isCompleted).isTrue();
      settings
          .setInterface(const InterfaceSettingsPatch(chatBubble: true))
          .then((s) => saved.add(s.chatBubble));
      async.elapse(Duration.zero);
      // The second change asks nothing while the first is still reading.
      check(server.log).length.equals(1);

      server.releaseFirstGet.complete();
      async.elapse(Duration.zero);

      check(saved).deepEquals(<bool>[false, true]);
      check((server.settings['ui'] as Map)['chatBubble']).equals(true);
    });
  });

  test('the last known settings hold until the server answers, of each '
      'account its own', () async {
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    addTearDown(PreferencesStore.debugReset);
    final server = _MayBeAway(<String, dynamic>{
      'ui': <String, dynamic>{
        'chatBubble': false,
        'responseAutoPlayback': true,
        'responseAutoCopy': true,
        'speechAutoSend': true,
      },
    });
    // What acts by itself waits for the server's word.
    void acts(InterfaceSettingsDto settings, bool on) => check([
      settings.responseAutoPlayback,
      settings.responseAutoCopy,
      settings.speechAutoSend,
    ]).every((it) => it.equals(on));
    void Function()? onTold;
    CoreSettingsService start(String account) {
      final api = ApiService(
        serverConfig: ServerConfig(
          id: account,
          name: 'Interface',
          url: 'https://example.test',
        ),
        workerManager: WorkerManager(),
        authToken: 'account-a',
      );
      api.dio.httpClientAdapter = server;
      final container = ProviderContainer(
        overrides: [
          apiServiceProvider.overrideWith((ref) => api),
          isOnlineProvider.overrideWith((ref) => ref.watch(_online)),
        ],
      );
      addTearDown(container.dispose);
      // As the host holds it.
      container.listen(isOnlineProvider, (_, _) {});
      server.reachable = (now) => container.read(_online.notifier).now = now;
      final events = EventBus();
      events.attach('window', (_) => onTold?.call());
      final settings = CoreSettingsService(container, events: events);
      addTearDown(settings.dispose);
      return settings;
    }

    acts(await start('harbour').interface(), true);
    // Its defaults can't be read: the account's own settings count all the same.
    server
      ..settings = <String, dynamic>{
        'ui': <String, dynamic>{
          'chatBubble': false,
          'showUsername': true,
          'responseAutoCopy': true,
          'responseAutoPlayback': true,
          'speechAutoSend': true,
        },
      }
      ..configAway = true;
    final half = start('harbour');
    final changed = Completer<void>();
    onTold = () {
      if (!changed.isCompleted) changed.complete();
    };
    await half.interface();
    await changed.future;
    final own = await half.interface();
    check(own.showUsername).isTrue();
    check(own.widescreenMode).isTrue();
    acts(own, true);
    server
      ..configAway = false
      ..away = true;
    final settings = start('harbour');
    final kept = await settings.interface();
    check(kept.available).isTrue();
    check(kept.chatBubble).isFalse();
    check(kept.widescreenMode).isTrue();
    acts(kept, false);
    check(kept.keptOnly).isTrue();
    check((await half.interface()).keptOnly).isFalse();
    // Said in this run, it holds.
    acts(await half.interface(), true);
    await check(start('orchard').interface()).throws<DioException>();

    // As a window does: asked at first, and at each word of a change.
    final again = start('harbour');
    final shown = <bool>[];
    final bubbles = Completer<void>();
    Future<void> ask() async {
      shown.add((await again.interface()).chatBubble);
      if (shown.last && !bubbles.isCompleted) bubbles.complete();
    }

    onTold = () => unawaited(ask());
    await ask();
    server.away = true;
    await pumpEventQueue();
    check(shown).deepEquals([false]);
    // Changed on the web meanwhile.
    server.settings = <String, dynamic>{
      'ui': <String, dynamic>{'chatBubble': true},
    };
    server.away = false;
    await bubbles.future;
    final asked = shown.length;
    await ask();
    await pumpEventQueue();
    check(shown.length, because: 'nothing new').equals(asked + 1);
    // Away once more: what it said in this run is there at once, however long it
    // takes, and a change comes when it is back.
    server.silent = Completer<void>();
    await ask();
    check(shown).last.isTrue();
    server.away = true;
    server.silent!.complete();
    server.silent = null;
    await pumpEventQueue();
    server.settings = <String, dynamic>{
      'ui': <String, dynamic>{'chatBubble': false},
    };
    final off = Completer<void>();
    onTold = () => unawaited(
      ask().then((_) {
        if (!shown.last && !off.isCompleted) off.complete();
      }),
    );
    server.away = false;
    await off.future;
  });

  test('a window hears that the server has answered in this run, also where '
      'nothing changed', () async {
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    addTearDown(PreferencesStore.debugReset);
    await keepInterfaceSettings('harbour', const InterfaceSettings());
    final server = _MayBeAway(const {'ui': <String, dynamic>{}})
      ..defaults = const {}
      ..away = true;
    final api = ApiService(
      serverConfig: const ServerConfig(
        id: 'harbour',
        name: 'Interface',
        url: 'https://example.test',
      ),
      workerManager: WorkerManager(),
      authToken: 'account-a',
    );
    api.dio.httpClientAdapter = server;
    final container = ProviderContainer(
      overrides: [apiServiceProvider.overrideWith((ref) => api)],
    );
    addTearDown(container.dispose);
    final events = EventBus();
    final settings = CoreSettingsService(container, events: events);
    addTearDown(settings.dispose);
    var told = 0;
    final heard = Completer<void>();
    events.attach('window', (_) {
      if (told++ == 0) heard.complete();
    });

    final kept = await settings.interface();
    await pumpEventQueue();
    check(kept.keptOnly).isTrue();
    check(told).equals(0);

    server.away = false;
    check((await settings.interface()).keptOnly).isTrue();
    await heard.future;
    check(await settings.interface()).equals(kept.copyWith(keptOnly: false));
    await pumpEventQueue();
    check(told, because: 'once').equals(1);
  });

  group('what was asked for last holds:', () {
    late _MayBeAway server;
    late CoreSettingsService settings;
    late List<bool> shown;

    void bubble(bool on) => server.settings = <String, dynamic>{
      'ui': <String, dynamic>{'chatBubble': on},
    };

    setUp(() {
      PreferencesStore.debugOverride(InMemoryKeyValueStore());
      addTearDown(PreferencesStore.debugReset);
      server = _MayBeAway(const {});
      bubble(false);
      final api = ApiService(
        serverConfig: const ServerConfig(
          id: 'harbour',
          name: 'Interface',
          url: 'https://example.test',
        ),
        workerManager: WorkerManager(),
        authToken: 'account-a',
      );
      api.dio.httpClientAdapter = server;
      final container = ProviderContainer(
        overrides: [apiServiceProvider.overrideWith((ref) => api)],
      );
      addTearDown(container.dispose);
      final events = EventBus();
      settings = CoreSettingsService(container, events: events);
      addTearDown(settings.dispose);
      shown = [];
      // As a window does at each word of a change.
      events.attach('window', (_) async {
        shown.add((await settings.interface()).chatBubble);
      });
    });

    /// Begins a read whose answer is on its way until the result is completed.
    Future<Completer<void>> begin() async {
      final (asked, answer) = (Completer<void>(), Completer<void>());
      server.holdNext = () {
        asked.complete();
        return answer;
      };
      unawaited(settings.interface());
      await asked.future;
      await pumpEventQueue();
      return answer;
    }

    test('a change, over a read from before it', () async {
      await settings.interface();
      final read = await begin();
      await settings.setInterface(
        const InterfaceSettingsPatch(chatBubble: true),
      );
      server.away = true;
      read.complete();
      await pumpEventQueue();
      check((await settings.interface()).chatBubble).isTrue();
      check(shown).last.isTrue();
      check(lastInterfaceSettings('harbour')![InterfaceSwitch.chatBubble])
          .isTrue();
    });

    for (final crossed in [false, true]) {
      test('the later of two reads, ${crossed ? 'also if it ends first' : 'back '
              'to what was there'}', () async {
        await settings.interface();
        await pumpEventQueue();
        bubble(true);
        final first = await begin();
        bubble(false);
        final second = await begin();
        server.away = true;
        for (final read in crossed ? [second, first] : [first, second]) {
          read.complete();
          await pumpEventQueue();
        }
        check((await settings.interface()).chatBubble).isFalse();
        check(shown).last.isFalse();
        check(lastInterfaceSettings('harbour')![InterfaceSwitch.chatBubble])
            .isFalse();
      });
    }

    test('also where the server\'s defaults were never read', () async {
      server.configAway = true;
      check((await settings.interface()).chatBubble).isFalse();
      await settings.setInterface(
        const InterfaceSettingsPatch(chatBubble: true),
      );
      server.away = true;
      check((await settings.interface()).chatBubble).isTrue();
      check(lastInterfaceSettings('harbour')).isNull();
    });
  });

  test('without an Open WebUI account they do not apply, and a change is '
      'refused', () async {
    final container = ProviderContainer(
      overrides: [apiServiceProvider.overrideWith((ref) => null)],
    );
    addTearDown(container.dispose);
    final settings = CoreSettingsService(container);

    check((await settings.interface()).available).isFalse();
    await check(
      settings.setInterface(const InterfaceSettingsPatch(autoTags: false)),
    ).throws<RpcError>(
      (e) => e
          .has((e) => e.code, 'code')
          .equals(ConduitErrorCodes.unauthenticated),
    );
  });
}
