@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show
        FindingModel,
        chatModelIsGone,
        chatModelNow,
        durableSend,
        pendingOpenWebUiChatSettingsProvider,
        saveOpenWebUiChatSettings;
import 'package:conduit_core/features/chat/providers/reasoning_effort_provider.dart'
    show localReasoningEffortForModel, localReasoningEffortsProvider;
import 'package:conduit_core/features/chat/providers/remap_route_sync_provider.dart';
import 'package:conduit_core/features/direct_connections/services/direct_chat_bridge.dart'
    show kDirectTransport;
import 'package:conduit_core/features/chat/services/chat_turn_gate.dart'
    show chatTurnHoldsProvider;
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart' show Model;
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/settings_service.dart'
    show appSettingsProvider;
import 'package:conduit_core/sync/sync_engine.dart' show syncEngineProvider;
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_owui_auth_server.dart';

/// `chatSettings.*` across an account change, and for the app's new chat.
void main() {
  test(
    "a chat's settings read under one account are not the next one's",
    () async {
      var account = Object();
      final chat = Completer<Conversation>();
      final container = ProviderContainer(
        overrides: [
          openWebUiAuthSessionEpochProvider.overrideWith((ref) => account),
          appDatabaseProvider.overrideWithValue(null),
          loadConversationProvider.overrideWith((ref, id) => chat.future),
        ],
      );
      addTearDown(container.dispose);
      final reading = ChatSettingsService(container)
          .get(const ChatSettingsQuery(chatId: 'chat-1'));
      // Another account signs in while the chat is read.
      account = Object();
      container.invalidate(openWebUiAuthSessionEpochProvider);
      chat.complete(
        Conversation(
          id: 'chat-1',
          title: 'Garden plans',
          createdAt: DateTime.utc(2026, 11, 1),
          updatedAt: DateTime.utc(2026, 11, 1),
          chatParams: const <String, dynamic>{'system': 'Answer briefly.'},
        ),
      );
      await expectLater(
        reading,
        throwsA(
          isA<RpcError>().having(
            (e) => e.code,
            'code',
            ConduitErrorCodes.sessionExpired,
          ),
        ),
      );
    },
  );

  /// Refused with [code], and [reason] when it gives one.
  Future<void> refused(Future<Object?> call, String code, [String? reason]) =>
      check(call).throws<RpcError>(
        (it) => it
          ..has((e) => e.code, 'code').equals(code)
          ..has((e) => e.args['reason'], 'reason').equals(reason),
      );

  test('only a host showing a chat of its own serves the app\'s open chat, '
      'whose draft is the app\'s', () async {
    final container = ProviderContainer();
    addTearDown(container.dispose);

    final daemon = ChatSettingsService(container);
    await refused(
      daemon.get(const ChatSettingsQuery(openChat: true)),
      ConduitErrorCodes.unsupported,
    );
    await refused(
      daemon.save(const ChatSettingsEdit(openChat: true)),
      ConduitErrorCodes.unsupported,
    );
    final phone = ChatSettingsService(
      container,
      openChat: () => const OpenChat(),
    );
    await refused(
      phone.check(
        const ChatSettingsEdit(
          openChat: true,
          draft: <String, dynamic>{'temperature': 0.2},
        ),
      ),
      ConduitErrorCodes.invalidParams,
    );
  });

  group("the app's new chat", () {
    late Directory temporary;
    late CoreRuntime runtime;
    late FakeOwuiAuthServer owui;
    late EventBus events;
    late TurnsService turns;
    late ChatSettingsService settings;

    setUp(() async {
      temporary = Directory.systemTemp.createTempSync('chat-settings-open');
      addTearDown(() => temporary.deleteSync(recursive: true));
      runtime = await startTestCore(temporary);
      addTearDown(runtime.dispose);
      // As the app keeps it from startup: its open chat follows the server's
      // id for a new chat.
      final remaps = runtime.container.listen(
        remapRouteSyncProvider,
        (_, _) {},
      );
      addTearDown(remaps.close);
      events = EventBus();
      // Short pauses, as before a turn, pass at once. A long one only caps a
      // wait on something else, and never comes.
      var now = DateTime.utc(2026, 11, 20, 9);
      turns = TurnsService(
        runtime.container,
        events,
        followsAppChat: true,
        now: () => now,
        pause: (duration) {
          if (duration >= const Duration(seconds: 1)) {
            return Completer<void>().future;
          }
          now = now.add(duration);
          return Future<void>.delayed(Duration.zero);
        },
      );
      addTearDown(turns.dispose);
      settings = ChatSettingsService(
        runtime.container,
        scopeOf: turns.scopeOf,
        openChat: turns.openChat,
        temporary: (read: turns.readTemporary, change: turns.inTemporary),
        events: events,
      );
      owui = await FakeOwuiAuthServer.start(
        users: const {
          'ada@example.com': (id: 'user-ada', name: 'Ada', password: 'pw-ada'),
        },
      );
      addTearDown(owui.close);
      owui.models = const <String>['harbor-model'];
      final accounts = AccountsService(
        runtime.container,
        events: events,
        turns: turns,
      );
      addTearDown(accounts.dispose);
      final auth = AuthService(runtime.container);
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
      final id = (await accounts.list()).activeAccountId!;
      final certified = Completer<void>();
      final watch = runtime.container.listen<String?>(
        openWebUiCertifiedDatabaseServerProvider,
        (_, next) {
          if (next == id && !certified.isCompleted) certified.complete();
        },
        fireImmediately: true,
      );
      await certified.future;
      watch.close();
      final models = await readSettled(
        runtime.container,
        modelsProvider.future,
      );
      runtime.container
          .read(selectedModelProvider.notifier)
          .set(models.firstWhere((m) => m.id == 'harbor-model'));
    });

    const french = ChatSettingFieldEdit(
      key: 'system',
      mode: ChatSettingMode.custom,
      text: 'Answer in French.',
    );
    const edit = ChatSettingsEdit(
      openChat: true,
      fields: <ChatSettingFieldEdit>[french],
    );

    Map<String, dynamic> kept() =>
        runtime.container.read(pendingOpenWebUiChatSettingsProvider);

    Future<void> advanced() => runtime.container
        .read(appSettingsProvider.notifier)
        .setAdvancedFeaturesEnabled(true);

    test('settings saved before the first message are the ones the app\'s '
        'send makes the chat with', () async {
      // Only where the app's own sheet offers its editor, whether or not
      // the edit changes anything.
      await refused(
        settings.save(edit),
        ConduitErrorCodes.unsupported,
        'notEditable',
      );
      await refused(
        settings.save(
          const ChatSettingsEdit(
            openChat: true,
            fields: <ChatSettingFieldEdit>[
              ChatSettingFieldEdit(
                key: 'system',
                mode: ChatSettingMode.inherit,
              ),
            ],
          ),
        ),
        ConduitErrorCodes.unsupported,
        'notEditable',
      );
      check(kept()).isEmpty();
      await advanced();

      final saved = await settings.save(edit);
      check(saved)
        ..has((s) => s.saved, 'saved').isTrue()
        ..has((s) => s.chatId, 'chatId').isNull();
      check(kept())
          .deepEquals(<String, dynamic>{'system': 'Answer in French.'});
      final read = await settings.get(const ChatSettingsQuery(openChat: true));
      check(read)
        ..has(
          (s) => s.systemPrompt.text,
          'system prompt',
        ).equals('Answer in French.')
        ..has(
          (s) => s.params,
          'params',
        ).deepEquals(<String, dynamic>{'system': 'Answer in French.'});

      final accepted = await turns.send(
        const SendTurn(model: 'harbor-model', text: 'Hello', openChat: true),
      );
      final chat = owui.chats.stored[accepted.chatId]!['chat'] as Map;
      check(chat['params'] as Map?)
          .isNotNull()
          .deepEquals(<String, dynamic>{'system': 'Answer in French.'});
      // The chat holds them now.
      check(kept()).isEmpty();
    });

    {
      // Sent straight through the core, as Flutter's page sends: the guard
      // is the core's, whoever sends.
      Future<Object?> send() => durableSend(runtime.container, 'Hello', null);
      test('a save made once a first message has taken the new chat\'s '
          'settings is refused, not answered as saved and lost', () async {
        await advanced();
        // The first message's admission waits on the account's defaults,
        // having taken the settings the app keeps for the new chat.
        final defaults = owui.holdSettings = Completer<void>();
        owui.settingsAsked = Completer<void>();
        addTearDown(() {
          if (!defaults.isCompleted) defaults.complete();
        });
        final sending = send();
        await owui.settingsAsked.future;

        await refused(
          settings.save(edit),
          ConduitErrorCodes.conflict,
          'closed',
        );
        check(kept()).isEmpty();
        defaults.complete();
        await sending;
        final chatId = runtime.container.read(activeConversationProvider)!.id;
        final chat = owui.chats.stored[chatId]!['chat'] as Map;
        check(chat['params'] as Map? ?? const <String, dynamic>{}).isEmpty();
      });
    }

    test('once the app has a stored chat open, the new chat\'s settings are '
        'refused and nothing is written', () async {
      const chatId = 'chat-kiln';
      owui.chats.seed(chatId, userId: 'user-ada', title: 'Kiln schedule');
      await runtime.container
          .read(syncEngineProvider.notifier)
          .pullChatNow(chatId);
      runtime.container
          .read(activeConversationProvider.notifier)
          .set(
            await readSettled(
              runtime.container,
              loadConversationProvider(chatId).future,
            ),
          );

      await refused(
        settings.get(const ChatSettingsQuery(openChat: true)),
        ConduitErrorCodes.conflict,
        'closed',
      );
      await refused(settings.save(edit), ConduitErrorCodes.conflict, 'closed');
      check(kept()).isEmpty();
      final stored = await settings.get(
        const ChatSettingsQuery(chatId: chatId, openChat: true),
      );
      check(stored.chatId).equals(chatId);
    });

    test('every window hears of a stored chat whose settings were '
        'saved', () async {
      const chatId = 'chat-glaze';
      owui.chats.seed(chatId, userId: 'user-ada', title: 'Glaze notes');
      await runtime.container
          .read(syncEngineProvider.notifier)
          .pullChatNow(chatId);
      final told = <Object?>[];
      events.attach('window', (event) {
        if (event.event == ConduitEvents.chatsChanged) {
          told.add(event.payload['chatId']);
        }
      });
      addTearDown(() => events.detach('window'));
      final saved = await settings.save(
        const ChatSettingsEdit(
          chatId: chatId,
          fields: <ChatSettingFieldEdit>[french],
        ),
      );
      check(saved.saved).isTrue();
      check(told).contains(chatId);
    });

    /// Waits for [chatId]'s answer, and closes its scope as its linger does.
    Future<void> closed(String chatId) async {
      await turns.settled(chatId);
      turns.forgetIdle(chatId);
      check(turns.hasScope(chatId)).isFalse();
    }

    ChatSettingsEdit prompt(String chatId, String text) => ChatSettingsEdit(
      chatId: chatId,
      fields: <ChatSettingFieldEdit>[
        ChatSettingFieldEdit(
          key: 'system',
          mode: ChatSettingMode.custom,
          text: text,
        ),
      ],
    );
    ChatSettingsEdit temperature(String chatId, String text) =>
        ChatSettingsEdit(
          chatId: chatId,
          fields: <ChatSettingFieldEdit>[
            ChatSettingFieldEdit(
              key: 'temperature',
              mode: ChatSettingMode.custom,
              text: text,
            ),
          ],
        );

    /// A temporary chat with one answer, its scope closed.
    Future<String> temporaryChat() async {
      final started = await turns.send(
        const SendTurn(
          model: 'harbor-model',
          text: 'Hello',
          temporary: true,
          chatParams: <String, dynamic>{'top_p': 0.5},
        ),
      );
      await closed(started.chatId);
      return started.chatId;
    }

    /// What the next message in [chatId] is sent with.
    Future<(Object?, Map<Object?, Object?>)> sentWith(String chatId) async {
      await closed(chatId);
      await turns.send(
        SendTurn(model: 'harbor-model', text: 'And now?', chatId: chatId),
      );
      final asked = owui.chats.completions.last;
      final first = (asked['messages'] as List).first as Map;
      return (
        first['role'] == 'system' ? first['content'] : null,
        asked['params'] as Map,
      );
    }

    test('two saves to a temporary chat at once both count', () async {
      final chatId = await temporaryChat();
      await [
        settings.save(prompt(chatId, 'Answer in Danish.')),
        settings.save(temperature(chatId, '0.25')),
      ].wait;
      final (system, params) = await sentWith(chatId);
      check(system).equals('Answer in Danish.');
      check(params['temperature']).equals(0.25);
      check(params['top_p']).equals(0.5);
    });

    test('a save to a temporary chat counts though a message opens the chat '
        'meanwhile', () async {
      final chatId = await temporaryChat();
      await [
        settings.save(prompt(chatId, 'Answer in Danish.')),
        turns.send(
          SendTurn(model: 'harbor-model', text: 'And tea?', chatId: chatId),
        ),
      ].wait;
      check((await sentWith(chatId)).$1).equals('Answer in Danish.');
    });

    test('a temporary chat\'s system prompt set by itself goes out with the '
        'next message', () async {
      final chatId = await temporaryChat();
      await settings.setSystemPrompt(chatId, 'Answer in Danish.');
      final (system, params) = await sentWith(chatId);
      check(system).equals('Answer in Danish.');
      check(params['top_p']).equals(0.5);
    });

    test('a temporary chat an account answered in keeps its settings editable '
        'after a Direct answer', () async {
      await advanced();
      final chatId = await temporaryChat();
      final chat = turns.temporary.conversation(chatId)!;
      turns.temporary.replace(
        chatId,
        [
          ...chat.messages,
          chat.messages.last.copyWith(
            id: 'direct-answer',
            metadata: const {'transport': kDirectTransport},
          ),
        ],
        // As the core marks it for a Direct message.
        chat: chat.copyWith(metadata: const {'backend': kDirectTransport}),
      );
      final query = ChatSettingsQuery(chatId: chatId, modelId: 'harbor-model');
      check((await settings.get(query)).entry).equals(ChatSettingsEntry.editor);
      await settings.save(prompt(chatId, 'Answer in Danish.'));
      // From what is kept of the chat, not its scope.
      await closed(chatId);
      check((await settings.get(query)).systemPrompt.text)
          .equals('Answer in Danish.');
    });

    test('a chat whose model is gone keeps its settings to itself: the model '
        'selected elsewhere keeps its reasoning effort', () async {
      await advanced();
      final chatId = await temporaryChat();
      Map<String, String> picks() =>
          runtime.container.read(localReasoningEffortsProvider);
      final before = Map.of(picks());
      final saved = await settings.save(
        ChatSettingsEdit(
          chatId: chatId,
          modelId: 'gone-model',
          fields: const <ChatSettingFieldEdit>[
            ChatSettingFieldEdit(
              key: 'reasoning_effort',
              mode: ChatSettingMode.custom,
              text: 'high',
            ),
          ],
        ),
      );
      check(saved.params['reasoning_effort']).equals('high');
      check(picks().keys.where((key) => key.endsWith('harbor-model')))
          .deepEquals(before.keys.where((key) => key.endsWith('harbor-model')));
      check(picks().values).not((it) => it.isEmpty());
    });

    for (final (service, id) in [
      ('Hermes', 'hermes:agent:gone'),
      ('LibreChat', 'librechat:gone'),
    ]) {
      test('a gone $service model has none of the settings of an Open WebUI '
          'one', () async {
        await advanced();
        check((await settings.get(ChatSettingsQuery(modelId: id))).entry)
            .equals(ChatSettingsEntry.none);
        check(
          (await settings.get(
            const ChatSettingsQuery(modelId: 'gone-model'),
          )).entry,
        ).equals(ChatSettingsEntry.editor);
      });
    }

    for (final how in ['saved with it', 'picked in it']) {
    test("the app's open chat, named with no model, keeps its settings to "
        'itself too once the model $how is gone', () async {
      await advanced();
      final chatId = await temporaryChat();
      final container = runtime.container;
      final chat = turns.temporary.conversation(chatId)!;
      container.read(activeConversationProvider.notifier).set(
        chat.copyWith(
          model: how == 'saved with it' ? 'gone-model' : 'harbor-model',
        ),
      );
      check(turns.openChat().chatId).equals(chatId);
      final shown = container.read(selectedModelProvider)!;
      check(shown.id).equals('harbor-model');
      if (how == 'picked in it') {
        container.read(isManualModelSelectionProvider.notifier).set(true);
        container
            .read(selectedModelProvider.notifier)
            .set(const Model(id: 'gone-model', name: 'Gone'));
      }
      // The server is asked, and has no such model either. The default is one.
      await readSettled(container, defaultModelProvider.future);
      final open = container.read(activeConversationProvider);
      for (
        var now = chatModelNow(container.read, open);
        now is FindingModel;
        now = chatModelNow(container.read, open)
      ) {
        await now.find();
      }
      check(chatModelIsGone(container.read, open)).isTrue();
      await settings.save(
        ChatSettingsEdit(
          chatId: chatId,
          openChat: true,
          fields: const <ChatSettingFieldEdit>[
            ChatSettingFieldEdit(
              key: 'reasoning_effort',
              mode: ChatSettingMode.custom,
              text: 'high',
            ),
          ],
        ),
      );
      check(localReasoningEffortForModel(container.read, shown)).isNull();
    });
    }

    /// A change to [chatId]'s settings under way, until [gate] completes. As
    /// `save` does once its own waits are over, it writes a system prompt then.
    Future<({Future<void> ends})> heldSave(
      String chatId,
      Completer<void> gate,
    ) async {
      final began = Completer<void>();
      final ends = turns.inTemporary(chatId, () async {
        final scope = turns.scopeOf(chatId)!;
        final chat = scope.read(activeConversationProvider);
        began.complete();
        await gate.future;
        await saveOpenWebUiChatSettings(
          scope,
          conversation: chat,
          set: {'system': 'Answer in Danish.'},
        );
      });
      await began.future;
      return (ends: ends);
    }

    test('so it does while it is open', () async {
      await advanced();
      final chatId = await temporaryChat();
      final scope = await turns.holdScope(chatId);
      final open = scope.read(activeConversationProvider)!;
      // As the core leaves it after a Direct answer.
      scope
          .read(activeConversationProvider.notifier)
          .set(open.copyWith(metadata: const {'backend': kDirectTransport}));
      final query = ChatSettingsQuery(chatId: chatId, modelId: 'harbor-model');
      check((await settings.get(query)).entry).equals(ChatSettingsEntry.editor);
      await settings.save(prompt(chatId, 'Answer in Danish.'));
      turns.releaseScope(chatId);
      // From what is kept of the chat, not its scope.
      await closed(chatId);
      check((await settings.get(query)).systemPrompt.text)
          .equals('Answer in Danish.');
    });

    test('a temporary chat is read as one from its first reply on', () async {
      final held = owui.chats.holdFirstWord = Completer<void>();
      final chatId = (await turns.send(
        const SendTurn(model: 'harbor-model', text: 'Hello', temporary: true),
      )).chatId;
      check(turns.temporary.contains(chatId)).isFalse();
      check((await turns.readTemporary(chatId))?.id).equals(chatId);
      check(await turns.readTemporary('chat-unknown')).isNull();
      held.complete();
    });

    test('the settings of a temporary chat the app opened too are read where '
        'they are saved, while a window\'s answer runs in it', () async {
      final held = owui.chats.holdFirstWord = Completer<void>();
      final chatId = (await turns.send(
        const SendTurn(
          model: 'harbor-model',
          text: 'Hello',
          temporary: true,
          chatParams: <String, dynamic>{'top_p': 0.5},
        ),
      )).chatId;
      final shown = turns.scopeOf(chatId)!.read(activeConversationProvider)!;
      runtime.container.read(activeConversationProvider.notifier).set(shown);
      check(turns.appChatTemporary(chatId)).isTrue();

      await settings.save(prompt(chatId, 'Answer in Danish.'));
      final read = await settings.get(ChatSettingsQuery(chatId: chatId));
      check(read.systemPrompt.text).equals('Answer in Danish.');
      final again = await settings.save(temperature(chatId, '0.25'));
      check(again.params).deepEquals({
        'top_p': 0.5,
        'system': 'Answer in Danish.',
        'temperature': 0.25,
      });
      held.complete();
    });

    for (final deleted in [true, false]) {
      test('an effort saved in a temporary chat is ${deleted ? 'not ' : ''}the '
          'model\'s pick${deleted ? ' once the chat was deleted' : ''}', () async {
        final chatId = await temporaryChat();
        final scope = await turns.holdScope(chatId);
        final written = scope.listen(activeConversationProvider, (_, next) {
          // Deleted as the chat takes it, with the rest of the save to come.
          if (deleted && next!.chatParams.containsKey('reasoning_effort')) {
            turns.temporary.delete(chatId);
          }
        });
        addTearDown(written.close);
        final saving = settings.save(
          ChatSettingsEdit(
            chatId: chatId,
            modelId: 'harbor-model',
            fields: const <ChatSettingFieldEdit>[
              ChatSettingFieldEdit(
                key: 'reasoning_effort',
                mode: ChatSettingMode.custom,
                text: 'high',
              ),
            ],
          ),
        );
        deleted
            ? await refused(saving, ConduitErrorCodes.notFound)
            : await saving;
        check(
          runtime.container.read(localReasoningEffortsProvider).values,
        ).deepEquals([if (!deleted) 'high']);
      });
    }

    test('an effort picked in a temporary chat is saved on it, and what is '
        'shown is what goes out', () async {
      final models = ModelsService(
        runtime.container,
        temporary: (read: turns.readTemporary, change: turns.inTemporary),
        scopeOf: turns.scopeOf,
      );
      Future<ModelOptionsDto> pick(String chatId, String effort) =>
          models.setReasoningEffort(
            SetReasoningEffort(
              modelId: 'harbor-model',
              chatId: chatId,
              effort: effort,
            ),
          );
      final chatId = await temporaryChat();
      await pick(chatId, 'high');
      check((await turns.readTemporary(chatId))!.chatParams)
          .deepEquals({'top_p': 0.5, 'reasoning_effort': 'high'});

      // This model doesn't say it takes an effort, so its last pick goes out,
      // the other chat's.
      await pick(await temporaryChat(), 'low');
      final shown = await models.options(
        ModelOptionsQuery(modelId: 'harbor-model', chatId: chatId),
      );
      check(shown.reasoning.current).equals('low');
      check((await sentWith(chatId)).$2['reasoning_effort']).equals('low');

      // Deleted as the chat takes the pick, it changes no other chat's.
      final scope = await turns.holdScope(chatId);
      final written = scope.listen(activeConversationProvider, (_, next) {
        if (next!.chatParams['reasoning_effort'] == 'medium') {
          turns.temporary.delete(chatId);
        }
      });
      addTearDown(written.close);
      await refused(pick(chatId, 'medium'), ConduitErrorCodes.notFound);
      check(runtime.container.read(localReasoningEffortsProvider).values)
          .deepEquals(['low']);
    });

    test('an effort picked for a new chat by an account that may not change '
        'parameters does not hold up its first message', () async {
      owui.permissions = <String, dynamic>{
        'chat': <String, dynamic>{'controls': true, 'params': false},
      };
      runtime.container.invalidate(userPermissionsProvider);
      final picked = await ModelsService(runtime.container).setReasoningEffort(
        const SetReasoningEffort(
          modelId: 'harbor-model',
          effort: 'high',
          // Picked while the account still had the right.
          draft: <String, dynamic>{'reasoning_effort': 'low'},
        ),
      );
      check(picked.reasoning.current).equals('high');
      check(picked.draft).isNotNull().isEmpty();

      final started = await turns.send(
        SendTurn(
          model: 'harbor-model',
          text: 'Hello',
          chatParams: picked.draft,
        ),
      );
      await turns.settled(started.chatId);
      final sent = owui.chats.completions.last['params'] as Map;
      check(sent['reasoning_effort']).equals('high');
    });

    test('a change to a temporary chat deleted meanwhile is not answered as '
        'saved', () async {
      final chatId = await temporaryChat();
      final gate = Completer<void>();
      final changing = await heldSave(chatId, gate);
      turns.temporary.delete(chatId);
      gate.complete();
      await refused(changing.ends, ConduitErrorCodes.notFound);
    });

    /// Time enough for Save Chat to have made the chat, had it not waited.
    Future<void> askedOften() async {
      final api = runtime.container.read(apiServiceProvider)!;
      for (var i = 0; i < 20; i++) {
        await api.getUserSettings();
      }
    }

    Map<Object?, Object?> stored(String chatId) =>
        (owui.chats.stored[chatId]!['chat'] as Map)['params'] as Map;

    test('Save Chat waits for a change to the chat\'s settings under way, and '
        'the scope closes after it', () async {
      final chatId = await temporaryChat();
      final gate = Completer<void>();
      final changing = await heldSave(chatId, gate);
      final saving = turns.saveTemporary(chatId);
      await askedOften();
      gate.complete();
      await changing.ends;
      final saved = (await saving).chatId;
      check(stored(saved)['system']).equals('Answer in Danish.');
      check(stored(saved)['top_p']).equals(0.5);
      check(turns.hasScope(chatId)).isFalse();
      check(turns.hasScope(saved)).isFalse();
    });

    test('Save Chat waits for a change begun during the chat\'s first reply', () async {
      final held = owui.chats.holdFirstWord = Completer<void>();
      final chatId = (await turns.send(
        const SendTurn(model: 'harbor-model', text: 'Hello', temporary: true),
      )).chatId;
      check(turns.temporary.contains(chatId)).isFalse();
      final kept = Completer<void>();
      addTearDown(
        events.tap((_, _, _) {
          if (!kept.isCompleted && turns.temporary.contains(chatId)) {
            kept.complete();
          }
        }),
      );
      final gate = Completer<void>();
      final changing = await heldSave(chatId, gate);
      held.complete();
      await turns.settled(chatId);
      await kept.future;
      // The change holds the chat's scope, which would close otherwise.
      turns.forgetIdle(chatId);
      check(turns.hasScope(chatId)).isTrue();
      final saving = turns.saveTemporary(chatId);
      await askedOften();
      gate.complete();
      await changing.ends;
      check(stored((await saving).chatId)['system'])
          .equals('Answer in Danish.');
    });

    for (final (name, deleteLate) in [
      ('while Save Chat waits for a change', false),
      ('as Save Chat reads it', true),
    ]) {
      test('a temporary chat deleted $name never goes to the server', () async {
        final chatId = await temporaryChat();
        final gate = Completer<void>();
        final changing = await heldSave(chatId, gate);
        final saving = turns.saveTemporary(chatId);
        final gone = refused(saving, ConduitErrorCodes.notFound);
        await askedOften();
        if (deleteLate) {
          // Its first look at the chat is over once the core holds it.
          final holds = turns
              .scopeOf(chatId)!
              .listen(chatTurnHoldsProvider, (_, held) {
                if (held.containsKey(chatId)) turns.temporary.delete(chatId);
              });
          addTearDown(holds.close);
        } else {
          turns.temporary.delete(chatId);
        }
        gate.complete();
        // Only one deleted while the change waits loses it.
        await (deleteLate
            ? changing.ends
            : refused(changing.ends, ConduitErrorCodes.notFound));
        await gone;
        check(owui.chats.stored).isEmpty();
      });
    }

    test('a temporary chat deleted while the server makes its saved copy stays '
        'deleted, and the copy is in the list', () async {
      final chatId = await temporaryChat();
      final moved = <Object?>[];
      addTearDown(
        events.tap((event, payload, _) {
          if (event == ConduitEvents.routeRemap) moved.add(payload);
        }),
      );
      final made = owui.chats.holdNewChats = Completer<void>();
      final gone = refused(
        turns.saveTemporary(chatId),
        ConduitErrorCodes.notFound,
      );
      await owui.chats.newChatAsked.future;
      final opened = <String?>[];
      final open = turns
          .scopeOf(chatId)!
          .listen(activeConversationProvider, (_, now) => opened.add(now?.id));
      addTearDown(open.close);
      turns.temporary.delete(chatId);
      made.complete();
      await gone;
      check(moved).isEmpty();
      check(opened).not((it) => it.contains(owui.chats.stored.keys.single));
      final list = runtime.container.read(conversationsProvider).requireValue;
      check(list.map((chat) => chat.id))
          .contains(owui.chats.stored.keys.single);
    });

    test('a change to a chat\'s settings during Save Chat is refused, not '
        'answered as saved and lost', () async {
      final chatId = await temporaryChat();
      final held = owui.chats.holdNewChats = Completer<void>();
      final saving = turns.saveTemporary(chatId);
      await owui.chats.newChatAsked.future;
      await refused(
        settings.save(prompt(chatId, 'Answer in Danish.')),
        ConduitErrorCodes.conflict,
        'saving',
      );
      await refused(
        settings.setSystemPrompt(chatId, 'Answer in Danish.'),
        ConduitErrorCodes.conflict,
        'saving',
      );
      held.complete();
      final saved = (await saving).chatId;
      check(stored(saved).containsKey('system')).isFalse();
      check(turns.hasScope(saved)).isFalse();
    });

    test('a deleted temporary chat\'s settings are neither read nor changed, '
        'though its scope is still open', () async {
      final chatId = await temporaryChat();
      await settings.save(prompt(chatId, 'Answer in Danish.'));
      check(turns.hasScope(chatId)).isTrue();
      turns.temporary.delete(chatId);
      for (final call in <Future<Object?> Function()>[
        () => settings.get(ChatSettingsQuery(chatId: chatId)),
        () => settings.check(prompt(chatId, 'Answer in French.')),
        () => settings.save(prompt(chatId, 'Answer in French.')),
        () => settings.setSystemPrompt(chatId, 'Answer in French.'),
      ]) {
        await refused(call(), ConduitErrorCodes.notFound);
      }
    });

    test('a temporary chat keeps its own settings once its scope has closed', () async {
      final started = await turns.send(
        const SendTurn(
          model: 'harbor-model',
          text: 'Hello',
          temporary: true,
          chatParams: <String, dynamic>{
            'system': 'Answer in French.',
            'temperature': 0.25,
          },
        ),
      );
      final chatId = started.chatId;
      await closed(chatId);
      await turns.send(
        SendTurn(model: 'harbor-model', text: 'And tea?', chatId: chatId),
      );
      Map<String, dynamic> asked() => owui.chats.completions.last;
      check(asked()['chat_id']).equals(chatId);
      check((asked()['params'] as Map)['temperature']).equals(0.25);
      check((asked()['messages'] as List).first as Map)
          .deepEquals({'role': 'system', 'content': 'Answer in French.'});

      // Read and changed while no scope holds it.
      await closed(chatId);
      final read = await settings.get(ChatSettingsQuery(chatId: chatId));
      check(read.systemPrompt.text).equals('Answer in French.');
      await settings.save(prompt(chatId, 'Answer in Danish.'));
      await turns.send(
        SendTurn(model: 'harbor-model', text: 'And milk?', chatId: chatId),
      );
      check((asked()['messages'] as List).first as Map)
          .deepEquals({'role': 'system', 'content': 'Answer in Danish.'});
      check((asked()['params'] as Map)['temperature']).equals(0.25);
    });

    test('a window\'s chat saved with no model has its settings', () async {
      await advanced();
      const chatId = 'chat-plain';
      owui.chats.seed(chatId, userId: 'user-ada', title: 'Glaze notes');
      await runtime.container
          .read(syncEngineProvider.notifier)
          .pullChatNow(chatId);
      final own = await settings.get(
        const ChatSettingsQuery(chatId: chatId, modelId: 'harbor-model'),
      );
      check(own.entry).not((it) => it.equals(ChatSettingsEntry.none));
      final plain = await settings.get(const ChatSettingsQuery(chatId: chatId));
      check(plain.entry).equals(own.entry);
    });
  });
}
