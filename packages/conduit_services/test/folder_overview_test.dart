@TestOn('vm')
library;

import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/automations/models/automation.dart';
import 'package:conduit_core/features/automations/providers/automation_providers.dart';
import 'package:conduit_core/models/backend_config.dart';
import 'package:conduit_core/models/folder_overview.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

const _server = ServerConfig(
  id: 'account',
  name: 'Home',
  url: 'https://owui.example',
);

const _ava = User(
  id: 'user-1',
  username: 'ava',
  email: 'ava@example.com',
  name: 'Ava',
  role: 'user',
);

/// The folder page's routes, answered from memory; null is a server that
/// does not offer one.
final class _Api extends ApiService {
  _Api() : super(serverConfig: _server, workerManager: WorkerManager());

  List<FolderAutomationEntry>? automations;
  List<FolderParticipant>? participants;
  List<FolderTagCount>? tags;

  @override
  Future<List<FolderAutomationEntry>?> getFolderAutomations(String id) async =>
      automations;

  @override
  Future<List<FolderParticipant>?> getFolderParticipants(String id) async =>
      participants;

  @override
  Future<List<FolderTagCount>?> getFolderTagCounts(String id) async => tags;
}

void main() {
  late _Api api;
  var automationsOn = true;

  ProviderContainer container() {
    final c = ProviderContainer(
      overrides: [
        apiServiceProvider.overrideWith((ref) => api),
        currentUserProvider2.overrideWith((ref) => _ava),
        backendConfigProvider.overrideWith(_NoConfig.new),
        userPermissionsProvider.overrideWith((ref) async => const {}),
        automationsAvailableProvider.overrideWith((ref) => automationsOn),
      ],
    );
    addTearDown(c.dispose);
    return c;
  }

  setUp(() {
    api = _Api();
    automationsOn = true;
  });

  test(
    "a folder's automations, people and tags, each with its counts",
    () async {
      api
        ..automations = [
          FolderAutomationEntry(
            automation: Automation.fromJson(<String, dynamic>{
              'id': 'auto-1',
              'user_id': 'user-2',
              'name': 'Weekly recap',
              'data': <String, dynamic>{},
              'is_active': false,
              'last_run_at': 1767225600000000000,
              'last_run': <String, dynamic>{
                'id': 'run-1',
                'automation_id': 'auto-1',
                'status': 'error',
                'created_at': 1767225600000000000,
              },
            }),
            userName: 'Ben',
            canEdit: false,
          ),
        ]
        ..participants = [
          (id: 'user-1', name: 'Ava', count: 4),
          (id: 'user-2', name: 'Ben', count: 1),
        ]
        ..tags = [(id: 'travel', name: 'Travel', count: 3)];

      final overview = await FolderSettingsService(container())
          .overview('folder-1');

      check(overview.folderId).equals('folder-1');
      check(overview.automationsAvailable).isTrue();
      final recap = overview.automations.single;
      check(recap.name).equals('Weekly recap');
      check(recap.userName).equals('Ben');
      check(recap.active).isFalse();
      check(recap.canEdit).isFalse();
      check(recap.lastRunStatus).equals('error');
      check(recap.lastRunAt).equals(1767225600000);
      check(overview.participants.map((p) => (p.name, p.count, p.you)).toList())
          .deepEquals([('Ava', 4, true), ('Ben', 1, false)]);
      check(
        overview.tags.single,
      ).equals(const FolderTagCountDto(id: 'travel', name: 'Travel', count: 3));
    },
  );

  test("automations are asked for once the account's permissions have "
      'loaded, not left out while they load', () async {
    final permissions = Completer<Map<String, dynamic>>();
    final c = ProviderContainer(
      overrides: [
        apiServiceProvider.overrideWith((ref) => api),
        currentUserProvider2.overrideWith((ref) => _ava),
        backendConfigProvider.overrideWith(_NoConfig.new),
        userPermissionsProvider.overrideWith((ref) => permissions.future),
        automationsAvailableProvider.overrideWith(
          (ref) => ref.watch(userPermissionsProvider).hasValue,
        ),
      ],
    );
    addTearDown(c.dispose);
    api.automations = const [];
    final asking = FolderSettingsService(c).overview('folder-1');
    permissions.complete(const <String, dynamic>{});
    final overview = await asking;
    check(overview.automationsAvailable).isTrue();
  });

  test("automations follow the server's config as it is now, not the copy "
      'cached from before', () async {
    final c = ProviderContainer(
      overrides: [
        apiServiceProvider.overrideWith((ref) => api),
        currentUserProvider2.overrideWith((ref) => _ava),
        backendConfigProvider.overrideWith(_CachedThenFresh.new),
        userPermissionsProvider.overrideWith((ref) async => const {}),
        automationsAvailableProvider.overrideWith(
          (ref) =>
              ref.watch(backendConfigProvider).value?.enableAutomations == true,
        ),
      ],
    );
    addTearDown(c.dispose);
    api.automations = const [];
    await c.read(backendConfigProvider.future);

    final overview = await FolderSettingsService(c).overview('folder-1');

    check(overview.automationsAvailable).isTrue();
  });

  test('a list the server does not offer, or automations the account may '
      'not use, are left out', () async {
    automationsOn = false;
    api
      ..automations = const []
      ..participants = null
      ..tags = const [];

    final overview = await FolderSettingsService(container())
        .overview('folder-1');

    check(overview.automationsAvailable).isFalse();
    check(overview.participantsAvailable).isFalse();
    check(overview.tagsAvailable).isTrue();
    check(overview.tags).isEmpty();
  });
}

/// A server whose config is read at once, and has nothing to say.
final class _NoConfig extends BackendConfigNotifier {
  @override
  Future<BackendConfig?> build() async => null;

  @override
  Future<void> refresh({bool firstWillDo = false}) async {}
}

/// A cached config from before the server turned automations on; its
/// refresh brings the server's own.
final class _CachedThenFresh extends BackendConfigNotifier {
  @override
  Future<BackendConfig?> build() async =>
      const BackendConfig(enableAutomations: false);

  @override
  Future<void> refresh({bool firstWillDo = false}) async {
    state = const AsyncData(BackendConfig(enableAutomations: true));
  }
}
