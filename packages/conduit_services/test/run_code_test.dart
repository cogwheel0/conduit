@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/database_provider.dart'
    show openWebUiCertifiedDatabaseServerProvider;
import 'package:conduit_core/features/chat/services/code_execution.dart'
    show codeExecutionAvailableProvider;
import 'package:conduit_core/features/direct_connections/services/direct_chat_bridge.dart'
    show kDirectTransport;
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/sync/sync_engine.dart' show syncEngineProvider;
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_owui_auth_server.dart';

/// `chats.runCode`: Run on a code block of an Open WebUI chat, on the
/// server's own engine, as Open WebUI's web client runs it with Jupyter.
void main() {
  late Directory temporary;
  late CoreRuntime runtime;
  late FakeOwuiAuthServer owui;
  late AccountsService accounts;
  late AuthService auth;
  late ChatsService chats;

  const chatId = 'chat-kiln';

  setUp(() async {
    temporary = Directory.systemTemp.createTempSync('run-code');
    addTearDown(() => temporary.deleteSync(recursive: true));
    runtime = await startTestCore(temporary);
    addTearDown(runtime.dispose);
    owui = await FakeOwuiAuthServer.start(
      users: const {
        'ada@example.com': (id: 'user-ada', name: 'Ada', password: 'pw-ada'),
        'bob@example.com': (id: 'user-bob', name: 'Bob', password: 'pw-bob'),
      },
    );
    addTearDown(owui.close);
    owui
      ..models = const <String>['kiln-model']
      ..codeEngine = 'jupyter';
    final events = EventBus();
    accounts = AccountsService(runtime.container, events: events);
    addTearDown(accounts.dispose);
    auth = AuthService(runtime.container);
    addTearDown(auth.dispose);
    chats = ChatsService(
      runtime.container,
      events: events,
      pause: (_) async {},
    );
    addTearDown(chats.dispose);
  });

  Future<void> signIn({
    String email = 'ada@example.com',
    String password = 'pw-ada',
  }) async {
    await accounts.add(
      AddAccount(
        server: ServerDraft(name: 'Studio', url: owui.url),
        force: true,
      ),
    );
    await auth.loginWithPassword(
      PasswordLogin(username: email, password: password),
    );
    final id = (await accounts.list()).activeAccountId!;
    final done = Completer<void>();
    final watch = runtime.container.listen<String?>(
      openWebUiCertifiedDatabaseServerProvider,
      (_, next) {
        if (next == id && !done.isCompleted) done.complete();
      },
      fireImmediately: true,
    );
    await done.future;
    watch.close();
  }

  /// Ada's chat on the server, pulled here.
  Future<void> adasChat() async {
    owui.chats.seed(chatId, userId: 'user-ada', title: 'Kiln notes');
    await runtime.container
        .read(syncEngineProvider.notifier)
        .pullChatNow(chatId);
  }

  Future<RpcError> refusal(Future<Object?> run) async {
    try {
      await run;
    } on RpcError catch (error) {
      return error;
    }
    fail('the run was not refused');
  }

  test('an Open WebUI chat runs a block on the server and reads its output '
      'as plain text', () async {
    owui.codeRunOutput = const <String, dynamic>{
      'stdout': 'kiln at 1220',
      'stderr': '\u001b[0;31mValueError\u001b[0m: cone 6',
      'result': '42',
    };
    await signIn();
    await adasChat();

    final detail = await chats.get(chatId);
    check(detail!.abilities.runCode).isTrue();
    final ran = await chats.runCode(
      const RunCode(chatId: chatId, code: 'print("kiln")'),
    );

    check(owui.codeRuns.single)
      ..has((r) => r.code, 'code').equals('print("kiln")')
      ..has((r) => r.email, 'email').equals('ada@example.com');
    check(ran.stdout).equals('kiln at 1220');
    check(ran.stderr).equals('ValueError: cone 6');
    check(ran.result).equals('42');
  });

  test('a server whose engine is the browser\'s is refused before anything '
      'is sent', () async {
    owui.codeEngine = 'pyodide';
    await signIn();
    await adasChat();

    final error = await refusal(
      chats.runCode(const RunCode(chatId: chatId, code: 'print(1)')),
    );

    check(error.code).equals(ConduitErrorCodes.unsupported);
    check(owui.codeRuns).isEmpty();
  });

  test('an answer that comes back once another account is in charge is '
      'refused, not shown', () async {
    await signIn();
    await adasChat();
    owui.holdCodeRun = Completer<void>();

    final run = refusal(
      chats.runCode(const RunCode(chatId: chatId, code: 'print(1)')),
    );
    await owui.codeRunHeld.future;
    await signIn(email: 'bob@example.com', password: 'pw-bob');
    owui.holdCodeRun!.complete();

    final error = await run;
    check(error.code).equals(ConduitErrorCodes.sessionExpired);
    check(error.args['reason']).equals('account');
    check(owui.codeRuns.single.email).equals('ada@example.com');
  });

  test('a connection lost after the code went out is an unknown '
      'outcome', () async {
    await signIn();
    await adasChat();
    owui.dropCodeRun = true;

    final lost = await refusal(
      chats.runCode(const RunCode(chatId: chatId, code: 'print(1)')),
    );

    check(owui.codeRuns).length.equals(1);
    check(lost.code).equals(ConduitErrorCodes.connectionFailed);
    check(lost.args['outcome']).equals('unknown');
  });

  test('a proxy giving up on a run is an unknown outcome, not a '
      'refusal', () async {
    await signIn();
    await adasChat();
    owui.codeRunStatus = 504;

    final error = await refusal(
      chats.runCode(const RunCode(chatId: chatId, code: 'print(1)')),
    );

    check(owui.codeRuns).length.equals(1);
    check(error.code).equals(ConduitErrorCodes.connectionFailed);
    check(error.args['outcome']).equals('unknown');
  });

  test('a temporary chat the Open WebUI account answered in is the account\'s, '
      'whoever else did; Run needs every answer to be', () async {
    await signIn();
    ChatMessage answer(String id, {String? transport}) => ChatMessage(
      id: id,
      role: 'assistant',
      content: 'Glaze notes.',
      timestamp: DateTime.utc(2026),
      model: 'kiln-model',
      metadata: transport == null
          ? null
          : <String, dynamic>{'transport': transport},
    );
    final temporary = TemporaryChats()
      ..append('local:server', answer('answer-1'))
      ..append('local:direct', answer('answer-2', transport: kDirectTransport))
      ..append('local:both', answer('answer-3'))
      ..append('local:both', answer('answer-4', transport: kDirectTransport));
    final scratch = ChatsService(
      runtime.container,
      temporary: temporary,
      pause: (_) async {},
    );
    addTearDown(scratch.dispose);

    final server = (await scratch.get('local:server'))!.abilities;
    check(server.openWebUi).isTrue();
    check(server.runCode).isTrue();
    final direct = (await scratch.get('local:direct'))!.abilities;
    check(direct.openWebUi).isFalse();
    check(direct.runCode).isFalse();
    final both = (await scratch.get('local:both'))!.abilities;
    check(both.openWebUi).isTrue();
    check(both.runCode).isFalse();
  });

  test('a server that turned code execution off refuses, and the offer '
      'follows it', () async {
    await signIn();
    await adasChat();
    // Offered once the account's config has loaded; then taken away.
    final on = Completer<void>();
    final off = Completer<void>();
    final watch = runtime.container.listen<bool>(
      codeExecutionAvailableProvider,
      (_, offered) {
        if (offered && !on.isCompleted) on.complete();
        if (!offered && on.isCompleted && !off.isCompleted) off.complete();
      },
      fireImmediately: true,
    );
    addTearDown(watch.close);
    await on.future;
    owui.codeExecution = false;

    final error = await refusal(
      chats.runCode(const RunCode(chatId: chatId, code: 'print(1)')),
    );

    check(error.code).equals(ConduitErrorCodes.serverError);
    check(error.args['status']).equals('403');
    await off.future;
  });
}
