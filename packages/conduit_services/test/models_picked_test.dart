import 'package:checks/checks.dart';
import 'package:conduit_core/features/terminal/providers/terminal_providers.dart';
import 'package:conduit_core/features/tools/providers/tools_providers.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

const _usual = 'usual';
const _kestrel = 'kestrel';
const _owl = 'owl';

/// A coding agent on the terminal north.
const _agent = 'agent:north:codex:gpt-test';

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
  late ModelsService models;
  late ProviderContainer container;

  setUp(() {
    offered = [_usual, _kestrel, _owl];
    container = ProviderContainer(
      overrides: [
        modelsProvider.overrideWith(() => _Offered(offered)),
        apiServiceProvider.overrideWithValue(null),
        terminalAvailableServersProvider.overrideWith((ref) async => const []),
        terminalServiceProvider.overrideWithValue(null),
        reviewerModeProvider.overrideWith(_NoReviewer.new),
        openWebUiAccountAvailableProvider.overrideWithValue(true),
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
  }) async {
    final sending = await models.sending(null, picked: picked);
    models.sent(sending, toChat: chat, model: model);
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

  for (final (terminal, keeps) in [('north', _agent), ('south', null)]) {
    test('a coding agent picked in a box is ${keeps == null ? 'no' : 'the'} '
        "chat's with the terminal $terminal selected", () async {
      container.read(selectedTerminalIdProvider.notifier).set(terminal);
      // Another box's pick took its place since.
      await models.select(_owl);
      await send('new', model: _usual, picked: _agent);
      check(pickedIn('new')).equals(keeps);
      check(await waiting()).equals(_owl);
    });
  }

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
}
