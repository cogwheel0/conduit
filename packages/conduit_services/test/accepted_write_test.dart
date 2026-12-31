@TestOn('vm')
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/tool.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/optimized_storage_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:dio/dio.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

/// Has one item of every kind, and is away from the moment it took a change.
final class _Server implements HttpClientAdapter {
  /// Whether it is away from the start: nothing is taken.
  bool away = false;

  /// Whether it answers a change with an error, reads still working.
  bool refuses = false;
  final writes = <String>[];

  /// Runs as it is asked while away.
  void Function() onAway = () {};

  static const _item = {
    'id': 'tides',
    'user_id': 'ada',
    'name': 'Tides',
    'filename': 'tides.txt',
    'command': 'tides',
    'base_model_id': 'kestrel',
    'type': 'group',
    'content': 'High at noon',
    'description': 'For the harbour',
    'meta': <String, Object?>{'description': 'For the harbour'},
    'params': <String, Object?>{},
    'data': <String, Object?>{},
    'specs': <Object?>[],
    'tags': <Object?>[],
    'access_grants': <Object?>[],
    'files': <Object?>[],
    'directories': <Object?>[],
    'items': <Object?>[],
    'total': 0,
    'is_active': true,
    'write_access': true,
    'is_manager': true,
    'version_id': 'v1',
    'created_at': 1,
    'updated_at': 1,
  };

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final path = options.uri.path;
    if (away) {
      onAway();
      if (away) return _answer('{}', 503);
    }
    if (options.method == 'GET') {
      return _answer(
        jsonEncode(switch (path) {
          '/api/v1/channels/' => [_item],
          '/api/v1/users/user/settings' => {'ui': <String, Object?>{}},
          _ when path.endsWith('/files/pending') => [
            {'id': 'f1', 'status': 'failed', 'filename': 'ebb.txt'},
          ],
          _ when path.endsWith('/valves/spec') => {
            'properties': {
              'pier': {'type': 'string', 'title': 'Pier'},
            },
          },
          _ when path.endsWith('/valves') => {'pier': 'north'},
          _ => _item,
        }),
        200,
      );
    }
    writes.add('${options.method} $path');
    // Asked before an upload; the upload itself is what it takes.
    if (path.endsWith('/files/validate')) {
      return _answer('{"status":true}', 200);
    }
    if (refuses) return _answer('{}', 503);
    away = true;
    final told =
        path.endsWith('/delete') ||
        path.endsWith('/active') ||
        path.endsWith('/import');
    // As Open WebUI answers: no change says who may write, and a new tool
    // and a new or copied skill come without their code.
    final short =
        !path.contains('/prompts/') &&
        (path.endsWith('/create') || path.endsWith('/clone'));
    return _answer(
      jsonEncode(
        told
            ? true
            : {
                for (final MapEntry(:key, :value) in _item.entries)
                  if (key != 'write_access' && !(short && key == 'content'))
                    key: value,
                if (path.endsWith('/toggle')) 'is_active': false,
              },
      ),
      200,
    );
  }

  ResponseBody _answer(String body, int status) => ResponseBody.fromString(
    body,
    status,
    headers: {
      Headers.contentTypeHeader: [Headers.jsonContentType],
    },
  );

  @override
  void close({bool force = false}) {}
}

final class _Listed extends Models {
  @override
  Future<List<Model>> build() async => const [
    Model(id: 'kestrel', name: 'Kestrel'),
  ];
}

/// The server takes a change and is away right after: what the window is told.
/// Told that it failed, somebody makes it again, and it is there twice.
void main() {
  const prompt = WorkspacePromptDto(
    id: 'tides',
    command: 'tides',
    name: 'Tides',
    content: 'High at noon',
  );
  WorkspaceDetail of(WorkspaceKind kind) => WorkspaceDetail(
    kind: kind,
    model: kind == WorkspaceKind.models
        ? const WorkspaceModelDto(
            id: 'tides',
            name: 'Tides',
            baseModelId: 'kestrel',
          )
        : null,
    knowledge: kind == WorkspaceKind.knowledge
        ? const WorkspaceKnowledgeDto(id: 'tides', name: 'Tides')
        : null,
    prompt: kind == WorkspaceKind.prompts ? prompt : null,
    tool: kind == WorkspaceKind.tools
        ? const WorkspaceToolDto(
            id: 'tides',
            name: 'Tides',
            content: 'High at noon',
          )
        : null,
    skill: kind == WorkspaceKind.skills
        ? const WorkspaceSkillDto(
            id: 'tides',
            name: 'Tides',
            content: 'High at noon',
          )
        : null,
  );

  final changes = <String, Future<Object?> Function(ProviderContainer)>{
    for (final kind in WorkspaceKind.values) ...{
      'workspace ${kind.name}: create': (c) =>
          WorkspaceService(c)
              .save(WorkspaceSave(detail: of(kind), create: true)),
      'workspace ${kind.name}: save': (c) =>
          WorkspaceService(c).save(WorkspaceSave(detail: of(kind))),
      'workspace ${kind.name}: delete': (c) =>
          WorkspaceService(c).delete(WorkspaceRef(kind: kind, id: 'tides')),
      if (kind != WorkspaceKind.knowledge) ...{
        'workspace ${kind.name}: duplicate': (c) =>
            WorkspaceService(c)
                .duplicate(WorkspaceDuplicate(kind: kind, id: 'tides')),
        'workspace ${kind.name}: toggle': (c) =>
            WorkspaceService(c).toggle(
              WorkspaceToggle(kind: kind, id: 'tides', active: false),
            ),
      },
    },
    'workspace prompts: another version': (c) => WorkspaceService(c)
        .promptSetVersion(
          const WorkspacePromptVersionRef(promptId: 'tides', versionId: 'v0'),
        ),
    'workspace prompts: name only': (c) => WorkspaceService(c).save(
      WorkspaceSave(detail: of(WorkspaceKind.prompts), metadataOnly: true),
    ),
    for (final kind in WorkspaceKind.values)
      if (kind != WorkspaceKind.knowledge)
        'workspace ${kind.name}: import': (c) => WorkspaceService(c).import(
          WorkspaceImport(kind: kind, text: jsonEncode([_Server._item])),
        ),
    'workspace tools: settings': (c) => WorkspaceService(c).saveValves(
      const WorkspaceValves(
        toolId: 'tides',
        edits: [ValveEdit(key: 'pier', isDefault: false, text: 'south')],
      ),
    ),
    'knowledge: reset': (c) => WorkspaceService(c).knowledgeReset('tides'),
    'knowledge: rename a file': (c) => WorkspaceService(c).fileAction(
      const WorkspaceFileAction(
        knowledgeId: 'tides',
        fileId: 'f1',
        op: WorkspaceFileOp.rename,
        filename: 'ebb.txt',
      ),
    ),
    'knowledge: new folder': (c) => WorkspaceService(c).directoryAction(
      const WorkspaceDirectoryAction(
        knowledgeId: 'tides',
        op: WorkspaceDirectoryOp.create,
        name: 'Maps',
      ),
    ),
    'knowledge: add a file': (c) => WorkspaceService(c).attachFiles(
      const WorkspaceFilesAttach(knowledgeId: 'tides', fileIds: ['f1']),
    ),
    'knowledge: clean up': (c) => WorkspaceService(c).knowledgeCleanup('tides'),
    'channel: create': (c) =>
        ChannelsService(c).save(const ChannelEdit(name: 'garden')),
    'channel: edit': (c) =>
        ChannelsService(c).save(const ChannelEdit(id: 'tides', name: 'garden')),
    'channel: delete': (c) => ChannelsService(c).delete('tides'),
    'channel: leave': (c) => ChannelsService(c).leave('tides'),
    'channel: mute': (c) =>
        ChannelsService(c)
            .setMuted(const ChannelMute(id: 'tides', muted: true)),
    'model: pin': (c) =>
        ModelsService(c)
            .setPinned(const SetModelPinned(id: 'kestrel', pinned: true)),
  };

  late _Server server;
  Future<ProviderContainer> signedIn({Object Function()? session}) async {
    server = _Server();
    final api = ApiService(
      serverConfig: const ServerConfig(
        id: 'home',
        name: 'Home',
        url: 'https://openwebui.example.com',
      ),
      workerManager: WorkerManager(),
      authToken: 'token',
    )..dio.httpClientAdapter = server;
    addTearDown(api.dispose);
    final container = ProviderContainer(
      retry: (_, _) => null,
      overrides: [
        socketServiceProvider.overrideWithValue(null),
        apiServiceProvider.overrideWithValue(api),
        activeServerProvider.overrideWith((ref) async => api.serverConfig),
        settledActiveAccountIdProvider.overrideWith(_SettledAccount.new),
        isAuthenticatedProvider2.overrideWithValue(true),
        authTokenProvider3.overrideWithValue('token'),
        openWebUiAuthSessionEpochProvider.overrideWith(
          (ref) => session?.call() ?? 'one sign-in',
        ),
        optimizedStorageServiceProvider.overrideWithValue(_NothingKept()),
        currentUserProvider2.overrideWithValue(
          const User(
            id: 'me',
            username: 'robin',
            email: 'robin@example.com',
            role: 'user',
          ),
        ),
        userPermissionsProvider.overrideWith((ref) => <String, dynamic>{}),
        modelsProvider.overrideWith(_Listed.new),
      ],
    );
    addTearDown(container.dispose);
    await container.read(activeServerProvider.future);
    return container;
  }

  for (final MapEntry(key: name, value: change) in changes.entries) {
    test('$name is told as done', () async {
      final container = await signedIn();
      if (name.startsWith('channel')) await ChannelsService(container).list();

      final answer = await change(container);

      check(server.away, because: '${server.writes}').isTrue();
      if (answer is WorkspaceDetail && !name.contains('version')) {
        check(answer.writeAccess).isTrue();
        // Shown in the editor, and saved from there again: never emptied.
        final code = answer.tool?.content ?? answer.skill?.content;
        if (code != null) check(code).equals('High at noon');
      }
      if (answer is WorkspaceValves) {
        check(answer.fields.single.key).equals('pier');
        check(answer.values).deepEquals({'pier': 'south'});
      }
      if (answer is WorkspaceImportResult) {
        check(answer.imported).equals(1);
        check(answer.failed).isEmpty();
      }
    });

    // A pin not taken is kept on this device, and nothing is said.
    if (name == 'model: pin') continue;
    test('$name the server does not take is told as failed', () async {
      final container = await signedIn();
      if (name.startsWith('channel')) await ChannelsService(container).list();
      // Read what the change reads first, then be away for the change.
      server.refuses = true;

      await check(() async {
        final answer = await change(container);
        if (answer case WorkspaceImportResult(:final failed)
            when failed.isNotEmpty) {
          throw StateError('not imported');
        }
      }()).throws<Object>();
    });
  }

  changes['workspace prompts: access'] = (c) => WorkspaceService(c).setAccess(
    const WorkspaceAccessEdit(
      kind: WorkspaceKind.prompts,
      id: 'tides',
      grants: [],
    ),
  );
  for (final name in [
    'workspace prompts: save',
    'workspace prompts: another version',
    'workspace prompts: access',
    'workspace tools: settings',
    'knowledge: reset',
  ]) {
    for (final reads in [false, true]) {
      test(
        '$name is not answered to the account signed in since, '
        '${reads ? 'which has an item of that id' : 'whose server is away'}',
        () async {
          var session = 'one sign-in';
          final container = await signedIn(session: () => session);
          server.onAway = () {
            session = 'another';
            container.invalidate(openWebUiAuthSessionEpochProvider);
            server.away = !reads;
          };

          await check(changes[name]!(container)).throws<RpcError>(
            (it) => it
                .has((error) => error.code, 'code')
                .equals(ConduitErrorCodes.sessionExpired),
          );
        },
      );
    }
  }
}

final class _SettledAccount extends SettledActiveAccountId {
  @override
  String? build() => 'home';
}

final class _NothingKept implements OptimizedStorageService {
  @override
  Future<List<Tool>> getLocalTools() async => const [];

  @override
  Future<void> saveLocalTools(List<Tool> tools) async {}

  @override
  Future<bool> getReviewerMode() async => false;

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
