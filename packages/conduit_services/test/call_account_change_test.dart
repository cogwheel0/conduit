@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:conduit_core/database/database_provider.dart'
    show openWebUiCertifiedDatabaseServerProvider;
import 'package:conduit_core/features/chat/voice_mode/voice_call_account.dart'
    show endAccountCallsProvider;
import 'package:conduit_core/features/direct_connections/services/direct_model_registry.dart';
import 'package:conduit_core/providers/account_change_chats.dart'
    show AccountChange;
import 'package:conduit_core/providers/app_providers.dart'
    show modelsProvider, openWebUiAuthSessionEpochProvider;
import 'package:conduit_core/services/settings_service.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:test/test.dart';

import 'support/call_window.dart';
import 'support/core.dart';
import 'support/fake_owui_auth_server.dart';
import 'support/scripted_openai.dart';

/// A voice call while the Open WebUI account it is in changes: the call's
/// chat closes under it, and the window is told to close its microphone.
void main() {
  late CoreRuntime runtime;
  late FakeOwuiAuthServer owui;
  late EventBus events;
  late AccountsService accounts;
  late AuthService auth;
  late CallsService calls;
  late CallWindow window;
  late TurnsService turns;
  late SpeechService speech;
  late String directModel;
  late DirectService direct;
  late ScriptedOpenAi provider;

  setUp(() async {
    final temporary = Directory.systemTemp.createTempSync('call-account');
    addTearDown(() => temporary.deleteSync(recursive: true));
    runtime = await startTestCore(temporary);
    addTearDown(runtime.dispose);
    owui = await FakeOwuiAuthServer.start(
      users: const {
        'ada@example.com': (id: 'user-ada', name: 'Ada', password: 'pw-ada'),
        'bob@example.com': (id: 'user-bob', name: 'Bob', password: 'pw-bob'),
      },
    );
    owui.models = const <String>['harbor-model'];
    addTearDown(owui.close);
    provider = await ScriptedOpenAi.start();
    addTearDown(provider.close);
    events = EventBus();
    turns = TurnsService(runtime.container, events);
    addTearDown(turns.dispose);
    accounts = AccountsService(runtime.container, events: events, turns: turns);
    addTearDown(accounts.dispose);
    auth = AuthService(runtime.container);
    addTearDown(auth.dispose);
    speech = SpeechService(
      runtime.container,
      events: events,
      voice: VoiceService(runtime.container),
    );
    addTearDown(speech.dispose);
    calls = CallsService(
      runtime.container,
      events: events,
      turns: turns,
      ports: runtime.calls,
      speech: speech,
    );
    addTearDown(calls.dispose);
    window = CallWindow(events, calls, speech);
    await runtime.container
        .read(appSettingsProvider.notifier)
        .setVoiceCallMode(VoiceCallMode.standard);
    direct = DirectService(runtime.container);
    await direct.setHistory(localOnly: true);
    final saved = await direct.save(
      DirectConnectionEdit(
        name: 'Scripted',
        kind: DirectKind.openai,
        baseUrl: provider.baseUrl,
        manualModelIds: const <String>['scripted-model'],
      ),
    );
    directModel = DirectModelId.encode(
      saved.connections.single.id,
      'scripted-model',
    );
  });

  Future<void> certified(String accountId) async {
    final done = Completer<void>();
    final watch = runtime.container.listen<String?>(
      openWebUiCertifiedDatabaseServerProvider,
      (_, next) {
        if (next == accountId && !done.isCompleted) done.complete();
      },
      fireImmediately: true,
    );
    await done.future;
    watch.close();
  }

  Future<String> signIn(String email, String password) async {
    await accounts.add(
      AddAccount(
        server: ServerDraft(name: 'Lab', url: owui.url),
        force: true,
      ),
    );
    await auth.loginWithPassword(
      PasswordLogin(username: email, password: password),
    );
    final id = (await accounts.list()).activeAccountId!;
    await certified(id);
    return id;
  }

  Future<void> listening(String model) async {
    await calls.start(CallStart(model: model));
    await window.until(() => window.last?.phase == CallPhase.listening);
  }

  final ways = <String, Future<void> Function(String ada, String bob)>{
    'a switch': (_, bob) => accounts.switchTo(AccountRef(accountId: bob)),
    'signing out': (_, _) => accounts.signOut(const AccountSignOut()),
    'a session that ends': (ada, _) => auth.endSessionToSignInAgain(ada),
  };
  for (final MapEntry(key: way, value: leave) in ways.entries) {
    test('$way ends a call with the account\'s model', () async {
      final bob = await signIn('bob@example.com', 'pw-bob');
      final ada = await signIn('ada@example.com', 'pw-ada');
      final model = (await runtime.container.read(modelsProvider.future))
          .firstWhere((model) => model.name == 'harbor-model');

      await listening(model.id);
      final heard = window.listens.last.listen;
      await leave(ada, bob);
      await window.until(() => window.last?.phase == CallPhase.ended);
      expect(window.stopped, contains(heard));
      expect(calls.get().phase, CallPhase.ended);
    });

    test('$way leaves a call with a Direct model on', () async {
      final bob = await signIn('bob@example.com', 'pw-bob');
      final ada = await signIn('ada@example.com', 'pw-ada');
      await listening(directModel);
      final heard = window.listens.last.listen;
      await leave(ada, bob);
      await pumpEventQueue();
      expect(calls.get().phase, CallPhase.listening);
      expect(window.stopped, isNot(contains(heard)));
      await calls.end();
      expect(window.stopped, contains(heard));
    });
  }

  group(
    'two calls in one chat, the first ended while it stopped a reading:',
    () {
      late CallStart inChat;

      /// Signs in, and makes a chat to call in. Answers the other account's id.
      Future<String> chat() async {
        final bob = await signIn('bob@example.com', 'pw-bob');
        await signIn('ada@example.com', 'pw-ada');
        final model = (await runtime.container.read(modelsProvider.future))
            .firstWhere((model) => model.name == 'harbor-model');
        final sent = await turns.send(
          SendTurn(text: 'Herons?', model: model.id, temporary: true),
        );
        await turns.settled(sent.chatId);
        inChat = CallStart(chatId: sent.chatId, model: model.id);
        return bob;
      }

      /// Starts a call that waits for a reading to stop, until what it answers
      /// with is completed.
      Future<(Completer<void> quiet, Future<CallState> started)>
      waiting() async {
        window.holdSpeech = true;
        await speech.preview(const SpeechPreview(text: 'Low tide is at nine.'));
        await window.reaches(() => window.spoken.isNotEmpty);
        final quiet = Completer<void>();
        window.speechStopped = quiet.future;
        final started = calls.start(inChat);
        await window.reaches(() => window.speechStops == 1);
        return (quiet, started);
      }

      test('a switch ends the second', () async {
        final bob = await chat();
        final (quiet, first) = await waiting();
        expect((await calls.end()).phase, CallPhase.ended);
        final second = calls.start(inChat);
        await pumpEventQueue(times: 200);
        quiet.complete();
        await first;
        await second;
        await window.reaches(() => window.last?.phase == CallPhase.listening);
        final heard = window.listens.last.listen;

        await accounts.switchTo(AccountRef(accountId: bob));
        await pumpEventQueue(times: 200);
        expect(calls.get().phase, CallPhase.ended);
        expect(window.stopped, contains(heard));
      });

      test('the first lets the chat go as it ends', () async {
        await chat();
        final (quiet, first) = await waiting();
        turns.forgetIdle(inChat.chatId!);
        expect(turns.scopeOf(inChat.chatId!), isNotNull);
        await calls.end();
        turns.forgetIdle(inChat.chatId!);
        expect(turns.scopeOf(inChat.chatId!), isNull);
        quiet.complete();
        expect((await first).phase, CallPhase.ended);
      });

      test('the end of its hold leaves the other told', () async {
        final bob = await chat();
        final told = <String>[];
        Future<CallScopeHold> hold(String name) async =>
            await turns.holdForCall(chatId: inChat.chatId, model: inChat.model)
              ..onClosed = () => told.add(name);
        final first = await hold('first');
        final second = await hold('second');
        first.release();
        await accounts.switchTo(AccountRef(accountId: bob));
        await pumpEventQueue(times: 200);
        expect(told, ['second']);
        second.release();
      });
    },
  );

  test('a switch ends a call with a Direct model whose chats the account '
      'keeps', () async {
    final bob = await signIn('bob@example.com', 'pw-bob');
    await signIn('ada@example.com', 'pw-ada');
    await direct.setHistory(localOnly: false);
    await listening(directModel);
    final heard = window.listens.last.listen;
    await accounts.switchTo(AccountRef(accountId: bob));
    await window.until(() => window.last?.phase == CallPhase.ended);
    expect(window.stopped, contains(heard));
  });

  for (final spoken in [false, true]) {
    test(
      'signing out leaves a temporary call with a Direct model on, though '
      'the account keeps such chats${spoken ? ', after words too' : ''}',
      () async {
        await signIn('ada@example.com', 'pw-ada');
        await direct.setHistory(localOnly: false);
        await calls.start(CallStart(model: directModel, temporary: true));
        await window.until(() => window.last?.phase == CallPhase.listening);
        if (spoken) {
          final first = window.listens.length;
          window.say(window.listens.last.listen, 'How is the tide?');
          await window.until(() => window.listens.length > first);
        }
        await accounts.signOut(const AccountSignOut());
        await pumpEventQueue();
        expect(calls.get().phase, CallPhase.listening);
        await calls.end();
      },
    );
  }

  test('a call whose account is left between the press and its start does not '
      'listen', () async {
    await signIn('ada@example.com', 'pw-ada');
    final model = (await runtime.container.read(modelsProvider.future))
        .firstWhere((model) => model.name == 'harbor-model');
    await calls.start(
      const CallStart(),
      modelNow: () async {
        runtime.container.read(endAccountCallsProvider)(
          AccountChange.chatsAccount,
        );
        return model.id;
      },
    );
    await window.until(() => window.last?.phase == CallPhase.ended);
    expect(window.listens, isEmpty);
  });

  test('a switch made during an answer ends the call before the answer has '
      'stopped', () async {
    final bob = await signIn('bob@example.com', 'pw-bob');
    final ada = await signIn('ada@example.com', 'pw-ada');
    await direct.setHistory(localOnly: false);
    await listening(directModel);
    window.say(window.listens.last.listen, 'hold:tide The tide is');
    await window.until(() => window.last!.reply.contains('The tide is'));
    final order = <String>[];
    events.attach('order', (envelope) {
      if (envelope.event == ConduitEvents.callsChanged &&
          const [
            CallPhase.ending,
            CallPhase.ended,
          ].contains(CallState.fromJson(envelope.payload).phase)) {
        order.add('call');
      }
      if (envelope.event == ConduitEvents.turnFinished) order.add('answer');
    });
    await accounts.switchTo(
      AccountRef(accountId: bob, force: true, askedOver: ada),
    );
    await window.until(() => window.last?.phase == CallPhase.ended);
    expect(order.first, 'call');
    events.detach('order');
  });

  test(
    'a call that ended while its answer still ran does not listen again',
    () async {
      await signIn('ada@example.com', 'pw-ada');
      await direct.setHistory(localOnly: false);
      await listening(directModel);
      window.say(window.listens.last.listen, 'hold:tide The tide is');
      await window.until(() => window.last!.reply.contains('The tide is'));
      final listens = window.listens.length;

      // As the app looks at the session again: the chats close, the account
      // stays.
      runtime.container.invalidate(openWebUiAuthSessionEpochProvider);
      runtime.container.read(openWebUiAuthSessionEpochProvider);
      await window.until(() => window.last?.phase == CallPhase.ended);
      provider.release('tide');
      await window.until(
        () => window.events.contains(ConduitEvents.turnFinished),
      );
      await pumpEventQueue();
      expect(window.listens, hasLength(listens));
      expect(calls.get().phase, CallPhase.ended);
    },
  );
}
