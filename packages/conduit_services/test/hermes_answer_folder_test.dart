@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/database_provider.dart'
    show openWebUiCertifiedDatabaseServerProvider;
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show chatMessagesProvider, durableSend, startNewChat;
import 'package:conduit_core/features/hermes/providers/hermes_working_directory_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_transport.dart'
    show kHermesCanonicalGatewayProtocol;
import 'package:conduit_core/features/hermes/services/hermes_session_provenance.dart'
    show hermesSessionNamedBy;
import 'package:conduit_core/features/push/providers/push_providers.dart'
    show hermesSessionWatchWithoutPush;
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/providers/answering_chats.dart'
    show answeringHereChatsProvider;
import 'package:conduit_core/providers/app_providers.dart'
    show
        activeConversationProvider,
        isManualModelSelectionProvider,
        loadConversationProvider,
        modelsProvider,
        selectedModelProvider;
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:riverpod/misc.dart' show ProviderListenable;
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_hermes_gateway.dart';
import 'support/fake_owui_auth_server.dart';

const _folder = '/home/dev/projects/tides';

/// The project's folder, which the files a Hermes answer changed are listed
/// from, in the app's own Open WebUI chat: left for a new chat and opened
/// again, over a gateway with a session authority.
void main() {
  test('an answer read back from the store has its folder again', () async {
    final temporary = Directory.systemTemp.createTempSync('hermes-folder');
    addTearDown(() => temporary.deleteSync(recursive: true));
    final runtime = await startTestCore(
      temporary,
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
    final gateway = await FakeHermesGateway.start();
    addTearDown(gateway.close);
    gateway.ready = {'session_authority': true};
    Map<String, Object?> snapshot(Object? _) => {
      'session_id': 'stored-1',
      'stored_session_id': 'stored-1',
      'messages': const <Object?>[],
      'message_count': 0,
      'running': false,
      'authority_epoch': 1,
      'replay_epoch': 'epoch-1',
      'last_sequence': 0,
      'subscription_id': 'sub-1',
      'revision': 3,
      'execution_generation': 2,
      'pending': const <Object?>[],
      'prompts': const <Object?>[],
      'info': {
        'desktop_protocol': kHermesCanonicalGatewayProtocol,
        'cwd': _folder,
      },
    };
    gateway.answers['session.create'] = snapshot;
    gateway.answers['session.resume'] = snapshot;
    gateway.answers['client.capabilities'] = (_) => {
      'server_requests': ['approval', 'clarify', 'sudo', 'secret'],
      'declines_not_shown': true,
      'canonical_clarify_batch': true,
    };
    var turn = 0;
    gateway.answers['prompt.submit'] = (params) {
      final admission = 'adm-${++turn}';
      scheduleMicrotask(() {
        for (final (type, payload) in [
          ('message.start', <String, Object?>{}),
          ('message.delta', {'text': 'Written.'}),
          ('message.complete', {'text': 'Written.'}),
          ('session.info', {'running': false}),
        ]) {
          gateway.frame({
            'type': type,
            'session_id': 'stored-1',
            'payload': payload,
            'replay_epoch': 'epoch-1',
            'admission_id': admission,
          });
        }
      });
      return {
        'admission_id': admission,
        'ref': {'session_id': 'stored-1'},
        'status': 'queued',
      };
    };
    final events = EventBus();
    final hermes = HermesService(container, events: events);
    final turns = TurnsService(container, events, hermes: hermes);
    addTearDown(turns.dispose);
    final accounts = AccountsService(container, events: events, turns: turns);
    addTearDown(accounts.dispose);
    final auth = AuthService(container);
    addTearDown(auth.dispose);
    await accounts.add(
      AddAccount(
        server: ServerDraft(name: 'Lab', url: owui.url),
        force: true,
      ),
    );
    await auth.loginWithPassword(
      const PasswordLogin(username: 'ada@example.com', password: 'pw-ada'),
    );
    final account = (await accounts.list()).activeAccountId;
    final certified = Completer<void>();
    final watch = container.listen<String?>(
      openWebUiCertifiedDatabaseServerProvider,
      (_, next) {
        if (next == account && !certified.isCompleted) certified.complete();
      },
      fireImmediately: true,
    );
    await certified.future;
    watch.close();
    await hermes.saveSettings(
      HermesSettingsEdit(
        baseUrl: gateway.baseUrl,
        mode: 'desktop',
        legacyToken: 'token',
      ),
    );
    await readSettled(container, modelsProvider.future);

    Future<void> choose(bool Function(String id) wanted) async {
      container.read(isManualModelSelectionProvider.notifier).set(true);
      container
          .read(selectedModelProvider.notifier)
          .set(
            (await container.read(modelsProvider.future))
                .firstWhere((model) => wanted(model.id)),
          );
    }

    bool agent(String id) => id.startsWith('hermes:agent:');
    Future<void> until<T>(
      ProviderListenable<T> provider,
      bool Function(T now) holds,
    ) async {
      final held = Completer<void>();
      final watch = container.listen(provider, (_, now) {
        if (!held.isCompleted && holds(now)) held.complete();
      }, fireImmediately: true);
      await held.future;
      watch.close();
    }

    Future<void> say(String text) async {
      await durableSend(container, text, null);
      while (container.read(chatMessagesProvider).last.isStreaming) {
        await pumpEventQueue();
      }
      // Until its save is over, the chat keeps its own copy of the answer.
      await until(answeringHereChatsProvider, (chats) => chats.isEmpty);
    }

    Future<void> open(String chat) async {
      container.invalidate(loadConversationProvider(chat));
      container
          .read(activeConversationProvider.notifier)
          .set(
            await readSettled(container, loadConversationProvider(chat).future),
          );
      // That copy is shown once more if the store's was not taken before the
      // chat was left; the store's follows.
      await until(
        chatMessagesProvider,
        (messages) => messages.last.metadata?['hermesSessionId'] == null,
      );
    }

    final finished = Completer<void>();
    events.attach('window', (envelope) {
      if (envelope.event == ConduitEvents.turnFinished) finished.complete();
    });
    final chat = (await turns.send(
      const SendTurn(text: 'Which boat leaves first?', model: 'harbor-model'),
    )).chatId;
    await finished.future;
    await open(chat);
    await choose(agent);
    await say('Note the tides');

    ChatMessage answer() => container.read(chatMessagesProvider).last;
    Future<String?> folder() async {
      final at = hermesReplyWorkingDirectoryProvider(
        hermesSessionNamedBy(answer()),
      );
      final shown = container.listen(at, (_, _) {});
      await pumpEventQueue();
      final result = shown.read();
      shown.close();
      return result;
    }

    check(await folder()).equals(_folder);
    for (final again in [false, true]) {
      if (again) {
        await choose(agent);
        await say('And the next tides');
        check(await folder()).equals(_folder);
      }
      startNewChat(container);
      await pumpEventQueue();
      await choose((id) => id == 'harbor-model');
      await open(chat);
      check(await folder()).equals(_folder);
    }
  });
}
