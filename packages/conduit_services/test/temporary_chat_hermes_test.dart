@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/database_provider.dart'
    show openWebUiCertifiedDatabaseServerProvider;
import 'package:conduit_core/ports/log_sink.dart';
import 'package:conduit_core/features/push/providers/push_providers.dart'
    show hermesSessionWatchWithoutPush;
import 'package:conduit_core/providers/app_providers.dart'
    show modelsProvider, shownChatsProvider;
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_hermes_server.dart';
import 'support/fake_owui_auth_server.dart';

/// Hermes keeps every chat as a session: a window's new temporary chat does not
/// start there, and an open one goes there only after a yes.
void main() {
  test('a window\'s temporary chat and Hermes', () async {
    final log = _Log();
    DebugLogger.sink = log;
    addTearDown(() => DebugLogger.sink = const NullLogSink());
    final folder = Directory.systemTemp.createTempSync('hermes-temporary');
    addTearDown(() => folder.deleteSync(recursive: true));
    final runtime = await startTestCore(
      folder,
      overrides: hermesSessionWatchWithoutPush(),
    );
    addTearDown(runtime.dispose);
    final container = runtime.container;
    final owui = await FakeOwuiAuthServer.start(
      users: const {
        'ada@example.com': (id: 'user-ada', name: 'Ada', password: 'pw-ada'),
      },
    );
    addTearDown(owui.close);
    owui.models = const <String>['harbor-model'];
    final heron = await FakeHermesServer.start();
    addTearDown(heron.close);

    final events = EventBus();
    final hermes = HermesService(container, events: events);
    final turns = TurnsService(container, events, hermes: hermes);
    addTearDown(turns.dispose);
    final admin = HermesAdminService(container, hermes: hermes);
    addTearDown(admin.dispose);
    final accounts = AccountsService(container, events: events, turns: turns);
    addTearDown(accounts.dispose);
    final auth = AuthService(container);
    addTearDown(auth.dispose);
    final finished = StreamController<TurnFinished>.broadcast();
    addTearDown(finished.close);
    events.tap((event, _, payload) {
      if (event != ConduitEvents.turnFinished) return;
      finished.add(TurnFinished.fromJson(payload));
    });

    await accounts.add(
      AddAccount(
        server: ServerDraft(name: 'Lab', url: owui.url),
        force: true,
      ),
    );
    await auth.loginWithPassword(
      const PasswordLogin(username: 'ada@example.com', password: 'pw-ada'),
    );
    final id = (await accounts.list()).activeAccountId;
    final certified = Completer<void>();
    final watch = container.listen<String?>(
      openWebUiCertifiedDatabaseServerProvider,
      (_, next) {
        if (next == id && !certified.isCompleted) certified.complete();
      },
      fireImmediately: true,
    );
    await certified.future;
    watch.close();
    await admin.activate(
      (await admin.saveConnection(
        HermesConnectionEdit(
          name: 'Heron',
          baseUrl: heron.baseUrl,
          apiKey: heron.key,
        ),
      )).savedId!,
    );
    await readSettled(container, modelsProvider.future);
    final agent = (await ModelsService(container).list()).models
        .firstWhere((model) => model.id.startsWith('hermes:agent:'))
        .id;

    Future<String> say(
      String text,
      String model, {
      String? chatId,
      String? agreement,
    }) async {
      final done = finished.stream.first..ignore();
      final sent = await turns.send(
        SendTurn(
          text: text,
          model: model,
          chatId: chatId,
          temporary: chatId == null,
          earlierMessages: agreement,
        ),
      );
      check((await done).ok).isTrue();
      await turns.settled(sent.chatId);
      return sent.chatId;
    }

    /// The args of the refusal [turn] meets.
    Future<Map<String, String>> refusal(Future<Object?> turn) async {
      late final Map<String, String> args;
      await check(turn)
          .throws<RpcError>((it) => it.has((e) => args = e.args, 'args'));
      return args;
    }

    check(await refusal(say('Herons?', agent)))
        .deepEquals({'reason': 'hermesTemporaryChat'});
    check(heron.sessions).isEmpty();

    final chat = await say('Herons?', 'harbor-model');
    final question = await refusal(say('Egrets?', agent, chatId: chat));
    check(question)
      ..['reason'].equals('earlierMessagesNotSent')
      ..['server'].equals('Heron')
      ..['hermesKeeps'].equals('true')
      ..not((it) => it.containsKey('staysHere'));
    check(heron.sessions).isEmpty();

    check(
      await say(
        'Egrets?',
        agent,
        chatId: chat,
        agreement: question['agreement'],
      ),
    ).equals(chat);
    check(heron.runRequests).length.equals(1);
    final MapEntry(key: session, value: kept) = heron.sessions.entries.single;
    check(kept['title']).equals('Egrets?');
    // Read in that chat while it is on screen, and not once it is left.
    Future<bool?> unread() async =>
        (await hermes.sessions()).sessions
            .singleWhere((row) => row.id == session)
            .unread;
    void show(String? chatId) {
      container.read(shownChatsProvider.notifier).show('w/main', chatId);
      hermes.setShown('w/main', chatId);
    }

    /// What Hermes is told of [act]: a row on screen is said to be read before
    /// Hermes has heard of it.
    Future<(String, bool)> told(Future<void> Function() act) async {
      final marked = Completer<(String, bool)>();
      heron.onReadState = (id, unread) => marked.complete((id, unread));
      await act();
      final mark = await marked.future;
      heron.onReadState = null;
      return mark;
    }

    kept['last_read_at'] = 0.0;
    check(await unread()).equals(true);
    check(await told(() async => show(chat))).equals((session, false));
    check(await unread()).equals(false);
    show(null);
    // Its scope closed, the chat is read from what the services keep of it.
    turns.forgetIdle(chat);
    kept['last_read_at'] = 0.0;
    check(await unread()).equals(true);
    check(await told(() async => show(chat))).equals((session, false));

    // Another Hermes has a session of the same id, which is not this chat's.
    final connection = (await admin.connections()).connections.single.id;
    final egret = await FakeHermesServer.start();
    addTearDown(egret.close);
    egret.sessions[session] = {...kept, 'last_read_at': 0.0};
    var marks = 0;
    egret.onReadState = (_, _) => marks++;
    await admin.activate(
      (await admin.saveConnection(
        HermesConnectionEdit(
          name: 'Egret',
          baseUrl: egret.baseUrl,
          apiKey: egret.key,
        ),
      )).savedId!,
    );
    check(await unread()).equals(true);
    await pumpEventQueue();
    check(marks).equals(0);
    await admin.activate(connection);
    show(null);
    // Its session closed and the chat read from what the services keep of it.
    turns.forgetIdle(chat);
    await say('And owls?', agent, chatId: chat);
    check(heron.runRequests).length.equals(2);
    // Both in the session the chat began, until Hermes has it no more.
    check(heron.runRequests.map((run) => run['session_id']).toSet())
        .deepEquals({session});

    heron.sessions.remove(session);
    await say('And terns?', agent, chatId: chat);
    check(heron.sessions.keys.single).not((it) => it.equals(session));
    check(heron.runRequests.last['session_id'])
        .equals(heron.sessions.keys.single);

    // What Hermes said has not been to the account's server.
    final back = await refusal(say('And gulls?', 'harbor-model', chatId: chat));
    check(back)
      ..['reason'].equals('earlierMessagesNotSent')
      ..['server'].equals('Lab')
      ..not((it) => it.containsKey('hermesKeeps'));
    // Stored nowhere: storing an answer isn't tried, nor told as failed.
    check(log.errors.where((said) => said.contains('persistence'))).isEmpty();
  });
}

final class _Log implements LogSink {
  final errors = <String>[];

  @override
  bool get isVerbose => true;

  @override
  void write(
    LogLevel level,
    String message, {
    String? scope,
    Object? error,
    StackTrace? stackTrace,
  }) {
    if (level == LogLevel.error) errors.add(message);
  }
}
