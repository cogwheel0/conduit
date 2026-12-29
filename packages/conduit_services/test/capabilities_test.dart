@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:conduit_core/admin/openwebui_admin_access.dart';
import 'package:conduit_core/features/automations/providers/automation_providers.dart';
import 'package:conduit_core/features/artifacts/saved_artifacts.dart';
import 'package:conduit_core/features/calendar/providers/calendar_providers.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show codeInterpreterAvailableProvider, directChatsReachOpenWebUiProvider;
import 'package:conduit_core/features/chat/services/code_execution.dart'
    show codeExecutionAvailableProvider;
import 'package:conduit_core/features/direct_connections/providers/direct_connection_providers.dart'
    show appleOnDeviceEnabledProvider, applePccPlatformSupportedProvider;
import 'package:conduit_core/features/librechat/models/librechat_capabilities.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart';
import 'package:conduit_core/features/navigation/models/account_features.dart';
import 'package:conduit_core/features/navigation/models/sidebar_navigation_model.dart';
import 'package:conduit_core/features/navigation/providers/account_features_provider.dart';
import 'package:conduit_core/features/navigation/providers/sidebar_availability_provider.dart';
import 'package:conduit_core/features/notifications/providers/notification_target_providers.dart';
import 'package:conduit_core/features/tether/tether_devices.dart';
import 'package:conduit_core/features/workspace/models/workspace_capabilities.dart';
import 'package:conduit_core/features/workspace/providers/workspace_capabilities_provider.dart';
import 'package:conduit_core/models/backend_config.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import 'support/fake_hermes_server.dart';
import 'support/core.dart';

/// `system.capabilities` follows the account, and `capabilities.changed`
/// says when it moved.
void main() {
  final fixture = jsonDecode(
    File('../conduit_core/test/fixtures/account_capabilities.json')
        .readAsStringSync(),
  ) as Map<String, dynamic>;
  for (final row in (fixture['cases'] as List).cast<Map<String, dynamic>>()) {
    test(row['case'] as String, () async {
      final inputs = (row['inputs'] as List? ?? []).cast<String>();
      final on = inputs.contains;
      final libre = row['libreChat'] as Map<String, dynamic>?;
      final config = row['config'] as Map<String, dynamic>?;
      final container = ProviderContainer(
        overrides: [
          primaryAccountKindProvider.overrideWithValue(
            libre == null
                ? PrimaryAccountKind.openWebUi
                : PrimaryAccountKind.libreChat,
          ),
          openWebUiAccountAvailableProvider.overrideWithValue(on('openWebUi')),
          activeServerProvider.overrideWith(
            (ref) async => !on('openWebUi')
                ? null
                : const ServerConfig(
                    id: 'active',
                    name: 'Active',
                    url: 'https://active.invalid',
                  ),
          ),
          backendConfigProvider.overrideWith(
            () =>
                _Config(config == null ? null : BackendConfig.fromJson(config)),
          ),
          sidebarTabAvailabilityProvider.overrideWithValue(
            SidebarTabAvailability(
              hasOpenWebUi: on('openWebUi'),
              hermesOnly: on('hermesOnly'),
              hermesEnabled: on('hermes'),
              notesEnabled: on('notes'),
              terminalEnabled: on('terminal'),
              channelsEnabled: on('channels'),
            ),
          ),
          appSettingsProvider.overrideWithValue(
            AppSettings(advancedFeaturesEnabled: on('advanced')),
          ),
          foldersAvailableProvider.overrideWithValue(on('folders')),
          calendarAvailableProvider.overrideWithValue(on('calendar')),
          artifactsAvailableProvider.overrideWithValue(on('artifacts')),
          automationsAvailableProvider.overrideWithValue(on('automations')),
          notificationTargetsAvailableProvider.overrideWithValue(
            on('webhooks'),
          ),
          memoriesPermittedProvider.overrideWith((ref) async => on('memories')),
          codeInterpreterAvailableProvider.overrideWithValue(
            on('codeInterpreter'),
          ),
          codeExecutionAvailableProvider.overrideWithValue(on('codeExecution')),
          openWebUiImageGenerationAllowedProvider.overrideWithValue(
            on('imageGeneration'),
          ),
          openWebUiWebSearchAllowedProvider.overrideWithValue(on('webSearch')),
          openWebUiAdminPanelOfferedProvider.overrideWithValue(
            on('adminPanel'),
          ),
          openWebUiAdminGroupsOfferedProvider.overrideWithValue(
            on('adminGroups'),
          ),
          applePccPlatformSupportedProvider.overrideWithValue(
            on('appleSupported'),
          ),
          appleOnDeviceEnabledProvider.overrideWithBuild(
            (ref, notifier) => on('appleEnabled'),
          ),
          workspaceCapabilitiesProvider.overrideWith(
            (ref) async => WorkspaceCapabilities.fromPermissions({
              'workspace': row['workspace'],
            }),
          ),
          libreChatCapabilitiesProvider.overrideWith(
            (ref) async => LibreChatCapabilities.from(
              startupConfig: libre?['startup'] as Map<String, dynamic>? ?? {},
              permissions: libre?['permissions'] as Map<String, dynamic>? ?? {},
              endpoints: libre?['endpoints'] as Map<String, dynamic>? ?? {},
            ),
          ),
          temporaryChatEnforcedProvider.overrideWithValue(on('temporaryOnly')),
          temporaryChatAllowedProvider.overrideWithValue(!on('temporaryOff')),
          tetherDevicesProvider.overrideWith(_Devices.new),
        ],
      );
      addTearDown(container.dispose);
      final service = CapabilitiesService(container);
      addTearDown(service.dispose);
      await container.read(activeServerProvider.future);
      await container.read(backendConfigProvider.future);
      await container.read(memoriesPermittedProvider.future);
      await container.read(workspaceCapabilitiesProvider.future);
      await container.read(libreChatCapabilitiesProvider.future);
      await pumpEventQueue();
      final result = service.current;
      if (inputs.isEmpty && libre == null && config == null) {
        expect(result, Capabilities.none.copyWith(embedRule: ''));
      }
      Iterable<String> enabled(Map<String, dynamic> flags) =>
          flags.keys.where((key) => flags[key] == true);
      expect(enabled(result.toJson()), unorderedEquals(row['enabled'] as List));
      expect(result.embedRule, row['embedRule']);
      if (libre == null) {
        expect(result.libreChat, isNull);
      } else {
        expect(
          enabled(result.libreChat!.toJson()),
          unorderedEquals(row['libreEnabled'] as List),
        );
      }
    });
  }

  test('a Tether device changing what it offers is announced', () {
    final container = ProviderContainer(
      overrides: [
        accountFeaturesProvider.overrideWithValue(const AccountFeatures()),
        openWebUiAccountAvailableProvider.overrideWithValue(false),
        temporaryChatEnforcedProvider.overrideWithValue(false),
        temporaryChatAllowedProvider.overrideWithValue(true),
        tetherDevicesProvider.overrideWith(_Devices.new),
      ],
    );
    addTearDown(container.dispose);
    final events = EventBus();
    final announced = <String>[];
    events.tap((event, _, _) => announced.add(event));
    final service = CapabilitiesService(container, events: events);
    addTearDown(service.dispose);
    announced.clear();

    (container.read(tetherDevicesProvider.notifier) as _Devices).bump();

    // The window reads the terminals again on this.
    expect(announced, <String>[ConduitEventSpecs.capabilitiesChanged.name]);
  });

  test('a change in who chooses where Direct chats go is announced', () async {
    final offered = NotifierProvider<_Count, int>(_Count.new);
    final container = ProviderContainer(
      overrides: [
        accountFeaturesProvider.overrideWithValue(const AccountFeatures()),
        openWebUiAccountAvailableProvider.overrideWithValue(false),
        temporaryChatEnforcedProvider.overrideWithValue(false),
        temporaryChatAllowedProvider.overrideWithValue(true),
        tetherDevicesProvider.overrideWith(_Devices.new),
        directChatsReachOpenWebUiProvider.overrideWith(
          (ref) => ref.watch(offered).isOdd,
        ),
      ],
    );
    addTearDown(container.dispose);
    final events = EventBus();
    final announced = <String>[];
    events.tap((event, _, _) => announced.add(event));
    final service = CapabilitiesService(container, events: events);
    addTearDown(service.dispose);
    await pumpEventQueue();

    // As an account's store opens, and as it signs out.
    for (var i = 1; i < 3; i++) {
      announced.clear();
      container.read(offered.notifier).next();
      await pumpEventQueue();
      // The window reads the Direct connections again on this.
      expect(announced, <String>[ConduitEventSpecs.capabilitiesChanged.name]);
    }
  });

  test('a server\'s new config reaches the features once in a refresh, due for '
      'a new value already', () async {
    final due = NotifierProvider<_Count, int>(_Count.new);
    final config = NotifierProvider<_Count, int>(_Count.new);
    // As the app's: the features follow the config through each feature's own.
    final feature = Provider<bool>((ref) {
      ref.watch(backendConfigProvider);
      return ref.read(config).isOdd;
    });
    final container = ProviderContainer(
      overrides: [
        activeServerProvider.overrideWith((ref) async => null),
        tetherDevicesProvider.overrideWith(_Devices.new),
        openWebUiAccountAvailableProvider.overrideWithValue(false),
        temporaryChatEnforcedProvider.overrideWithValue(false),
        temporaryChatAllowedProvider.overrideWithValue(true),
        backendConfigProvider.overrideWith(() => _FollowingConfig(config)),
        accountFeaturesProvider.overrideWith((ref) {
          ref.watch(due);
          return AccountFeatures(folders: ref.watch(feature));
        }),
      ],
    );
    addTearDown(container.dispose);
    final service = CapabilitiesService(container);
    addTearDown(service.dispose);
    await pumpEventQueue();

    for (var i = 1; i < 4; i++) {
      container.read(due.notifier).next();
      container.read(config.notifier).next();
      await pumpEventQueue();
      expect(service.current.folders, i.isOdd);
    }
  });

  group('over a running core', () {
    late Directory temporary;
    late CoreRuntime runtime;
    late FakeHermesServer hermesServer;

    setUpAll(() async {
      temporary = Directory.systemTemp.createTempSync('capabilities-test');
      runtime = await startTestCore(temporary);
      hermesServer = await FakeHermesServer.start();
    });

    tearDownAll(() async {
      await hermesServer.close();
      await runtime.dispose();
      temporary.deleteSync(recursive: true);
    });

    test('Hermes switched on and off is announced', () async {
      final events = EventBus();
      final seen = <EventEnvelope>[];
      events.attach('window', seen.add);
      final reported = <Capabilities>[];
      final waiting = <(bool Function(Capabilities), Completer<void>)>[];
      final service = CapabilitiesService(
        runtime.container,
        events: events,
        onChange: (next) {
          reported.add(next);
          for (final (done, change) in waiting.toList()) {
            if (done(next) && !change.isCompleted) change.complete();
          }
        },
      );
      // The change [done] describes, as the service announces it.
      Future<void> announced(bool Function(Capabilities) done) {
        if (done(service.current)) return Future<void>.value();
        final change = Completer<void>();
        waiting.add((done, change));
        return change.future;
      }

      addTearDown(service.dispose);
      final hermes = HermesService(runtime.container, events: events);

      // No backend yet: nothing to show.
      expect(service.current.hermes, isFalse);

      await hermes.saveSettings(
        HermesSettingsEdit(
          baseUrl: hermesServer.baseUrl,
          apiKey: hermesServer.key,
          onboarding: true,
        ),
      );
      await announced((c) => c.hermes);
      expect(service.current.hermesOnly, isTrue);
      // Hermes alone: Open WebUI's sections stay hidden.
      expect(service.current.notes, isFalse);
      expect(service.current.workspace, isFalse);
      expect(reported.last, service.current);
      final told = seen
          .where((e) => e.event == ConduitEvents.capabilitiesChanged)
          .length;
      expect(told, greaterThan(0));

      await hermes.saveSettings(
        HermesSettingsEdit(baseUrl: hermesServer.baseUrl, enabled: false),
      );
      await announced((c) => !c.hermes);
      expect(
        seen.where((e) => e.event == ConduitEvents.capabilitiesChanged).length,
        greaterThan(told),
      );
    });
  });
}

/// A backend config that answers [config].
final class _Config extends BackendConfigNotifier {
  _Config(this.config);

  final BackendConfig? config;

  @override
  Future<BackendConfig?> build() async => config;
}

/// Tether devices that change on cue.
final class _Devices extends TetherDevices {
  void bump() => state++;
}

class _Count extends Notifier<int> {
  @override
  int build() => 0;

  void next() => state++;
}

class _FollowingConfig extends BackendConfigNotifier {
  _FollowingConfig(this._changes);
  final NotifierProvider<_Count, int> _changes;

  @override
  Future<BackendConfig?> build() async {
    ref.watch(_changes);
    return null;
  }
}
