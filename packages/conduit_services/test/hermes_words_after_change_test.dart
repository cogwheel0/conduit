@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_hermes_gateway.dart';

const _chat = 'local:hermes_stored-1';

/// What is asked in a Hermes chat goes out over the gateway's socket, which a change of
/// the connection closes.
void main() {
  late ProviderContainer container;
  late FakeHermesGateway gateway;
  late HermesService hermes;
  late TurnsService turns;
  late HermesCardsService cards;
  late DraftsService drafts;

  Future<void> signsIn(String token, {String url = ''}) => hermes.saveSettings(
    HermesSettingsEdit(
      baseUrl: url.isEmpty ? gateway.baseUrl : url,
      mode: 'desktop',
      legacyToken: token,
    ),
  );

  setUp(() async {
    final folder = Directory.systemTemp.createTempSync('hermes-words');
    addTearDown(() => folder.deleteSync(recursive: true));
    final runtime = await startTestCore(folder);
    addTearDown(runtime.dispose);
    container = runtime.container;
    gateway = await FakeHermesGateway.start();
    gateway.rest['GET /api/sessions/stored-1/messages'] = (_, _) =>
        (200, {'messages': <Object?>[]});
    gateway.answers['config.get'] = (_) => {'value': 'medium'};
    addTearDown(gateway.close);
    final events = EventBus();
    hermes = HermesService(runtime.container, events: events);
    turns = TurnsService(
      runtime.container,
      events,
      uiRequests: UiRequestsService(events),
      hermes: hermes,
    );
    addTearDown(turns.dispose);
    cards = turns.hermesCards = HermesCardsService(
      runtime.container,
      events,
      hold: turns.holdScope,
      release: turns.releaseScope,
      connection: hermes.connection,
    );
    addTearDown(cards.dispose);
    drafts = DraftsService(
      runtime.container,
      temporary: turns.temporary,
      windowsPickModels: true,
      items: DraftItemsService(runtime.container),
    );
    turns
      ..keepsSent = drafts.keepSent
      ..keepsWords = drafts.keepWords;
    cards.keepsWords = drafts.keepWords;
    await signsIn('token-1');
  });

  Future<String> draft() async =>
      (await drafts.get(const DraftRef(chatId: _chat))).text;

  /// Answers nothing that is asked from now on; done once something is.
  Future<void> heldOnce(List<String> methods) {
    final asked = Completer<void>();
    for (final method in methods) {
      gateway.answers[method] = (_) {
        if (!asked.isCompleted) asked.complete();
        return Completer<Object?>().future;
      };
    }
    return asked.future;
  }

  final sends = <(String, String, List<String>, Future<Object?> Function())>[
    for (final kind in ['btw', 'background'])
      (
        '/$kind',
        '/$kind Which tide?',
        ['prompt.$kind'],
        () => cards.ask(
          HermesSideTaskStart(chatId: _chat, kind: kind, text: 'Which tide?'),
        ),
      ),
    (
      '/compress with words',
      '/compress the tides',
      ['session.compress'],
      () => cards.compact(
        const HermesCompact(chatId: _chat, focus: 'the tides'),
      ),
    ),
    (
      'a steer',
      'The low one',
      ['session.steer'],
      () => turns.steer(const SteerTurn(chatId: _chat, text: 'The low one')),
    ),
    (
      'a message',
      'Which tide?',
      ['prompt.submit', 'session.resume'],
      () => turns.send(const SendTurn(chatId: _chat, text: 'Which tide?')),
    ),
  ];
  /// A turn of the chat runs, which a steer goes to.
  Future<void> begins() async {
    final models = ModelsService(container);
    final agent = (await models.list()).models.firstWhere(
      (model) => model.id.startsWith('hermes:'),
    );
    await models.select(agent.id);
    await turns.holdScope(_chat);
    addTearDown(() => turns.releaseScope(_chat));
    final began = Completer<void>();
    gateway.answers['prompt.submit'] = (params) {
      scheduleMicrotask(() {
        gateway.event('${params['session_id']}', 'message.start', {});
        began.complete();
      });
      return {'status': 'streaming'};
    };
    await turns.send(SendTurn(chatId: _chat, text: 'Go', model: agent.id));
    await began.future;
  }

  for (final (what, words, methods, send) in sends) {
    for (final (signsOut, typed) in [
      (false, ''),
      (false, words),
      (false, words.substring(0, words.length - 3)),
      (true, words),
    ]) {
      // A window says itself that a message comes from the draft.
      if (what == 'a message' && typed.isNotEmpty) continue;
      test('$what cut by ${signsOut ? 'a sign-out is gone' : 'another key is in '
                'the draft of its chat'}, where "$typed" was stored', () async {
        if (what == 'a steer') await begins();
        await drafts.save(DraftSave(chatId: _chat, text: typed));
        final asked = heldOnce(methods);
        final sent = check(send()).throws<RpcError>(
          (e) => e
            ..has((e) => e.code, 'code').equals(ConduitErrorCodes.sessionExpired)
            ..has((e) => e.args['connection'], 'connection').isNotNull(),
        );
        await asked;
        signsOut ? await hermes.signOut() : await signsIn('token-2');
        await sent;
        check(await draft()).equals(signsOut ? '' : words);
        check(await draft(), because: 'once').equals(signsOut ? '' : words);
        if (signsOut) {
          await signsIn('token-1');
          check(await draft()).isEmpty();
        }
      });
    }

    // One that is a message stands in its chat then.
    if (what == 'a message') continue;
    test('$what that Hermes refuses is the window\'s to give back', () async {
      if (what == 'a steer') await begins();
      for (final method in methods) {
        gateway.answers[method] = (_) => const FakeRpcRefusal(5000, 'busy');
      }
      await drafts.save(DraftSave(chatId: _chat, text: words));
      try {
        final result = await send();
        check(result).isA<SteerResult>().has((r) => r.accepted, 'accepted').isFalse();
      } on RpcError catch (error) {
        check(error.args['connection']).isNull();
      }
      check(await draft()).equals(words);
      await drafts.save(DraftSave(chatId: _chat, text: words));
      check(await draft(), because: 'once').equals(words);
    });
  }

  for (final (typed, send) in <(String, Future<Object?> Function())>[
    (
      '/bg Which tide?',
      () => cards.ask(
        const HermesSideTaskStart(
          chatId: _chat,
          kind: 'background',
          text: 'Which tide?',
        ),
      ),
    ),
    (
      '/steer The low one',
      () => turns.steer(const SteerTurn(chatId: _chat, text: 'The low one')),
    ),
  ]) {
    test('$typed comes back as it was typed', () async {
      if (typed.startsWith('/steer')) await begins();
      final asked = heldOnce(['prompt.background', 'session.steer']);
      await drafts.save(DraftSave(chatId: _chat, text: typed));
      final sent = check(send()).throws<RpcError>();
      await asked;
      await signsIn('token-2');
      await sent;
      check(await draft()).equals(typed);
    });
  }

  test('/btw cut by a switch to another connection is in the draft of its chat there',
      () async {
    final admin = HermesAdminService(container, hermes: hermes);
    addTearDown(admin.dispose);
    final first = (await admin.connections()).activeId!;
    final other = (await admin.saveConnection(
      HermesConnectionEdit(
        name: 'Mill',
        baseUrl: 'http://127.0.0.1:9',
        mode: 'desktop',
        legacyToken: 'token-3',
      ),
    )).savedId!;
    final asked = heldOnce(['prompt.btw']);
    await drafts.save(const DraftSave(chatId: _chat, text: '/btw Which tide?'));
    final sent = check(
      cards.ask(
        const HermesSideTaskStart(
          chatId: _chat,
          kind: 'btw',
          text: 'Which tide?',
        ),
      ),
    ).throws<RpcError>((e) => e.has((e) => e.args['connection'], 'connection').isNotNull());
    await asked;
    await admin.activate(other);
    await sent;
    await admin.activate(first);
    check(await draft()).equals('/btw Which tide?');
  });

  test('one that Hermes took is out of the draft, and what was typed since stays',
      () async {
    gateway.answers['prompt.btw'] = (_) => {'task_id': 't1'};
    Future<Object?> ask() => cards.ask(
      const HermesSideTaskStart(chatId: _chat, kind: 'btw', text: 'Which tide?'),
    );
    await drafts.save(const DraftSave(chatId: _chat, text: '/btw Which tide?'));
    await ask();
    check(await draft()).isEmpty();
    await drafts.save(const DraftSave(chatId: _chat, text: 'And egrets?'));
    await ask();
    check(await draft()).equals('And egrets?');
  });
}
