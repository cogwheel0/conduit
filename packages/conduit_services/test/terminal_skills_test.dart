@TestOn('vm')
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/features/terminal/providers/computer_providers.dart';
import 'package:conduit_core/features/terminal/providers/terminal_providers.dart'
    show chatsHaveTheirOwnTerminalProvider;
import 'package:conduit_core/features/tools/providers/tools_providers.dart';
import 'package:conduit_core/models/machine_id.dart';
import 'package:conduit_core/models/backend_config.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/folder.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/models/tool.dart';
import 'package:conduit_core/services/optimized_storage_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:dio/dio.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

/// An Open WebUI server with two machines, each with a skill of its own.
final class _Web implements HttpClientAdapter {
  _Web(this.own);

  /// A terminal of the person's own, by its address.
  final String own;
  final asked = <RequestOptions>[];
  bool terminalsFail = false;

  /// Runs as the terminals are asked for.
  void Function()? onTerminals;
  bool ownIsOn = true;

  /// The machine skills were asked of, and for which chat.
  List<(String, Object?)> get machines => [
    for (final it in asked)
      if (it.uri.pathSegments case [_, _, 'terminals', final id, 'skills'])
        (id, it.headers['X-Session-Id']),
  ];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    asked.add(options);
    if (options.uri.path == '/api/v1/terminals/') onTerminals?.call();
    final Object body = switch (options.uri.path) {
      '/api/v1/skills/list' => {
        'items': [
          {'id': 'tide-tables', 'name': 'Tide Tables', 'user_id': 'u'},
        ],
        'total': 1,
      },
      '/api/v1/terminals/' => [
        {'id': 'quay', 'name': 'Quay'},
        {'id': 'loom', 'name': 'Loom room'},
        {'id': 'wheel', 'name': 'Wheel', 'scope': 'model'},
        {
          'id': 'kiln',
          'name': 'Kiln',
          'contexts': {
            'chat': {'context_id': 'chat_id'},
          },
        },
      ],
      // One of the person's own, switched on in the settings.
      '/api/v1/users/user/settings' => {
        'ui': {
          'terminalServers': [
            {
              'url': own,
              'name': 'Own shell',
              'key': 'k',
              'enabled': ownIsOn,
              'config': {'enable': true},
            },
          ],
        },
      },
      '/api/v1/folders/yard' => {
        'id': 'yard',
        'name': 'Yard',
        'data': {'terminal_id': 'kiln'},
      },
      '/api/v1/terminals/kiln/skills' => [
        {'id': 'terminal:fire', 'name': 'Fire'},
      ],
      '/api/v1/folders/shed' => {
        'id': 'shed',
        'name': 'Shed',
        'data': {'terminal_id': 'loom'},
      },
      '/api/v1/folders/attic' => {
        'id': 'attic',
        'name': 'Attic',
        'data': {'terminal_id': 'gone'},
      },
      '/api/v1/terminals/quay/skills' => [
        {'id': 'terminal:chart', 'name': 'Chart'},
      ],
      '/api/v1/terminals/wheel/skills' => [
        {
          'id': 'terminal:${options.headers['X-Terminal-Model-Id']}',
          'name': 'Turn',
        },
      ],
      '/api/v1/terminals/loom/skills' => [
        {'id': 'terminal:weave', 'name': 'Weave'},
      ],
      final path when path.endsWith('/api/config') => {
        'features': {'desktop': true, 'browser': true},
      },
      _ => const <String, Object?>{},
    };
    return ResponseBody.fromString(
      jsonEncode(body),
      switch (options.uri.path) {
        '/api/v1/folders/fog' || '/api/v1/folders/mist' => 503,
        '/api/v1/folders/nowhere' => 404,
        final path when terminalsFail && path.startsWith('/api/v1/terminals') =>
          503,
        _ => 200,
      },
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

final class _NoFolders extends Folders {
  @override
  // Listed, as the server's list does, without what it is set to.
  Future<List<Folder>> build() async => const [Folder(id: 'mist', name: 'Mist')];
}

const _tide = Model(id: 'tide', name: 'Tide');
final _hermes = hermesSyntheticModel();

/// The chats with a coding agent, on a terminal of its own.
const agents = {
  'agent-in-shed': 'agent:quay:claude-code:tide',
  'agent-alone': 'agent:loom:claude-code:tide',
  'agent-in-fog': 'agent:quay:claude-code:tide',
  'lost-agent-in-shed': 'agent:gone:claude-code:tide',
  'unlisted-agent-in-shed': 'agent:quay:claude-code:tide',
};

final class _Models extends Models {
  @override
  Future<List<Model>> build() async => [
    _tide,
    _hermes,
    const Model(
      id: 'quiet',
      name: 'Quiet',
      metadata: {
        'info': {
          'meta': {
            'capabilities': {'terminal': false},
          },
        },
      },
    ),
  ];
}

final class _Tide extends SelectedModel {
  @override
  Model? build() => _tide;
}

Conversation _chat(
  String id, {
  String? folderId,
  String? model,
  String? terminal,
}) => Conversation(
  id: id,
  title: 'Tides',
  createdAt: DateTime.utc(2026),
  updatedAt: DateTime.utc(2026),
  folderId: folderId,
  model: model,
  metadata: {kChatMachineMetadataKey: ?terminal},
);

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

final class _Quay extends SelectedTerminalId {
  @override
  String? build() => 'quay';
}

void main() {
  late _Web web;
  late ComposerService composer;
  late ProviderContainer container;
  late bool eachItsOwn;
  late TerminalsService terminals;
  late ComputerRpcService computer;
  late List<String> askedOwn;
  late String serverVersion;

  setUp(() async {
    askedOwn = [];
    eachItsOwn = false;
    serverVersion = '0.13.3';
    final own = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => own.close(force: true));
    own.listen((request) {
      askedOwn.add(request.uri.path);
      request.response
        ..headers.contentType = ContentType.json
        ..write(
          request.uri.path.endsWith('/api/config')
              ? '{"features":{"desktop":true}}'
              : '[{"id":"terminal:own","name":"Own"}]',
        )
        ..close();
    });
    web = _Web('http://127.0.0.1:${own.port}');
    final api = ApiService(
      serverConfig: const ServerConfig(
        id: 'home',
        name: 'Home',
        url: 'https://harbour.example',
      ),
      workerManager: WorkerManager(),
      authToken: 'token',
    );
    api.dio.httpClientAdapter = web;
    addTearDown(api.dispose);
    container = ProviderContainer(
      overrides: [
        chatsHaveTheirOwnTerminalProvider.overrideWith(
          (ref) => eachItsOwn,
        ),
        socketServiceProvider.overrideWithValue(null),
        apiServiceProvider.overrideWithValue(api),
        activeServerProvider.overrideWith((ref) async => null),
        isAuthenticatedProvider2.overrideWithValue(true),
        openWebUiAuthSessionEpochProvider.overrideWith((_) => Object()),
        foldersProvider.overrideWith(_NoFolders.new),
        optimizedStorageServiceProvider.overrideWithValue(_NothingKept()),
        userPermissionsProvider.overrideWith((ref) => <String, dynamic>{}),
        selectedTerminalIdProvider.overrideWith(_Quay.new),
        terminalSkillsSupportedProvider.overrideWithValue(true),
        modelsProvider.overrideWith(_Models.new),
        selectedModelProvider.overrideWith(_Tide.new),
        computerEnabledProvider.overrideWithValue(true),
        backendConfigProvider.overrideWithBuild(
          (_, _) => BackendConfig(serverId: 'home', version: serverVersion),
        ),
      ],
    );
    addTearDown(container.dispose);
    composer = ComposerService(
      container,
      readChat: (id) async => id == 'unread'
          ? throw StateError('offline')
          : _chat(
              id,
              folderId: switch (id.split('@').first) {
                'in-shed' => 'shed',
                'in-yard' => 'yard',
                'in-attic' => 'attic',
                'in-fog' || 'agent-in-fog' => 'fog',
                'in-mist' => 'mist',
                'in-nowhere' => 'nowhere',
                _ when id.endsWith('agent-in-shed') => 'shed',
                _ => null,
              },
              model: agents[id.split('@').first],
              terminal: switch (id.split('@')) {
                [_, final terminal] => terminal,
                _ => null,
              },
            ),
      modelNow: (id) async => switch (id) {
        'unlisted-agent-in-shed' => throw StateError('no list'),
        _ when agents[id.split('@').first] != null =>
          agents[id.split('@').first]!,
        'on-quiet' => 'quiet',
        'on-hermes' => _hermes.id,
        'refused' => throw StateError('its model is gone'),
        _ => 'tide',
      },
    );
    await container.read(modelsProvider.future);
    terminals = TerminalsService(
      container,
      fixedMachineOf: composer.fixedMachineOf,
    );
    addTearDown(terminals.dispose);
    computer = ComputerRpcService(
      container,
      fixedMachineOf: composer.fixedMachineOf,
    );
    addTearDown(computer.dispose);
  });

  test('a search that names no chat lists the server\'s alone', () async {
    final found = await composer.skills('');
    check(
      found.items,
    ).deepEquals(const [SkillSummary(id: 'tide-tables', name: 'Tide Tables')]);
    check(web.machines).isEmpty();
  });

  const chart = SkillSummary(
    id: 'terminal:chart',
    name: 'Chart',
    onTerminal: true,
  );
  const weave = SkillSummary(
    id: 'terminal:weave',
    name: 'Weave',
    onTerminal: true,
  );
  const fire = SkillSummary(
    id: 'terminal:fire',
    name: 'Fire',
    onTerminal: true,
  );
  for (final (what, chat, skill, machine)
      in <(String, ComposerOptionsQuery, SkillSummary?, (String, Object?)?)>[
        (
          'a new chat: the account\'s terminal',
          const ComposerOptionsQuery(),
          chart,
          ('quay', null),
        ),
        (
          'a saved chat: the same, in the chat\'s own session',
          const ComposerOptionsQuery(chatId: 'chat-1'),
          chart,
          ('quay', 'chat-1'),
        ),
        (
          'a new chat in a folder with a machine: that one',
          const ComposerOptionsQuery(folderId: 'shed'),
          weave,
          ('loom', null),
        ),
        (
          'a saved chat in such a folder: that one',
          const ComposerOptionsQuery(chatId: 'in-shed'),
          weave,
          ('loom', 'in-shed'),
        ),
        (
          'a folder whose machine the account can\'t use: none',
          const ComposerOptionsQuery(folderId: 'attic'),
          null,
          null,
        ),
        (
          'a saved chat in a folder with a machine made for each chat: that one',
          const ComposerOptionsQuery(chatId: 'in-yard'),
          fire,
          ('kiln', 'in-yard'),
        ),
        (
          'a coding agent whose machine is gone: none, nor another',
          const ComposerOptionsQuery(modelId: 'agent:gone:claude-code:tide'),
          null,
          null,
        ),
        (
          'a saved chat that can\'t be read: none, as its folder isn\'t known',
          const ComposerOptionsQuery(chatId: 'unread'),
          null,
          null,
        ),
        (
          'a saved chat in a folder that can\'t be read: none either',
          const ComposerOptionsQuery(chatId: 'in-fog'),
          null,
          null,
        ),
        (
          'a model whose terminal is switched off: none',
          const ComposerOptionsQuery(modelId: 'quiet'),
          null,
          null,
        ),
        (
          'such a model in a folder with a machine: none',
          const ComposerOptionsQuery(modelId: 'quiet', folderId: 'shed'),
          null,
          null,
        ),
        (
          'a Hermes agent named in the chat: none, as it is sent plain text',
          ComposerOptionsQuery(chatId: 'chat-1', modelId: _hermes.id),
          null,
          null,
        ),
        for (final chat in ['on-quiet', 'on-hermes', 'refused'])
          (
            'a saved chat that shows no model, its turn $chat: none',
            ComposerOptionsQuery(chatId: chat),
            null,
            null,
          ),
        (
          'a coding agent: the machine it is on',
          const ComposerOptionsQuery(modelId: 'agent:loom:claude-code:tide'),
          weave,
          ('loom', null),
        ),
      ]) {
    test('the skills on the terminal of $what', () async {
      final found = await composer.skills('', onTerminalOf: chat);
      check(found.items).deepEquals([?skill]);
      check(web.machines).deepEquals([?machine]);
      check(askedOwn).isEmpty();
      // The server's own are another search's.
      check(web.asked.where((it) => it.uri.path == '/api/v1/skills/list'))
          .isEmpty();
    });
  }

  for (final (what, chat, made) in [
    ('the model named', const ComposerOptionsQuery(modelId: 'quiet'), null),
    ('the model named', const ComposerOptionsQuery(modelId: 'tide'), 'tide'),
    (
      'the account\'s, where the open chat names none',
      const ComposerOptionsQuery(chatId: 'open'),
      'tide',
    ),
    (
      'its turn, where a saved chat shows none',
      const ComposerOptionsQuery(chatId: 'chat-1'),
      'tide',
    ),
    ('none, where a new chat shows none', const ComposerOptionsQuery(), null),
  ]) {
    test('a terminal made for each model is that of $what: $made', () async {
      container.read(selectedTerminalIdProvider.notifier).set('wheel');
      if (chat.chatId == 'open') {
        container.read(activeConversationProvider.notifier).set(_chat('open'));
      }
      final found = await composer.skills('', onTerminalOf: chat);
      check([for (final skill in found.items) skill.id])
          .deepEquals([if (made != null) 'terminal:$made']);
    });
  }

  for (final (what, chat, machine) in [
    (
      'a saved chat, one made for each chat',
      const ComposerOptionsQuery(chatId: 'in-yard'),
      const FolderTerminal(id: 'kiln', name: 'Kiln'),
    ),
    (
      'a saved chat, one for all',
      const ComposerOptionsQuery(chatId: 'in-shed'),
      const FolderTerminal(id: 'loom', name: 'Loom room'),
    ),
    (
      'a new chat, one made for each chat: not yet',
      const ComposerOptionsQuery(folderId: 'yard'),
      const FolderTerminal(name: 'kiln'),
    ),
    (
      'a saved chat, one the account can\'t use',
      const ComposerOptionsQuery(chatId: 'in-attic'),
      const FolderTerminal(name: 'gone'),
    ),
    (
      'a chat with an agent, in a folder with another',
      ComposerOptionsQuery(
        chatId: 'agent-in-shed',
        modelId: agents['agent-in-shed'],
      ),
      const FolderTerminal(id: 'quay', name: 'Quay', ofAgent: true),
    ),
    (
      'a chat with an agent, in no folder',
      ComposerOptionsQuery(chatId: 'agent-alone', modelId: agents['agent-alone']),
      const FolderTerminal(id: 'loom', name: 'Loom room', ofAgent: true),
    ),
    (
      'a chat with an agent whose own is gone',
      ComposerOptionsQuery(
        chatId: 'lost-agent-in-shed',
        modelId: agents['lost-agent-in-shed'],
      ),
      const FolderTerminal(name: 'gone', ofAgent: true),
    ),
    // Another terminal chosen there leads to its agents.
    (
      'a new chat where an agent was picked',
      ComposerOptionsQuery(modelId: agents['agent-alone']),
      null,
    ),
    (
      'the same in a folder',
      ComposerOptionsQuery(folderId: 'shed', modelId: agents['agent-in-shed']),
      const FolderTerminal(id: 'quay', name: 'Quay', ofAgent: true),
    ),
  ]) {
    test('the message box names the machine in $what', () async {
      check((await composer.options(chat)).folderTerminal).equals(machine);
    });
  }

  test('in a saved chat the folder\'s machine is taken as usable while the '
      'terminals can\'t be read', () async {
    web.terminalsFail = true;
    check(
      (await composer.options(const ComposerOptionsQuery(chatId: 'in-yard')))
          .folderTerminal,
    ).equals(const FolderTerminal(id: 'kiln', name: 'kiln'));
  });

  for (final (what, chatId, chosen, machine) in [
    ('in a folder with a machine for all', 'in-shed', true, 'loom'),
    ('in a folder with one for each chat', 'in-yard', true, 'kiln'),
    ('in such a folder, with none chosen', 'in-shed', false, 'loom'),
    // As before there were folders with machines.
    ('in no folder', 'chat-1', true, 'quay'),
    ('in no folder, with none chosen', 'chat-1', false, null),
    ('in a folder whose machine is gone', 'in-attic', true, 'quay'),
    ('in such a folder, with none chosen', 'in-attic', false, null),
    // Its folder may hold it to another.
    ('that can\'t be read', 'unread', true, null),
    ('in a folder that can\'t be read', 'in-fog', true, null),
    ('in one listed whose settings can\'t be', 'in-mist', true, null),
    ('in a folder that is gone', 'in-nowhere', true, 'quay'),
    ('with an agent, in one that can\'t be read', 'agent-in-fog', false, 'quay'),
    ('with an agent, in a folder with another', 'agent-in-shed', false, 'quay'),
    ('with an agent, unlisted', 'unlisted-agent-in-shed', false, 'quay'),
    ('with an agent, another chosen', 'agent-alone', true, 'loom'),
    ('with an agent whose own is gone', 'lost-agent-in-shed', true, null),
  ]) {
    test('a file an answer shows and Computer are on the machine of a chat '
        '$what: $machine', () async {
      web.ownIsOn = false;
      if (!chosen) {
        container.read(selectedTerminalIdProvider.notifier).clear();
      }
      check((await terminals.servers(chatId)).selectedId).equals(machine);
      check(await computer.status(chatId)).equals(
        ComputerStatus(
          enabled: true,
          desktop: machine != null,
          browser: machine != null,
        ),
      );
      check([
        for (final it in web.asked)
          if (it.uri.pathSegments case [
            _,
            _,
            'terminals',
            final id,
            'api',
            'config',
          ])
            id,
      ]).deepEquals([?machine]);
    });
  }

  for (final (version, takes) in [('0.13.3', true), ('0.14.3', false)]) {
    test('on $version one of the account\'s own, chosen, is '
        '${takes ? 'a chat\'s' : 'the terminal page\'s alone'}', () async {
      serverVersion = version;
      container.invalidate(backendConfigProvider);
      await container.read(backendConfigProvider.future);
      container.read(selectedTerminalIdProvider.notifier).set(web.own);
      for (final scope in ['', 'chat-1']) {
        final said = await terminals.servers(scope);
        check([
          for (final server in said.servers)
            if (server.pageOnly) server.id,
        ]).deepEquals([if (!takes) web.own]);
        check(said.servers.map((server) => server.id)).contains(web.own);
      }
      check((await computer.status('chat-1')).desktop).equals(takes);
      final skills = await composer.skills(
        '',
        onTerminalOf: const ComposerOptionsQuery(chatId: 'chat-1'),
      );
      check(skills.items.any((skill) => skill.name == 'Own')).equals(takes);
      check(askedOwn.isNotEmpty).equals(takes);
    });
  }

  test(
    'with none chosen, no Computer is offered on one that is switched on',
    () async {
      container.read(selectedTerminalIdProvider.notifier).clear();
      check(await computer.status('chat-1'))
          .equals(const ComputerStatus(enabled: true));
      check(askedOwn).isEmpty();
    },
  );

  group('where each saved chat has its own terminal,', () {
    setUp(() {
      web.ownIsOn = false;
      eachItsOwn = true;
    });

    Future<(String?, String?, bool, String?)> of(String chatId) async => (
      (await composer.options(
        ComposerOptionsQuery(
          chatId: chatId,
          modelId: agents[chatId.split('@').first],
        ),
      )).chatTerminal
          ?.id,
      (await terminals.servers(chatId)).selectedId,
      (await computer.status(chatId)).desktop,
      (await composer.skills(
        '',
        onTerminalOf: ComposerOptionsQuery(chatId: chatId),
      )).items.firstOrNull?.id,
    );

    for (final (what, chatId, on) in [
      ('kept with it', 'chat@loom', ('loom', 'loom', true, 'terminal:weave')),
      ('none, kept with it', 'chat@', (null, null, false, null)),
      ('kept, but gone', 'chat@gone', (null, null, false, null)),
      ('not kept: the one for all', 'chat-1', ('quay', 'quay', true, 'terminal:chart')),
      ('its folder\'s', 'in-shed@quay', (null, 'loom', true, 'terminal:weave')),
      ('its agent\'s', 'agent-alone@quay', (null, 'loom', true, 'terminal:weave')),
    ]) {
      test('its menu, files, Computer and skills are on it: $what', () async {
        check(await of(chatId)).equals(on);
      });
    }

    Future<ChatTerminal?> ticked(String chatId) async =>
        (await composer.options(ComposerOptionsQuery(chatId: chatId)))
            .chatTerminal;

    test('with nothing chosen for all, the one that the account\'s settings '
        'switch on is ticked where a chat says nothing', () async {
      web.ownIsOn = true;
      container.read(selectedTerminalIdProvider.notifier).clear();
      final everyones = (await terminals.servers('chat-1')).selectedId;
      check(everyones).isNotNull();
      check(await ticked('chat-1')).equals(ChatTerminal(id: everyones));
      check(await ticked('chat@')).equals(const ChatTerminal());
      // The server's own can't be read: this one is none of them.
      web.terminalsFail = true;
      check(await ticked('chat-1')).equals(ChatTerminal(id: everyones));
    });

    test('the terminal that is switched on is ticked for the account that asked '
        'alone', () async {
      web.ownIsOn = true;
      container.read(selectedTerminalIdProvider.notifier).clear();
      var asked = 0;
      web.onTerminals = () {
        if (++asked == 1) container.invalidate(openWebUiAuthSessionEpochProvider);
      };
      await check(ticked('chat-1')).throws<RpcError>();
      check(asked).isGreaterOrEqual(1);
    });

    test('a pick stays ticked while the terminals can\'t be read', () async {
      await terminals.select('kiln', scopeId: 'chat@loom');
      web.terminalsFail = true;
      check(await ticked('chat@loom')).equals(const ChatTerminal(id: 'kiln'));
      check(await ticked('other@loom')).equals(const ChatTerminal());
    });

    test('one of the account\'s own is ticked in no chat where the server takes '
        'none, switched on or chosen for all', () async {
      web.ownIsOn = true;
      serverVersion = '0.14.3';
      container.invalidate(backendConfigProvider);
      await container.read(backendConfigProvider.future);
      final chosen = container.read(selectedTerminalIdProvider.notifier);
      for (final choose in [chosen.clear, () => chosen.set(web.own)]) {
        choose();
        check(await ticked('chat-1')).equals(const ChatTerminal());
      }
    });

    // No server that keeps a chat's terminal takes one of the account's own.
    test('a chat kept on one of the account\'s own is on none', () async {
      serverVersion = '0.14.3';
      container.invalidate(backendConfigProvider);
      await container.read(backendConfigProvider.future);
      check(await of('chat@${web.own}')).equals((null, null, false, null));
      check(askedOwn).isEmpty();
    });

    test('a pick there is that chat\'s alone, and one refused is taken back',
        () async {
      final everyones = (await terminals.servers('')).selectedId;
      await terminals.select('kiln', scopeId: 'chat@loom');
      check((await of('chat@loom')).$1).equals('kiln');
      check((await of('chat-1')).$1).equals('quay');
      check((await terminals.servers('')).selectedId).equals(everyones);

      await check(terminals.select('gone', scopeId: 'chat@loom'))
          .throws<RpcError>();
      check((await of('chat@loom')).$1).equals('kiln');
      await terminals.select(null, scopeId: 'chat@loom');
      check(await of('chat@loom')).equals((null, null, false, null));
      await check(terminals.select('gone', scopeId: 'chat-1'))
          .throws<RpcError>();
      check((await of('chat-1')).$1).equals('quay');

      // One in a new chat is for every chat that says nothing itself.
      await terminals.select('loom');
      check((await of('chat-1')).$1).equals('loom');
      check((await of('chat@quay')).$1).equals('quay');
    });
  });

  test('where the server keeps none with its chats, a pick is for all', () async {
    web.ownIsOn = false;
    await terminals.select('loom', scopeId: 'chat-1');
    check((await terminals.servers('chat-2')).selectedId).equals('loom');
    check(
      (await composer.options(const ComposerOptionsQuery(chatId: 'chat-1')))
          .chatTerminal,
    ).isNull();
  });
}
