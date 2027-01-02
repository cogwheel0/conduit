import 'package:conduit/features/notes/views/note_editor_page.dart';
import 'package:conduit/features/notes/widgets/note_floating_actions.dart';
import 'package:conduit/features/workspace/models/workspace_capabilities.dart';
import 'package:conduit/features/workspace/providers/workspace_capabilities_provider.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/server_user_settings.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

class _QuietSyncEngine extends SyncEngine {
  @override
  Future<void> sendRestingNotes() async {}
  @override
  Future<void> drainNow() async {}
  @override
  Future<void> drainOutbox() async {}
}

class _Listed extends Models {
  _Listed(this._models);

  final List<Model> _models;

  @override
  Future<List<Model>> build() async => _models;
}

class _NoSettings extends PersonalizationSettings {
  @override
  Future<ServerUserSettings> build() async => const ServerUserSettings();
}

class _Api extends ApiService {
  _Api()
    : super(
        serverConfig: const ServerConfig(
          id: 'harbour',
          name: 'Harbour',
          url: 'https://chat.example.com',
        ),
        workerManager: WorkerManager(),
      );

  final asked = <String>[];

  @override
  Future<String?> enhanceNoteContent(
    String content, {
    required String modelId,
  }) async {
    asked.add(modelId);
    return 'High at noon';
  }

  @override
  Future<String?> generateNoteTitle(
    String content, {
    required String modelId,
  }) async {
    asked.add(modelId);
    return 'Tides';
  }

  @override
  Future<Map<String, dynamic>> getNoteById(String id) async => {
    'id': id,
    'user_id': 'ada',
    'title': 'Tide times',
    'write_access': true,
    'data': {
      'content': {'md': 'High at six', 'html': '', 'json': null},
    },
    'meta': <String, dynamic>{},
    'access_grants': <Map<String, dynamic>>[],
    'created_at': 1713786305000000000,
    'updated_at': 1713786305000000000,
  };
}

void main() {
  testWidgets('a note asks its own server\'s model, with a Hermes one chosen for '
      'chats', (tester) async {
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    final api = _Api();
    addTearDown(api.dispose);
    final hermes = hermesSyntheticModel();
    final container = ProviderContainer(
      retry: (_, _) => null,
      overrides: [
        appDatabaseProvider.overrideWith((ref) => db),
        apiServiceProvider.overrideWithValue(api),
        isAuthenticatedProvider2.overrideWithValue(true),
        authTokenProvider3.overrideWithValue('token'),
        currentUserProvider2.overrideWithValue(
          const User(
            id: 'ada',
            username: 'ada',
            email: 'ada@example.com',
            role: 'user',
          ),
        ),
        connectivityStatusProvider.overrideWithValue(ConnectivityStatus.online),
        isOnlineProvider.overrideWithValue(true),
        appSettingsProvider.overrideWithValue(const AppSettings()),
        personalizationSettingsProvider.overrideWith(_NoSettings.new),
        workspaceCapabilitiesProvider.overrideWith(
          (ref) async => WorkspaceCapabilities.all,
        ),
        syncEngineProvider.overrideWith(_QuietSyncEngine.new),
        selectedModelProvider.overrideWithValue(hermes),
        modelsProvider.overrideWith(
          () => _Listed([hermes, const Model(id: 'gull', name: 'Gull')]),
        ),
      ],
    );
    addTearDown(container.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: AppTheme.light(TweakcnThemes.t3Chat),
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: const NoteEditorPage(noteId: 'tides'),
        ),
      ),
    );
    Future<void> settle() async {
      for (var i = 0; i < 6; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
    }

    await settle();
    final actions = tester.widget<NoteFloatingActions>(
      find.byType(NoteFloatingActions),
    );
    actions.onGenerateTitle();
    await settle();
    actions.onEnhance();
    await settle();
    expect(api.asked, ['gull', 'gull']);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 40));
  });
}
