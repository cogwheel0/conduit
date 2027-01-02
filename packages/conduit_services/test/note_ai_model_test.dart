import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/features/terminal/models/terminal_agent_model.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/server_user_settings.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/src/notes_service.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

final _hermes = hermesSyntheticModel();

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
  Future<String?> generateNoteTitle(
    String content, {
    required String modelId,
  }) async {
    asked.add(modelId);
    return 'Tides';
  }

  @override
  Future<String?> enhanceNoteContent(
    String content, {
    required String modelId,
  }) async {
    asked.add(modelId);
    return 'High at six';
  }
}

class _Models extends Models {
  _Models(this._listed);

  final FutureOr<List<Model>> _listed;

  @override
  Future<List<Model>> build() async => _listed;
}

class _NoSettings extends PersonalizationSettings {
  @override
  Future<ServerUserSettings> build() async => const ServerUserSettings();
}

/// With a Hermes model chosen for chats, a note is still its own server's to work
/// on. What the core's rule takes is tested there (`noteModelId`).
void main() {
  (_Api, NotesService) notes(List<Model> listed) {
    final api = _Api();
    final container = ProviderContainer(
      overrides: [
        apiServiceProvider.overrideWithValue(api),
        openWebUiAccountAvailableProvider.overrideWithValue(true),
        appSettingsProvider.overrideWithValue(const AppSettings()),
        personalizationSettingsProvider.overrideWith(_NoSettings.new),
        selectedModelProvider.overrideWithValue(_hermes),
        modelsProvider.overrideWith(() => _Models(listed)),
      ],
    );
    addTearDown(container.dispose);
    addTearDown(api.dispose);
    return (api, NotesService(container));
  }

  const ops = [
    {'insert': 'High at six\n'},
  ];

  test('a note is titled and enhanced by a model of its server', () async {
    const gull = Model(id: 'gull', name: 'Gull');
    final (api, service) = notes([_hermes, gull]);
    await service.generateTitle(const NoteAi(ops: ops));
    await service.enhance(const NoteAi(ops: ops));
    await service.enhance(NoteAi(ops: ops, model: _hermes.id));
    await service.enhance(
      const NoteAi(ops: ops, model: '${kTerminalAgentModelPrefix}dock:codex:gpt'),
    );
    await service.enhance(const NoteAi(ops: ops, model: 'owl'));
    check(api.asked).deepEquals(['gull', 'gull', 'gull', 'gull', 'owl']);
  });

  test('nothing is asked once the server\'s client was replaced meanwhile', () async {
    final before = _Api();
    final after = _Api();
    addTearDown(before.dispose);
    addTearDown(after.dispose);
    ApiService client = before;
    final listed = Completer<List<Model>>();
    final container = ProviderContainer(
      overrides: [
        apiServiceProvider.overrideWith((_) => client),
        openWebUiAccountAvailableProvider.overrideWithValue(true),
        appSettingsProvider.overrideWithValue(const AppSettings()),
        personalizationSettingsProvider.overrideWith(_NoSettings.new),
        selectedModelProvider.overrideWithValue(_hermes),
        modelsProvider.overrideWith(() => _Models(listed.future)),
      ],
    );
    addTearDown(container.dispose);
    final service = NotesService(container);
    final asked = [
      service.generateTitle(const NoteAi(ops: ops)),
      service.enhance(const NoteAi(ops: ops)),
    ];
    final refused = [
      for (final call in asked)
        check(call).throws<RpcError>(
          (it) => it
              .has((e) => e.code, 'code')
              .equals(ConduitErrorCodes.sessionExpired),
        ),
    ];
    client = after;
    container.invalidate(apiServiceProvider);
    listed.complete([const Model(id: 'gull', name: 'Gull')]);
    await Future.wait(refused);
    check([...before.asked, ...after.asked]).isEmpty();
  });

  test('and is refused where that has none', () async {
    final (api, service) = notes([_hermes]);
    await check(service.enhance(const NoteAi(ops: ops))).throws<RpcError>(
      (it) =>
          it.has((e) => e.code, 'code').equals(ConduitErrorCodes.unsupported),
    );
    check(api.asked).isEmpty();
  });
}
