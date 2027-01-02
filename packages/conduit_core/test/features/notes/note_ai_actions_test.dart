import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/direct_connections/direct_connections.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/features/notes/services/note_ai_actions.dart';
import 'package:conduit_core/features/terminal/models/terminal_agent_model.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/server_user_settings.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

class _AiApi extends ApiService {
  _AiApi({this.title, this.enhanced, this.error})
    : super(
        serverConfig: const ServerConfig(
          id: 'server-1',
          name: 'Test',
          url: 'https://example.com',
        ),
        workerManager: WorkerManager(),
      );

  final String? title;
  final String? enhanced;
  final Object? error;
  final requests = <({String kind, String content, String modelId})>[];

  @override
  Future<String?> generateNoteTitle(
    String content, {
    required String modelId,
  }) async {
    requests.add((kind: 'title', content: content, modelId: modelId));
    final failure = error;
    if (failure != null) throw failure;
    return title;
  }

  @override
  Future<String?> enhanceNoteContent(
    String content, {
    required String modelId,
  }) async {
    requests.add((kind: 'enhance', content: content, modelId: modelId));
    final failure = error;
    if (failure != null) throw failure;
    return enhanced;
  }
}

class _FixedModel extends SelectedModel {
  _FixedModel(this._model);

  final Model? _model;

  @override
  Model? build() => _model;
}

class _Listed extends Models {
  _Listed(this._models);

  final List<Model>? _models;

  @override
  Future<List<Model>> build() async => _models ?? (throw StateError('offline'));
}

class _Awaited extends Models {
  _Awaited(this._models);

  final Future<List<Model>> _models;

  @override
  Future<List<Model>> build() => _models;
}

class _AccountSettings extends PersonalizationSettings {
  _AccountSettings(this._model);

  final String? _model;

  @override
  Future<ServerUserSettings> build() async =>
      ServerUserSettings(defaultModelIds: [?_model]);
}

/// [listed] null: the list can't be read.
ProviderContainer _container({
  ApiService? api,
  Model? model,
  List<Model>? listed = const [],
  String? conduitsDefault,
  String? accountsDefault,
}) {
  final container = ProviderContainer(
    retry: (_, _) => null,
    overrides: [
      apiServiceProvider.overrideWithValue(api),
      selectedModelProvider.overrideWith(() => _FixedModel(model)),
      modelsProvider.overrideWith(() => _Listed(listed)),
      openWebUiAccountAvailableProvider.overrideWithValue(true),
      appSettingsProvider.overrideWithValue(
        AppSettings(defaultModel: conduitsDefault),
      ),
      personalizationSettingsProvider.overrideWith(
        () => _AccountSettings(accountsDefault),
      ),
    ],
  );
  addTearDown(container.dispose);
  return container;
}

void main() {
  const model = Model(id: 'gpt-test', name: 'GPT Test');

  group('generateNoteTitle', () {
    test('asks the selected model with the trimmed markdown', () async {
      final api = _AiApi(title: 'Weekly sync');
      final result = await generateNoteTitle(
        _container(api: api, model: model),
        '  # Notes\n\nagenda  ',
      );

      check(result.outcome).equals(NoteAiOutcome.done);
      check(result.text).equals('Weekly sync');
      check(api.requests.single.kind).equals('title');
      check(api.requests.single.content).equals('# Notes\n\nagenda');
      check(api.requests.single.modelId).equals('gpt-test');
    });

    test('needs content, a model and a server, in that order', () async {
      final api = _AiApi(title: 'x');
      check(
        (await generateNoteTitle(
          _container(api: api, model: model),
          '  \n',
        )).outcome,
      ).equals(NoteAiOutcome.noContent);
      check((await generateNoteTitle(_container(api: api), 'text')).outcome)
          .equals(NoteAiOutcome.noModel);
      check((await generateNoteTitle(_container(model: model), 'text')).outcome)
          .equals(NoteAiOutcome.unavailable);
      check(api.requests).isEmpty();
    });

    test('an empty answer changes nothing', () async {
      final result = await generateNoteTitle(
        _container(
          api: _AiApi(title: ''),
          model: model,
        ),
        'text',
      );
      check(result.outcome).equals(NoteAiOutcome.empty);
    });

    test('a failed request is reported, not thrown', () async {
      final result = await generateNoteTitle(
        _container(
          api: _AiApi(error: StateError('502')),
          model: model,
        ),
        'text',
      );
      check(result.outcome).equals(NoteAiOutcome.failed);
    });
  });

  group('the model asked', () {
    Model direct(String profile, String id) =>
        DirectModelRegistry().replaceProfileModels(
          DirectConnectionProfile(
            id: profile,
            name: profile,
            adapterKey: 'ollama',
            baseUrl: 'http://localhost:11434',
          ),
          [DirectRemoteModel(id: id)],
        ).single;
    final hermes = hermesSyntheticModel();
    final ollama = direct('workshop', 'llama');
    const agent = Model(
      id: '${kTerminalAgentModelPrefix}dock:codex:gpt',
      name: 'Agent',
    );
    const gull = Model(id: 'gull', name: 'Gull');
    const owl = Model(id: 'owl', name: 'Owl');
    const hidden = Model(
      id: 'heron',
      name: 'Heron',
      metadata: {
        'info': {
          'meta': {'hidden': true},
        },
      },
    );
    final all = [hermes, ollama, gull, owl];

    for (final (what, chosen, conduits, accounts, listed, asked) in [
      ('the one chosen for chats', owl, 'gull', null, all, 'owl'),
      (
        'the one chosen, hidden from the list',
        hidden,
        null,
        null,
        all,
        'heron',
      ),
      for (final (name, other) in [
        ('a Hermes one', hermes),
        ('a Direct one', ollama),
        ('none', null),
      ]) ...[
        ('Conduit\'s default for $name', other, 'owl', 'gull', all, 'owl'),
        ('the account\'s default for $name', other, null, 'owl', all, 'owl'),
        ('the server\'s first for $name', other, null, null, all, 'gull'),
      ],
      (
        'the account\'s where Conduit\'s is of another backend',
        ollama,
        hermes.id,
        'owl',
        all,
        'owl',
      ),
      (
        'the first where the default is gone',
        hermes,
        'wren',
        null,
        all,
        'gull',
      ),
      ('none of another backend', hermes, null, null, [hermes, ollama], null),
    ]) {
      test('is $what', () async {
        final api = _AiApi(title: 'Tides', enhanced: 'Tides');
        final container = _container(
          api: api,
          model: chosen,
          listed: listed,
          conduitsDefault: conduits,
          accountsDefault: accounts,
        );
        final results = [
          await generateNoteTitle(container, 'High at six'),
          await enhanceNote(container, 'High at six'),
        ];
        check([for (final request in api.requests) request.modelId])
            .deepEquals([?asked, ?asked]);
        final outcome = asked == null
            ? NoteAiOutcome.noModel
            : NoteAiOutcome.done;
        check([for (final result in results) result.outcome])
            .deepEquals([outcome, outcome]);
      });
    }

    test('is no terminal\'s coding agent', () async {
      final api = _AiApi(title: 'Tides');
      final container = _container(
        api: api,
        model: agent,
        listed: [agent, gull],
      );
      check(isTerminalAgentModel(agent)).isTrue();
      await generateNoteTitle(container, 'High at six');
      check(api.requests.single.modelId).equals('gull');
    });

    test('isn\'t known while the list can\'t be read', () async {
      final api = _AiApi();
      final result = await enhanceNote(
        _container(api: api, model: hermes, listed: null),
        'High at six',
      );
      check(result.outcome).equals(NoteAiOutcome.failed);
      check(api.requests).isEmpty();
    });
  });

  test('nothing is asked once the server\'s client was replaced meanwhile', () async {
    final before = _AiApi(enhanced: 'Better');
    final after = _AiApi(enhanced: 'Better');
    ApiService client = before;
    final list = Completer<List<Model>>();
    final container = ProviderContainer(
      overrides: [
        apiServiceProvider.overrideWith((_) => client),
        selectedModelProvider.overrideWith(() => _FixedModel(null)),
        modelsProvider.overrideWith(() => _Awaited(list.future)),
        openWebUiAccountAvailableProvider.overrideWithValue(true),
        appSettingsProvider.overrideWithValue(const AppSettings()),
        personalizationSettingsProvider.overrideWith(
          () => _AccountSettings(null),
        ),
      ],
    );
    addTearDown(container.dispose);
    final asked = enhanceNote(container, 'High at six');
    client = after;
    container.invalidate(apiServiceProvider);
    list.complete([model]);
    check((await asked).outcome).equals(NoteAiOutcome.unavailable);
    check([...before.requests, ...after.requests]).isEmpty();
  });

  group('enhanceNote', () {
    test('returns the enhanced markdown', () async {
      final api = _AiApi(enhanced: '# Better\n\n- [ ] follow up');
      final result = await enhanceNote(
        _container(api: api, model: model),
        'rough notes',
      );

      check(result.outcome).equals(NoteAiOutcome.done);
      check(result.text).equals('# Better\n\n- [ ] follow up');
      check(api.requests.single.kind).equals('enhance');
    });

    test('a null answer changes nothing', () async {
      final result = await enhanceNote(
        _container(api: _AiApi(), model: model),
        'rough notes',
      );
      check(result.outcome).equals(NoteAiOutcome.empty);
    });
  });
}
