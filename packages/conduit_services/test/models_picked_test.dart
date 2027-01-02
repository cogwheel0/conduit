import 'package:checks/checks.dart';
import 'package:conduit_core/auth/api_auth_interceptor.dart';
import 'package:conduit_core/features/terminal/models/terminal_models.dart';
import 'package:conduit_core/features/terminal/providers/terminal_providers.dart';
import 'package:conduit_core/features/terminal/services/terminal_service.dart';
import 'package:conduit_core/features/tools/providers/tools_providers.dart';
import 'package:conduit_core/models/machine_id.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/server_user_settings.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_protocol/conduit_protocol.dart' hide ReviewerMode;
import 'package:conduit_services/conduit_services.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/fake.dart';
import 'package:test/test.dart';

const _usual = 'usual';
const _kestrel = 'kestrel';
const _owl = 'owl';

/// A coding agent on the terminal north.
const _agent = 'agent:north:codex:gpt-test';

final _north = TerminalServerInfo(
  kind: TerminalServerKind.system,
  selectionId: 'north',
  systemServerId: 'north',
  name: 'North bench',
  baseUrl: Uri.parse('http://127.0.0.1:9/north'),
);

/// The server's own terminals, read afresh.
class _Terminals extends Fake implements TerminalService {
  _Terminals(this.now);
  final List<TerminalServerInfo> Function() now;

  @override
  Future<List<TerminalServerInfo>> getSystemTerminalServers() async => now();
}

/// A server whose terminal north offers the coding agent.
class _AgentsApi extends ApiService {
  _AgentsApi()
    : super(
        serverConfig: const ServerConfig(
          id: 'home',
          name: 'Home',
          url: 'https://home.invalid',
        ),
        workerManager: WorkerManager(),
      );

  /// Runs while the agents are asked for.
  void Function()? asked;

  @override
  Future<List<Model>> getModels({
    bool includeHidden = false,
    ApiAuthSnapshot? authSnapshot,
  }) async => const [];

  @override
  Future<List<Model>> getTerminalAgentModels({
    required String terminalId,
    String? chatId,
    String? cwd,
    String? terminalName,
    bool forAutomation = false,
    String? automationId,
    ApiAuthSnapshot? authSnapshot,
  }) async {
    asked?.call();
    return [
      if (terminalId == 'north') const Model(id: _agent, name: 'Codex'),
    ];
  }
}

/// What the server offers; its first is the account's usual one.
class _Offered extends Models {
  _Offered(this.ids);
  final List<String> ids;

  @override
  Future<List<Model>> build() async => [
    for (final id in ids) Model(id: id, name: id),
  ];
}

class _NoReviewer extends ReviewerMode {
  @override
  bool build() => false;
}

/// The windows' boxes for a new chat (New Chat, Quick Ask, a folder's page)
/// share one place for a pick. A message says which was picked in its own.
void main() {
  late List<String> offered;
  late List<TerminalServerInfo> terminals;
  ApiService? api;
  late bool ownTerminals;

  /// The terminal that the server keeps with each chat.
  String? stored;
  late ServerUserSettings ofTheAccount;
  late ModelsService models;
  late ProviderContainer container;

  setUp(() {
    // Who is in charge is read there, not what another file left.
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    addTearDown(PreferencesStore.debugReset);
    offered = [_usual, _kestrel, _owl];
    terminals = [_north];
    api = null;
    ownTerminals = false;
    stored = null;
    ofTheAccount = const ServerUserSettings();
    container = ProviderContainer(
      overrides: [
        modelsProvider.overrideWith(() => _Offered(offered)),
        apiServiceProvider.overrideWith((ref) => api),
        terminalAgentsSupportedProvider.overrideWithValue(true),
        chatsHaveTheirOwnTerminalProvider.overrideWith((ref) => ownTerminals),
        terminalAvailableServersProvider.overrideWith((ref) async => terminals),
        terminalServiceProvider.overrideWithValue(_Terminals(() => terminals)),
        reviewerModeProvider.overrideWith(_NoReviewer.new),
        personalizationSettingsProvider.overrideWithBuild(
          (_, _) => ofTheAccount,
        ),
        openWebUiAccountAvailableProvider.overrideWithValue(true),
        loadConversationProvider.overrideWith(
          (ref, id) async => Conversation(
            id: id,
            title: 'Tides',
            createdAt: DateTime.utc(2026),
            updatedAt: DateTime.utc(2026),
            metadata: {kChatMachineMetadataKey: ?stored},
          ),
        ),
      ],
    );
    addTearDown(container.dispose);
    models = ModelsService(container);
  });

  String? pickedIn(String chat) => models.pickedIn(chat)?.id;

  /// Sends a first message, or a comparison's, whose first model is [model],
  /// from a box in which [picked] was.
  Future<void> send(
    String chat, {
    required String model,
    String? picked,
    bool temporary = false,
  }) async {
    final sending = await models.sending(
      null,
      picked: picked,
      temporary: temporary,
    );
    models.sent(
      sending,
      toChat: chat,
      model: await models.modelOf(sending, model),
    );
  }

  test('the coding agents in a chat are those of the terminal it was put on, '
      'and a pick there says that they changed', () async {
    api = _AgentsApi();
    container.invalidate(apiServiceProvider);
    final changed = <String>[];
    final bus = EventBus()..tap((event, _, _) => changed.add(event));
    final told = ModelsService(container, events: bus);
    Future<List<String>> agents(String chat) async => [
      for (final agent
          in (await told.list(ModelListQuery(chatId: chat))).agents)
        agent.id,
    ];
    check(await agents('tides')).isEmpty();
    await pumpEventQueue();
    changed.clear();

    container.read(chatTerminalPicksProvider.notifier).pick('tides', 'north')(
          taken: true,
        );
    check(changed).contains(ConduitEventSpecs.modelsChanged.name);
    check(await agents('tides')).deepEquals([_agent]);
    check(await agents('kelp')).isEmpty();

    container.read(selectedTerminalIdProvider.notifier).set('north');
    container.read(chatTerminalPicksProvider.notifier).pick('tides', null)(
          taken: true,
        );
    check(await agents('tides')).isEmpty();
    check(await agents('kelp')).deepEquals([_agent]);
  });

  test('a chat that is put on another terminal elsewhere while its models are listed '
      'has none of the agents of the one it was on', () async {
    final server = _AgentsApi();
    api = server;
    stored = 'north';
    container.invalidate(apiServiceProvider);
    Future<List<String>> agents() async => [
      for (final agent
          in (await models.list(const ModelListQuery(chatId: 'tides'))).agents)
        agent.id,
    ];
    check(await agents()).deepEquals([_agent]);
    server.asked = () {
      stored = 'quay';
      container.invalidate(loadConversationProvider);
    };
    check(await agents()).isEmpty();
  });

  for (final eachItsOwn in [true, false]) {
    test('a coding agent picked in a saved chat takes that chat to its terminal, '
        '${eachItsOwn ? 'and no other' : 'and the others, where there is one '
              'for all'}', () async {
      api = _AgentsApi();
      ownTerminals = eachItsOwn;
      container.invalidate(apiServiceProvider);
      final picks = container.read(chatTerminalPicksProvider.notifier);
      if (eachItsOwn) {
        picks.pick('tides', 'north')(taken: true);
      } else {
        container.read(selectedTerminalIdProvider.notifier).set('north');
      }
      await models.select(_agent, chatId: 'tides');
      check(pickedIn('tides')).equals(_agent);
      check(container.read(chatTerminalPicksProvider))
          .deepEquals({if (eachItsOwn) 'tides': 'north'});
      check(container.read(selectedTerminalIdProvider))
          .equals(eachItsOwn ? null : 'north');
      check(container.read(selectedModelProvider)?.id)
          .equals(eachItsOwn ? null : _agent);

      // One that said nothing keeps the agent's when the one for all changes.
      container.read(selectedTerminalIdProvider.notifier).set('north');
      await models.select(_agent, chatId: 'kelp');
      check(container.read(chatTerminalPicksProvider)).deepEquals({
        if (eachItsOwn) ...{'tides': 'north', 'kelp': 'north'},
      });
    });
  }

  /// What still waits for a chat: the next one takes it.
  Future<String?> waiting() async {
    await send('next', model: _usual);
    return pickedIn('next');
  }

  test('a pick waits in its box while another box sends', () async {
    await models.select(_kestrel);
    await send('quick', model: _owl, picked: '');
    check(pickedIn('quick')).isNull();

    await send('new', model: _kestrel, picked: _kestrel);
    check(pickedIn('new')).equals(_kestrel);
    check(await waiting()).isNull();
  });

  test('a chat goes on with the model picked for it, whatever its first '
      'message went to', () async {
    await models.select(_kestrel);
    await send('new', model: _owl, picked: _kestrel);
    check(pickedIn('new')).equals(_kestrel);
    check(await waiting()).isNull();
  });

  test('two boxes each keep the pick of their own', () async {
    await models.select(_kestrel);
    await models.select(_owl);
    // The first box's chat gets the first pick, by its id.
    await send('first', model: _kestrel, picked: _kestrel);
    check(pickedIn('first')).equals(_kestrel);
    await send('second', model: _owl, picked: _owl);
    check(pickedIn('second')).equals(_owl);
    check(await waiting()).isNull();
  });

  test('a pick that is gone by then is no chat\'s', () async {
    offered = [_usual, _owl];
    await models.select(_owl);
    await send('new', model: _usual, picked: _kestrel);
    check(pickedIn('new')).isNull();
    check(await waiting()).equals(_owl);
  });

  test('a caller that does not say hands New Chat\'s pick on', () async {
    await models.select(_kestrel);
    await send('new', model: _owl);
    check(pickedIn('new')).equals(_kestrel);
    check(await waiting()).isNull();
  });

  // The Mac says a box's agent twice: as its pick, and as the turn's model.
  for (final (what, kept) in [
    ('waits in New Chat', _agent),
    ("gave way to another box's pick", _owl),
  ]) {
    for (final (how, selected, gone) in [
      ('its terminal selected', 'north', false),
      ('another terminal selected', 'south', true),
      ('its terminal gone from the server', 'north', true),
    ]) {
      test('a coding agent that $what, $how, is '
          '${gone ? "refused, and no chat's" : "the chat's"}', () async {
        api = _AgentsApi();
        container.invalidate(apiServiceProvider);
        container.read(selectedTerminalIdProvider.notifier).set('north');
        await models.select(kept);
        container.read(selectedTerminalIdProvider.notifier).set(selected);
        if (gone && selected == 'north') {
          terminals = [];
          container.invalidate(terminalAvailableServersProvider);
        }
        await container.read(terminalAvailableServersProvider.future);

        final sent = send('new', model: _agent, picked: _agent);
        if (gone) {
          await check(sent).throws<RpcError>(
            (it) => it
              ..has((e) => e.code, 'code').equals(ConduitErrorCodes.notFound)
              ..has((e) => e.args['model'], 'model').equals(_agent),
          );
        } else {
          await sent;
        }
        check(pickedIn('new')).equals(gone ? null : _agent);
        check(await waiting()).equals(kept == _owl ? _owl : null);
        // A message that goes elsewhere for itself alone leaves none, either.
        await send('aside', model: _usual, picked: _agent);
        check(pickedIn('aside')).equals(gone ? null : _agent);
      });
    }
  }

  test('a comparison, which runs on its own models, leaves its chat no agent '
      'that is gone', () async {
    container.read(selectedTerminalIdProvider.notifier).set('south');
    final sending = await models.sending(null, picked: _agent);
    models.sent(sending, toChat: 'new', model: _agent);
    check(pickedIn('new')).isNull();
  });

  test('a temporary chat gets no coding agent', () async {
    container.read(selectedTerminalIdProvider.notifier).set('north');
    for (final picked in [_agent, null]) {
      await send('passing', model: _agent, picked: picked, temporary: true);
      check(pickedIn('passing')).isNull();
    }
  });

  test('a turn that names no model runs on the pick it names', () async {
    await models.select(_owl);
    Future<String?> runs(String? picked) async =>
        models.modelOf(await models.sending(null, picked: picked));
    check(await runs(_kestrel)).equals(_kestrel);
    check(await runs(_owl)).equals(_owl);
    check(await runs(null)).equals(_owl);
    // Its box's own pick, where that could not be listed: never the usual
    // model unasked.
    check(await runs('')).equals(_owl);
  });

  test(
    'a temporary turn that names no model runs on no coding agent',
    () async {
      container.read(selectedTerminalIdProvider.notifier).set('north');
      final turn = await models.sending(null, temporary: true, picked: _agent);
      check(await models.modelOf(turn)).equals(_usual);
    },
  );

  // The phones have the same order: new_chat_default_test.dart in the core.
  for (final (what, conduits, accounts, pickedHere, named, then)
      in <(String, String?, String?, String?, String?, String)>[
        (
          'what a message names, its folder\'s say',
          _usual,
          null,
          _owl,
          'gull',
          'gull',
        ),
        ('the pick made in it', _usual, null, _owl, null, _owl),
        ('the Default Model', _usual, null, null, null, _usual),
        (
          'the one of Conduit before the account\'s',
          _usual,
          _owl,
          null,
          null,
          _usual,
        ),
        ('the account\'s', null, _owl, null, null, _owl),
        ('the last pick, with none set', null, null, null, null, _kestrel),
        (
          'the last pick, the one set being gone',
          'heron',
          null,
          null,
          null,
          _kestrel,
        ),
      ]) {
    for (final temporary in [false, true]) {
      test('a ${temporary ? 'temporary' : 'new'} chat is on $what', () async {
        offered = [_usual, _kestrel, _owl, 'gull'];
        ofTheAccount = ServerUserSettings(defaultModelIds: [?accounts]);
        await container.read(personalizationSettingsProvider.future);
        await container
            .read(appSettingsProvider.notifier)
            .setDefaultModel(conduits);
        final models = ModelsService(container, windowsPickModels: true);
        await models.select(_kestrel, chatId: 'another');
        if (pickedHere != null) {
          await models.select(pickedHere, temporary: temporary);
        }
        final listed = await models.list(ModelListQuery(temporary: temporary));
        if (named == null) check(listed.selectedId).equals(then);
        // The picker has the same one at hand.
        check(listed.defaultId)
            .equals(offered.contains(conduits) ? conduits : accounts);
        final sending = await models.sending(null, temporary: temporary);
        check(await models.modelOf(sending, named)).equals(then);
        // The chat it was picked in stays on it.
        check(await models.modelFor('another')).equals(_kestrel);
      });
    }
  }
}
