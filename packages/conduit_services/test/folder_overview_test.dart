@TestOn('vm')
library;

import 'dart:async';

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

      expect(overview.folderId, 'folder-1');
      expect(overview.automationsAvailable, isTrue);
      final recap = overview.automations.single;
      expect(recap.name, 'Weekly recap');
      expect(recap.userName, 'Ben');
      expect(recap.active, isFalse);
      expect(recap.canEdit, isFalse);
      expect(recap.lastRunStatus, 'error');
      expect(recap.lastRunAt, 1767225600000);
      expect(overview.participants.map((p) => (p.name, p.count, p.you)), [
        ('Ava', 4, true),
        ('Ben', 1, false),
      ]);
      expect(
        overview.tags.single,
        const FolderTagCountDto(id: 'travel', name: 'Travel', count: 3),
      );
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
    expect(overview.automationsAvailable, isTrue);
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

    expect(overview.automationsAvailable, isFalse);
    expect(overview.participantsAvailable, isFalse);
    expect(overview.tagsAvailable, isTrue);
    expect(overview.tags, isEmpty);
  });
}

/// A server whose config is read at once, and has nothing to say.
final class _NoConfig extends BackendConfigNotifier {
  @override
  Future<BackendConfig?> build() async => null;
}
