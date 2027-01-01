// What Open WebUI answers to a change it took doesn't say what the account may do
// with the item: 0.8 to 0.14.3 leave `write_access` out, and for a knowledge base
// always say false. The item stays one that can be written.
import 'dart:convert';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/workspace/models/workspace_knowledge.dart';
import 'package:conduit_core/features/workspace/models/workspace_resources.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/workspace/providers/workspace_providers.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:dio/dio.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

const _garden = ServerConfig(
  id: 'garden',
  name: 'Garden',
  url: 'https://garden.example.test',
);

typedef _Write = Future<bool?> Function(ApiService api);

void main() {
  const prompt = WorkspacePromptForm(
    command: 'tides',
    name: 'Tides',
    content: 'When is low tide?',
  );
  const model = WorkspaceModelForm(id: 'i1', name: 'Tides', baseModelId: 'b');
  const tool = WorkspaceToolForm(id: 'i1', name: 'Tides', content: '');
  const skill = WorkspaceSkillForm(id: 'i1', name: 'Tides', content: '');
  const base = WorkspaceKnowledgeForm(name: 'Tides');

  final others = <String, _Write>{
    'prompts create': (api) async =>
        (await api.createWorkspacePrompt(prompt))?.writeAccess,
    'prompts update': (api) async =>
        (await api.updateWorkspacePrompt('i1', prompt))?.writeAccess,
    'prompts update/meta': (api) async =>
        (await api.updateWorkspacePromptMetadata(
          'i1',
          name: 'Tides',
          command: 'tides',
        ))?.writeAccess,
    'prompts update/version': (api) async =>
        (await api.setWorkspacePromptVersion('i1', 'v1'))?.writeAccess,
    'prompts access/update': (api) async =>
        (await api.updateWorkspacePromptAccess('i1', const []))?.writeAccess,
    'prompts toggle': (api) async =>
        (await api.toggleWorkspacePrompt('i1'))?.writeAccess,
    'models create': (api) async =>
        (await api.createWorkspaceModel(model))?.writeAccess,
    'models update': (api) async =>
        (await api.updateWorkspaceModel(model))?.writeAccess,
    'models access/update': (api) async =>
        (await api.updateWorkspaceModelAccess(
          'i1',
          'Tides',
          const [],
        ))?.writeAccess,
    'models toggle': (api) async =>
        (await api.toggleWorkspaceModel('i1'))?.writeAccess,
    'tools create': (api) async =>
        (await api.createWorkspaceTool(tool))?.writeAccess,
    'tools update': (api) async =>
        (await api.updateWorkspaceTool('i1', tool))?.writeAccess,
    'tools access/update': (api) async =>
        (await api.updateWorkspaceToolAccess('i1', const []))?.writeAccess,
    'tools toggle': (api) async =>
        (await api.toggleWorkspaceTool('i1'))?.writeAccess,
    'skills create': (api) async =>
        (await api.createWorkspaceSkill(skill))?.writeAccess,
    'skills clone': (api) async => (await api.cloneWorkspaceSkill(
      'i1',
      newId: 'i2',
      name: 'Tides',
    ))?.writeAccess,
    'skills update': (api) async =>
        (await api.updateWorkspaceSkill('i1', skill))?.writeAccess,
    'skills access/update': (api) async =>
        (await api.updateWorkspaceSkillAccess('i1', const []))?.writeAccess,
    'skills toggle': (api) async =>
        (await api.toggleWorkspaceSkill('i1'))?.writeAccess,
  };
  final knowledge = <String, _Write>{
    'create': (api) async =>
        (await api.createWorkspaceKnowledge(base))?.summary.writeAccess,
    'update': (api) async =>
        (await api.updateWorkspaceKnowledge('i1', base))?.summary.writeAccess,
    'access/update': (api) async => (await api.updateWorkspaceKnowledgeAccess(
      'i1',
      const [],
    ))?.summary.writeAccess,
    'file/add': (api) async => (await api.attachWorkspaceKnowledgeFile(
      'i1',
      'f1',
    ))?.summary.writeAccess,
    'file/update': (api) async => (await api.reindexWorkspaceKnowledgeFile(
      'i1',
      'f1',
    ))?.summary.writeAccess,
    'file/remove': (api) async => (await api.removeWorkspaceKnowledgeFile(
      'i1',
      'f1',
    ))?.summary.writeAccess,
    'files/batch/add': (api) async => (await api.attachWorkspaceKnowledgeFiles(
      'i1',
      const [(fileId: 'f1', directoryId: null)],
    ))?.summary.writeAccess,
    'reset': (api) async =>
        (await api.resetWorkspaceKnowledge('i1'))?.summary.writeAccess,
  };

  // As the editor of a prompt takes them: it goes on with what these answer.
  test('a prompt whose version goes live, or whose name changes, can still be '
      'changed', () async {
    final app = ProviderContainer(
      overrides: [
        apiServiceProvider.overrideWithValue(
          _answering(const {'version_id': 'v1'}),
        ),
        activeServerProvider.overrideWith((ref) async => _garden),
        authTokenProvider3.overrideWithValue('token'),
        currentUserProvider2.overrideWithValue(
          const User(
            id: 'ash',
            username: 'ash',
            email: 'ash@example.test',
            role: 'user',
          ),
        ),
      ],
    );
    addTearDown(app.dispose);
    await app.read(activeServerProvider.future);
    final prompts = app.read(workspacePromptsProvider.notifier);
    final live = await prompts.setProductionVersion('i1', 'v1');
    check((live.versionId, live.writeAccess)).equals(('v1', true));
    final named = await prompts.updateMetadata(
      'i1',
      name: 'Tides',
      command: 'tides',
    );
    check(named.writeAccess).isTrue();
  });

  for (final MapEntry(key: name, value: write) in others.entries) {
    test('$name: what was written can still be', () async {
      check(await write(_answering(const {}))).equals(true);
      // A server that does say counts.
      check(await write(_answering(const {'write_access': false}))).equals(false);
    });
  }
  for (final MapEntry(key: name, value: write) in knowledge.entries) {
    test('knowledge $name: what was written can still be', () async {
      check(await write(_answering(const {}))).equals(true);
      check(await write(_answering(const {'write_access': false}))).equals(true);
    });
  }

  test('what is only read goes by what the server says', () async {
    for (final (said, may) in [(null, false), (false, false), (true, true)]) {
      final api = _answering({'write_access': ?said});
      check((await api.getWorkspacePrompt('i1'))?.writeAccess).equals(may);
      check((await api.getWorkspaceModel('i1'))?.writeAccess).equals(may);
      check((await api.getWorkspaceSkill('i1'))?.writeAccess).equals(may);
      check((await api.getWorkspaceKnowledgeDetail('i1'))?.summary.writeAccess)
          .equals(may);
    }
  });
}

/// A server that answers everything with one item, and what it [says] beside that.
ApiService _answering(Map<String, Object?> says) {
  final service = ApiService(
    serverConfig: _garden,
    workerManager: WorkerManager(),
  );
  service.dio.interceptors.clear();
  service.dio.httpClientAdapter = _OneAnswer({
    'id': 'i1',
    'user_id': 'ash',
    'name': 'Tides',
    'command': 'tides',
    'content': '',
    ...says,
  });
  return service;
}

final class _OneAnswer implements HttpClientAdapter {
  _OneAnswer(this.answer);

  final Map<String, Object?> answer;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async => ResponseBody.fromString(
    jsonEncode(answer),
    200,
    headers: {
      Headers.contentTypeHeader: [Headers.jsonContentType],
    },
  );

  @override
  void close({bool force = false}) {}
}
