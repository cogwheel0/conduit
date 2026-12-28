import 'dart:async';
import 'dart:convert';
import 'dart:io' show Directory;
import 'dart:typed_data';

import 'package:conduit_core/features/chat/providers/context_attachments_provider.dart';
import 'package:conduit_core/features/direct_connections/direct_connections.dart';
import 'package:conduit_core/features/tools/providers/tools_providers.dart';
import 'package:conduit_core/features/integrations/providers/personal_connections_providers.dart';
import 'package:drift/drift.dart' show QueryExecutor;
import 'package:conduit_core/providers/host_ports.dart';
import 'package:conduit_core/ports/database_opener.dart';
import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/database/daos/outbox_dao.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/providers/temporary_chat_save.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/composer/composer_busy.dart';
import 'package:conduit_core/features/chat/composer/composer_draft_binding.dart';
import 'package:conduit_core/features/chat/composer/composer_draft_context.dart';
import 'package:conduit_core/features/chat/services/chat_draft_queue.dart';
import 'package:conduit_core/features/chat/services/chat_message_actions.dart';
import 'package:conduit_core/features/chat/services/chat_turn_gate.dart';
import 'package:conduit_core/features/chat/services/historical_message_regeneration.dart';
import 'package:conduit_core/features/hermes/services/hermes_session_provenance.dart';
import 'package:conduit_core/models/backend_config.dart';
import 'package:conduit_core/models/chat_comparison.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/folder.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/toggle_filter.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/features/chat/providers/reasoning_effort_provider.dart'
    show localReasoningEffortsProvider;
import 'package:conduit_core/providers/account_change_chats.dart'
    show ChatOwner, chatOwnerOf;
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/chat_completion_transport.dart'
    show ContinueAnswerNeedsConnection;
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/socket_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:conduit_core/testing/openwebui_storage_overrides.dart';
import 'package:dio/dio.dart';
import 'package:drift/native.dart';
import 'package:riverpod/misc.dart' show Override;
import 'package:riverpod/riverpod.dart';
import 'package:conduit_core/features/chat/services/chat_backend_readiness.dart'
    show kAccountRightsWait;
import 'package:test/test.dart';

import '../../../support/on_fake_time.dart';

part 'temporary_chat_save_cases.dart';
part 'temporary_chat_send_support.dart';

void main() {
  setUp(() => PreferencesStore.debugOverride(InMemoryKeyValueStore()));
  tearDown(PreferencesStore.debugReset);

  late AppDatabase store;
  late void Function() changeAccount;
  late void Function([bool on]) enforce;
  setUp(() => store = AppDatabase(NativeDatabase.memory()));
  tearDown(() => store.close());

  ProviderContainer signedInTo(
    _Server server, {
    bool enforced = false,
    Model model = _model,
    List<Override> overrides = const [],
    Future<Map<String, dynamic>> Function()? permissions,
    SocketService? socket,
  }) {
    final client = NotifierProvider<_Client, ApiService>(() => _Client(server));
    final rights = NotifierProvider<_Rights, bool>(() => _Rights(enforced));
    final container = ProviderContainer(
      overrides: [
        ...openWebUiStorageOpenOverrides(database: store),
        apiServiceProvider.overrideWith((ref) => ref.watch(client)),
        isAuthenticatedProvider2.overrideWithValue(true),
        openWebUiAuthSessionEpochProvider.overrideWith((ref) {
          ref.watch(client);
          return Object();
        }),
        modelsProvider.overrideWith(() => _Models(server, model)),
        foldersProvider.overrideWith(() => _Folders(server)),
        selectedModelProvider.overrideWith(() => _Selected(model)),
        reviewerModeProvider.overrideWithValue(false),
        if (permissions == null)
          temporaryChatEnforcedProvider.overrideWith((ref) => ref.watch(rights))
        else ...[
          currentUserProvider2.overrideWithValue(_heron),
          userPermissionsProvider.overrideWith((ref) {
            ref.watch(client);
            return permissions();
          }),
        ],
        socketServiceProvider.overrideWithValue(socket),
        ...overrides,
      ],
    );
    changeAccount = () => container.read(client.notifier).change();
    enforce = ([on = true]) => container.read(rights.notifier).enforce(on);
    addTearDown(container.dispose);
    container
      ..listen(chatMessagesProvider, (_, _) {})
      ..listen(activeConversationProvider, (_, _) {})
      ..listen(pendingFolderIdProvider, (_, _) {})
      // As the composer does: unheard, the switch falls back.
      ..listen(temporaryChatEnabledProvider, (_, _) {})
      ..read(temporaryChatEnabledProvider.notifier).set(true);
    return container;
  }

  _summaryCases((server, more) => signedInTo(server, overrides: more));
  group(
    'a shortened temporary chat:',
    () => _shortenedChatCases(
      (server, more) => signedInTo(server, overrides: more),
      () => store,
    ),
  );

  // Whether a message is temporary is settled as it is sent. While it waits,
  // the user may leave its chat, which puts the switch back.
  final leave = <String, void Function(ProviderContainer)>{
    'New Chat is pressed': startNewChat,
    'another chat is opened': (container) {
      container.read(temporaryChatEnabledProvider.notifier).set(false);
      container
          .read(activeConversationProvider.notifier)
          .set(
            withChatStorageProvenance(
              chat('stored', const []),
              ChatStorageKind.openWebUi,
            ),
          );
    },
    'the account changes': (container) {
      changeAccount();
      startNewChat(container);
    },
  };
  for (final wait in _Wait.values) {
    final file = wait == _Wait.file ? ['file-1'] : null;
    final send = <String, Future<void> Function(ProviderContainer)>{
      'first message': (c) {
        c.read(activeConversationProvider.notifier).clear();
        c.read(chatMessagesProvider.notifier).clearMessages();
        // A model picked for the chat, which a list still loading may offer.
        c.read(selectedModelProvider.notifier).set(_model);
        c.read(isManualModelSelectionProvider.notifier).set(true);
        return durableSend(c, 'Any egrets?', file);
      },
      'second message': (c) => durableSend(c, 'Any egrets?', file),
      'regenerated answer': (c) => regenerateHistoricalMessageById(c, 'a1'),
      'edit': (c) =>
          resendEditedUserMessage(c, messageId: 'q1', newText: 'Any egrets?'),
    };
    for (final MapEntry(key: what, value: start) in send.entries) {
      for (final MapEntry(key: left, value: go) in leave.entries) {
        test('a temporary $what goes nowhere when $left while it waits for '
            'its ${wait.name}', () async {
          final server = _Server()..held = wait;
          final container = signedInTo(server);
          final messages = [
            ChatMessage(
              id: 'q1',
              role: 'user',
              content: 'Any herons?',
              timestamp: DateTime.utc(2026),
              attachmentIds: file,
            ),
            ChatMessage(
              id: 'a1',
              role: 'assistant',
              content: 'Two.',
              timestamp: DateTime.utc(2026),
              model: _model.id,
              metadata: const {'parentId': 'q1'},
            ),
          ];
          container
              .read(activeConversationProvider.notifier)
              .set(
                chat('local:6f1c4b1e-1d7a-4c49-9a8d-6a1f3e2b9c10', messages),
              );
          final ended = start(container).then((_) {}, onError: (Object _) {});
          await Future.any([server.asked.future, ended]);
          check(server.asked.isCompleted).isTrue();

          go(container);
          final shown = container.read(activeConversationProvider)?.id;
          server.answer.complete();
          await ended;
          await pumpEventQueue();

          check(server.created).isEmpty();
          check(server.completions).isEmpty();
          check(await store.select(store.outboxOps).get()).isEmpty();
          check(await store.select(store.messages).get()).isEmpty();
          check(container.read(activeConversationProvider)?.id).equals(shown);
        });
      }
    }
  }

  // The composer offers no pictures then, but the server may still make or
  // edit one, as it did before.
  final incapable = _model.copyWith(
    metadata: const {
      'info': {
        'meta': {
          'capabilities': {'image_generation': false},
        },
      },
    },
  );
  for (final (what, model, enabled, permissions, asks) in [
    ('the server has them off', _model, false, const <String, dynamic>{}, true),
    (
      'the model is without them',
      incapable,
      true,
      const <String, dynamic>{},
      true,
    ),
    ('the permissions are not read yet', _model, true, null, true),
    (
      'the account may not have them',
      _model,
      true,
      const <String, dynamic>{
        'features': {'image_generation': false},
      },
      false,
    ),
  ]) {
    for (final (how, regenerate) in [
      (
        'last',
        (ProviderContainer c) => c.read(regenerateLastMessageProvider)(),
      ),
      (
        'chosen',
        (ProviderContainer c) => regenerateHistoricalMessageById(c, 'a1'),
      ),
    ]) {
      test('Regenerate of the $how answer, a picture, asks for '
          '${asks ? 'a picture' : 'text'} when $what', () async {
        final server = _Server();
        final container = signedInTo(
          server,
          model: model,
          overrides: [
            backendConfigProvider.overrideWithBuild(
              (_, _) => BackendConfig(enableImageGeneration: enabled),
            ),
            userPermissionsProvider.overrideWith(
              (ref) => permissions ?? Completer<Map<String, dynamic>>().future,
            ),
          ],
        );
        await container.read(backendConfigProvider.future);
        if (permissions != null) {
          await container.read(userPermissionsProvider.future);
        }
        container.read(imageGenerationEnabledProvider.notifier).set(false);
        container
            .read(activeConversationProvider.notifier)
            .set(
              chat('local:6f1c4b1e-1d7a-4c49-9a8d-6a1f3e2b9c10', [
                ChatMessage(
                  id: 'q1',
                  role: 'user',
                  content: 'Draw a heron',
                  timestamp: DateTime.utc(2026),
                ),
                ChatMessage(
                  id: 'a1',
                  role: 'assistant',
                  content: '',
                  timestamp: DateTime.utc(2026),
                  model: _model.id,
                  files: const [
                    {'type': 'image', 'url': '/api/v1/files/heron/content'},
                  ],
                  metadata: const {'parentId': 'q1'},
                ),
              ]),
            );
        await regenerate(container);
        check(
          (server.completions.single['features'] as Map)['image_generation'],
        ).equals(asks);
      });
    }
  }

  Future<void> list(String folder) =>
      store.foldersDao.upsertServerFolder({'id': folder, 'name': 'Work'});

  // It is on screen by then: only an error tells the page to keep the words.
  test(
    'a temporary message whose chat is left before it goes out is refused',
    () async {
      final server = _Server()..holdsFolders = true;
      final container = signedInTo(server);
      container
          .read(activeConversationProvider.notifier)
          .set(
            chat(
              'local:6f1c4b1e-1d7a-4c49-9a8d-6a1f3e2b9c10',
              const [],
            ).copyWith(folderId: 'folder-1'),
          );
      final shown = <ChatSendPlaceholderHandle>[];
      final refused = check(
        durableSend(
          container,
          'Any egrets?',
          null,
          onAssistantPlaceholderCreated: shown.add,
        ),
      ).throws<ChatSendNotSent>();
      await server.asked.future;
      check(shown).length.equals(1);

      startNewChat(container);
      server.answer.complete();
      await refused;
      check(server.completions).isEmpty();
    },
  );

  test('a temporary message is sent once its answer begins, not once it is '
      'over', () async {
    final server = _Server()
      ..streams = (StreamController<Uint8List>()
        ..add(
          utf8.encode('data: {"choices":[{"delta":{"content":"Two"}}]}\n\n'),
        ));
    addTearDown(() => unawaited(server.streams!.close()));
    final container = signedInTo(server);

    await durableSend(container, 'Any herons?', null);

    check(server.completions).length.equals(1);
    check(container.read(chatMessagesProvider).last.isStreaming).isTrue();
  });

  _withoutLiveUpdatesCases(
    (server, more) => signedInTo(server, overrides: more),
  );

  // Switched while the message waits, the switch is the next message's.
  for (final temporary in [true, false]) {
    for (final wait in _Wait.values) {
      test('a message sent with Temporary Chat ${temporary ? 'on' : 'off'} is '
          'sent so when it is switched while waiting for its '
          '${wait.name}', () async {
        final server = _Server()..held = wait;
        final container = signedInTo(server);
        container.read(temporaryChatEnabledProvider.notifier).set(temporary);
        container.read(selectedModelProvider.notifier).set(_model);
        container.read(isManualModelSelectionProvider.notifier).set(true);
        final ended = durableSend(
          container,
          'Any egrets?',
          wait == _Wait.file ? ['file-1'] : null,
        ).then((_) {}, onError: (Object _) {});
        await server.asked.future;

        container.read(temporaryChatEnabledProvider.notifier).set(!temporary);
        server.answer.complete();
        await ended;

        final stored = await store.select(store.messages).get();
        if (temporary) {
          check(stored).isEmpty();
          check(server.created).isEmpty();
          check(server.completions.single['chat_id'] as String)
              .startsWith('local:');
        } else {
          check(stored).isNotEmpty();
        }
      });
    }
  }

  // The account's rights are read after sign-in: a send may be out by then.
  // A file is looked up last before the message is stored.
  for (final lifted in [false, true]) {
    test('a message is temporary once the server is found to keep no chat '
        'while it waits for its file${lifted ? ', and stays so when the server '
                  'then keeps them again' : ''}', () async {
      final server = _Server()..held = _Wait.file;
      final container = signedInTo(server);
      container.read(temporaryChatEnabledProvider.notifier).set(false);
      container.read(selectedModelProvider.notifier).set(_model);
      container.read(isManualModelSelectionProvider.notifier).set(true);
      final shown = <ChatSendPlaceholderHandle>[];
      var admitted = false;
      var committed = 0;
      final ended = durableSend(
        container,
        'Any egrets?',
        ['file-1'],
        onAssistantPlaceholderCreated: shown.add,
        onAdmissionCommitted: (_) => admitted = true,
        onCommitted: () {
          committed++;
          if (lifted) enforce(false);
        },
      );
      await server.asked.future;

      enforce();
      server.answer.complete();
      await ended;

      check(admitted).isFalse();
      check(committed).equals(1);
      check(server.created).isEmpty();
      check(await store.select(store.messages).get()).isEmpty();
      check(await store.select(store.outboxOps).get()).isEmpty();
      check(server.completions.single['chat_id'] as String)
          .startsWith('local:');
      // One message on screen, the one the page was told of.
      check(shown).length.equals(1);
      check(container.read(chatMessagesProvider).map((m) => m.id)).deepEquals([
        shown.single.userMessageId!,
        shown.single.assistantMessageId,
      ]);
      check(shown.single.ownsActiveChat(container)).isTrue();
      check(openChatIsTemporary(container.read)).isTrue();
    });
  }

  // It cannot be kept, and its chat is gone: it is refused, not sent to the
  // chat or the account that is there now.
  for (final MapEntry(key: left, value: go) in leave.entries) {
    test('a message the server will not keep goes nowhere when $left while it '
        'waits', () async {
      final server = _Server()..held = _Wait.file;
      final container = signedInTo(server);
      container.read(temporaryChatEnabledProvider.notifier).set(false);
      final refused = check(durableSend(container, 'Any egrets?', ['file-1']))
          .throws<Object>();
      await server.asked.future;

      enforce();
      go(container);
      final chat = container.read(activeConversationProvider)?.id;
      final messages = container.read(chatMessagesProvider);
      server.answer.complete();
      await refused;

      check(server.completions).isEmpty();
      check(server.created).isEmpty();
      check(await store.select(store.messages).get()).isEmpty();
      check(container.read(activeConversationProvider)?.id).equals(chat);
      check(container.read(chatMessagesProvider)).deepEquals(messages);
    });
  }

  for (final runsCode in [false, true]) {
    test('a comparison with the code interpreter on '
        '${runsCode ? 'is sent with it' : 'says which models cannot run it'}, '
        'as the server has it', () async {
      final container = signedInTo(
        _Server(),
        overrides: [
          codeInterpreterEnabledProvider.overrideWithBuild((_, _) => true),
          backendConfigProvider.overrideWithBuild(
            (ref, _) => BackendConfig(
              serverId: ref.read(apiServiceProvider)!.serverConfig.id,
              enableCodeInterpreter: runsCode,
              codeInterpreterEngine: 'jupyter',
            ),
          ),
          userPermissionsProvider.overrideWith(
            (ref) async => const {
              'features': {'code_interpreter': true},
            },
          ),
        ],
      );
      container.read(temporaryChatEnabledProvider.notifier).set(false);
      await container.read(backendConfigProvider.future);
      await container.read(userPermissionsProvider.future);
      final sent = durableCompareSend(
        container,
        'Sum?',
        null,
        models: const [_model, _model],
      );

      if (!runsCode) {
        await check(sent).throws<ComparisonAdmissionException>(
          (it) => it
              .has((e) => e.reason, 'reason')
              .equals(ComparisonAdmissionFailure.interpreterUnsupported),
        );
        return;
      }
      check(await sent).length.equals(2);
      final queued = (await store.select(store.outboxOps).get()).singleWhere(
        (op) => op.kind == OutboxKind.requestCompletion.name,
      );
      check(
        RequestCompletionPayload.fromJson(
          jsonDecode(queued.payload) as Map<String, dynamic>,
        ).enableCodeInterpreter,
      ).equals(true);
    });
  }

  // The account's own permissions, being read as the message is sent.
  const onlyTemporary = {
    'chat': {'temporary': true, 'temporary_enforced': true},
  };
  const free = {'chat': <String, dynamic>{}};
  for (final (what, before, change, after, kept) in [
    (
      'read again, for an account that keeps none',
      onlyTemporary,
      (ProviderContainer c) => c.invalidate(userPermissionsProvider),
      null,
      false,
    ),
    (
      'read for the first time, for one that keeps none',
      null,
      (ProviderContainer _) {},
      onlyTemporary,
      false,
    ),
    (
      'read for another account, which keeps its chats',
      onlyTemporary,
      (ProviderContainer _) => changeAccount(),
      free,
      true,
    ),
    (
      'read for another account, which keeps none',
      free,
      (ProviderContainer _) => changeAccount(),
      onlyTemporary,
      false,
    ),
  ]) {
    for (final compared in [false, true]) {
      test('a ${compared ? 'comparison' : 'message'} sent while the '
          'permissions are $what, starts '
          '${kept ? 'a stored chat' : 'no stored chat'}', () async {
        var answer = before == null
            ? Completer<Map<String, dynamic>>()
            : (Completer<Map<String, dynamic>>()..complete(before));
        final server = _Server();
        final container = signedInTo(server, permissions: () => answer.future);
        container.listen(temporaryChatEnforcedProvider, (_, _) {});
        if (before != null) {
          await container.read(userPermissionsProvider.future);
          await pumpEventQueue();
          answer = Completer();
        }
        change(container);
        container.read(temporaryChatEnabledProvider.notifier).set(false);
        final sent = compared
            ? durableCompareSend(
                container,
                'Any egrets?',
                null,
                models: const [_model, _model],
              )
            : durableSend(container, 'Any egrets?', null);
        final ended = compared && !kept
            ? check(sent).throws<ComparisonAdmissionException>(
                (it) => it
                    .has((e) => e.reason, 'reason')
                    .equals(ComparisonAdmissionFailure.unavailable),
              )
            : sent;
        await pumpEventQueue();
        if (after != null) {
          // Nothing is stored before the account is known.
          check(await store.select(store.messages).get()).isEmpty();
          answer.complete(after);
        }
        await ended;

        final stored = await store.select(store.messages).get();
        check(stored.isNotEmpty).equals(kept);
        if (compared || kept) return;
        // The message went out all the same, in a temporary chat.
        check(server.completions).length.equals(1);
        check(server.created).isEmpty();
        check(container.read(activeConversationProvider)?.id)
            .isNotNull()
            .startsWith('local:');
        check(container.read(chatMessagesProvider).map((m) => m.content))
            .deepEquals(['Any egrets?', 'Two herons.']);
      });
    }
  }

  for (final compared in [false, true]) {
    test('a ${compared ? 'comparison' : 'message'} waiting to hear what its '
        'account may do does not go by the account that takes over', () async {
      var answer = Completer<Map<String, dynamic>>();
      final server = _Server();
      final container = signedInTo(server, permissions: () => answer.future);
      container.listen(temporaryChatEnforcedProvider, (_, _) {});
      container.read(temporaryChatEnabledProvider.notifier).set(false);
      final sent = compared
          ? durableCompareSend(
              container,
              'Any egrets?',
              null,
              models: const [_model, _model],
            )
          : durableSend(container, 'Any egrets?', null);
      await pumpEventQueue();
      final asked = answer;
      answer = Completer()..complete(onlyTemporary);
      changeAccount();
      check(container.read(temporaryChatEnforcedProvider)).isFalse();
      await pumpEventQueue();
      check(container.read(temporaryChatEnforcedProvider)).isTrue();
      asked.complete(free);
      await sent;

      // It is the first account's, in its own store and queue.
      check(await store.select(store.messages).get()).isNotEmpty();
      check(await store.select(store.outboxOps).get()).isNotEmpty();
      check(server.completions).isEmpty();
    });
  }

  test(
    'a message waits three seconds, no longer, to hear what its account may '
    'do',
    () => onFakeTime(() async {
      final container = signedInTo(
        _Server(),
        permissions: () => Completer<Map<String, dynamic>>().future,
      );
      container.read(temporaryChatEnabledProvider.notifier).set(false);
      var stored = false;
      final sent = durableSend(
        container,
        'Any egrets?',
        null,
      ).whenComplete(() => stored = true);
      await Future<void>.delayed(
        kAccountRightsWait - const Duration(milliseconds: 1),
      );
      check(stored).isFalse();
      check(await store.select(store.messages).get()).isEmpty();
      await Future<void>.delayed(const Duration(milliseconds: 1));
      await sent;
      check(await store.select(store.messages).get()).isNotEmpty();
    }),
  );

  test('a comparison is refused once the server is found to keep no chat '
      'while it waits for its file', () async {
    final server = _Server()..held = _Wait.file;
    final container = signedInTo(server);
    container.read(temporaryChatEnabledProvider.notifier).set(false);
    final ended = check(
      durableCompareSend(
        container,
        'Any egrets?',
        ['file-1'],
        models: const [_model, _model],
      ),
    ).throws<ComparisonAdmissionException>();
    await server.asked.future;

    enforce();
    server.answer.complete();
    await ended;

    check(await store.select(store.messages).get()).isEmpty();
    check(await store.select(store.outboxOps).get()).isEmpty();
    check(container.read(chatMessagesProvider)).isEmpty();
  });

  test('a comparison sent with Temporary Chat off is stored, in its own chat, '
      'when it is switched on and another chat is opened while it waits for '
      'its file', () async {
    final server = _Server()..held = _Wait.file;
    final container = signedInTo(server);
    final toggle = container.read(temporaryChatEnabledProvider.notifier)
      ..set(false);
    final ended = durableCompareSend(
      container,
      'Any egrets?',
      ['file-1'],
      models: const [_model, _model],
    );
    await server.asked.future;

    leave['another chat is opened']!(container);
    toggle.set(true);
    server.answer.complete();
    await ended;

    final stored = await store.select(store.messages).get();
    check(stored.map((row) => row.chatId).toSet()).single
        .not((chat) => chat.equals('stored'));
    check(container.read(activeConversationProvider)?.id).equals('stored');
    check(container.read(chatMessagesProvider)).isEmpty();
  });

  test('a comparison is offered where its send is taken', () {
    for (final (temporary, enforced) in [
      (false, false),
      (true, false),
      (false, true),
    ]) {
      final container = signedInTo(_Server(), enforced: enforced);
      container.read(temporaryChatEnabledProvider.notifier).set(temporary);
      check(container.read(comparisonRuntimeAvailableProvider))
          .equals(!temporary && !enforced);
      // With Advanced off, as here, only the command goes.
      final (read, off) = (container.read, comparisonCommandAvailableFor);
      check(comparisonAnswersFor(read, model: _model, chat: null)).equals(!temporary && !enforced);
      check(off(read, model: _model, chat: null)).isFalse();
    }
  });

  test(
    'a send asked for in a blank draft is not sent from another one',
    () async {
      final server = _Server();
      final container = signedInTo(server);
      final asked = captureChatSendOwner(container);
      startNewChat(container);

      await check(durableSend(container, 'Any herons?', null, askedBy: asked))
          .throws<ChatSendNotSent>();
      check(server.completions).isEmpty();
      check(await store.select(store.messages).get()).isEmpty();
    },
  );

  // The switch is the next new chat's.
  test('an open chat says itself whether it is temporary', () {
    final container = signedInTo(_Server());
    final open = container.read(activeConversationProvider.notifier);
    final toggle = container.read(temporaryChatEnabledProvider.notifier);
    final unstored = chat('local:unstored', const []);
    for (final (shown, temporary) in [
      (unstored, true),
      (withChatStorageProvenance(unstored, ChatStorageKind.openWebUi), false),
      (chat('stored', const []), false),
      // One read back from the session list, by its id.
      (chat('local:hermes_2', const []), false),
      (markNativeHermesConversation(chat('local:hermes_1', const [])), false),
    ]) {
      for (final on in [true, false]) {
        toggle.set(on);
        open.set(shown);
        check(openChatIsTemporary(container.read)).equals(temporary);
        open.clear();
        check(openChatIsTemporary(container.read)).equals(on);
      }
    }
  });

  test('a server that makes every chat temporary gets a temporary one, '
      'however the switch was left', () async {
    final server = _Server();
    final container = signedInTo(server, enforced: true);
    container.read(temporaryChatEnabledProvider.notifier).set(false);

    await durableSend(container, 'Any herons?', null);

    check(await store.select(store.messages).get()).isEmpty();
    check(server.created).isEmpty();
    check(server.completions).length.equals(1);
  });

  test('a temporary chat names the folder it was started in while the account '
      'has it, and is not stored', () async {
    final server = _Server();
    final container = signedInTo(server);
    await list('folder-1');
    await container.read(apiServiceProvider)!.getBackendConfig();
    container.read(pendingFolderIdProvider.notifier).set('folder-1');
    List<Object?> named() => [
      for (final body in server.completions) body['folder_id'],
    ];

    await sendMessageWithContainer(container, 'Any herons?', null);
    await sendMessageWithContainer(container, 'And egrets?', null);
    await regenerateMessage(container, 'And egrets?', null);
    check(named()).deepEquals(['folder-1', 'folder-1', 'folder-1']);

    // Deleted, or another account is in charge, which has other folders.
    await store.foldersDao.hardDelete('folder-1');
    await list('folder-2');
    await pumpEventQueue();
    await sendMessageWithContainer(container, 'And cranes?', null);
    check(named().last).isNull();

    check(server.created).isEmpty();
    check(container.read(pendingFolderIdProvider)).isNull();
  });

  const localFolder = 'local:0f0c6a52-51f4-4f57-9d0e-3f1f2b0c7a11';

  /// Folder [localFolder], made here, gets the id 'folder-1' from the server.
  Future<void> makeFolder(ProviderContainer container) => container
      .read(syncEngineProvider.notifier)
      .remapperForTesting!
      .remapFolder(
        localId: localFolder,
        serverId: 'folder-1',
        serverUpdatedAt: 7000,
      );

  test('a temporary chat begun in a folder before the server made it names it '
      'from then on', () async {
    final server = _Server();
    final container = signedInTo(server);
    await container.read(apiServiceProvider)!.getBackendConfig();
    await store.foldersDao.upsertFolderWithOutbox(
      id: localFolder,
      name: 'Work',
      createIfAbsent: true,
    );
    container.read(pendingFolderIdProvider.notifier).set(localFolder);
    await sendMessageWithContainer(container, 'Any herons?', null);

    await makeFolder(container);
    await sendMessageWithContainer(container, 'And egrets?', null);
    check(server.completions.last['folder_id']).equals('folder-1');
  });

  // The draft's folder takes the server's id as soon as there is one.
  for (final sent in ['message', 'comparison', 'temporary message']) {
    test('a $sent opens its chat when the server makes its folder while it '
        'waits for its file', () async {
      final server = _Server()..held = _Wait.file;
      final container = signedInTo(server);
      container
          .read(temporaryChatEnabledProvider.notifier)
          .set(sent == 'temporary message');
      await container.read(modelsProvider.future);
      await container.read(apiServiceProvider)!.getBackendConfig();
      await store.foldersDao.upsertFolderWithOutbox(
        id: localFolder,
        name: 'Work',
        createIfAbsent: true,
      );
      final folder = container.read(pendingFolderIdProvider.notifier)
        ..set(localFolder);
      final ended = sent == 'comparison'
          ? durableCompareSend(
              container,
              'Any egrets?',
              ['file-1'],
              models: const [_model, _model],
            )
          : durableSend(container, 'Any egrets?', ['file-1']);
      await server.asked.future;

      await makeFolder(container);
      folder.set('folder-1');
      server.answer.complete();
      await ended;

      final open = container.read(activeConversationProvider);
      check(open).isNotNull();
      check(container.read(pendingFolderIdProvider)).isNull();
      if (sent == 'temporary message') {
        check(open!.folderId).equals('folder-1');
        check(server.completions.single['folder_id']).equals('folder-1');
      }
    });
  }

  test('a stored chat is found in its folder by the server itself', () async {
    final server = _Server();
    final container = signedInTo(server);
    container.read(temporaryChatEnabledProvider.notifier).set(false);
    await list('folder-1');
    await container.read(apiServiceProvider)!.getBackendConfig();
    container.read(pendingFolderIdProvider.notifier).set('folder-1');

    await sendMessageWithContainer(container, 'Any herons?', null);

    check(server.created).length.equals(1);
    check(server.completions.single.containsKey('folder_id')).isFalse();
  });

  group('a temporary chat a Direct model was asked in last', () {
    const chatId = 'local:6f1c4b1e-1d7a-4c49-9a8d-6a1f3e2b9c10';
    const home = ServerConfig(
      id: 'first',
      name: 'Home',
      url: 'https://first.example.test',
    );
    final asked = _askedOfDirect;

    Future<ProviderContainer> opened(
      _Server server, {
      List<ChatMessage>? messages,
      ServerConfig Function()? at,
      List<ServerConfig> accounts = const [home],
      SocketService? socket,
      bool Function()? mayHaveOne,
      List<Override> more = const [],
    }) async {
      final container = signedInTo(
        server,
        overrides: [
          activeServerProvider.overrideWith((_) async => at?.call() ?? home),
          personalConnectionsOfferedProvider.overrideWithValue(true),
          serverConfigsProvider.overrideWith((_) async => accounts),
          ...more,
          if (mayHaveOne != null)
            temporaryChatAllowedProvider.overrideWith((_) => mayHaveOne()),
          if (socket != null)
            temporaryChatNeedsSocketProvider.overrideWithValue(true),
          databaseOpenerProvider.overrideWithValue(_MemoryDatabaseOpener()),
        ],
        socket: socket,
      );
      await container.read(activeServerProvider.future);
      await container.read(serverConfigsProvider.future);
      container
          .read(openWebUiCertifiedDatabaseServerProvider.notifier)
          .set(home.id);
      container
          .read(activeConversationProvider.notifier)
          .set(
            chat(chatId, messages ?? asked).copyWith(
              model: 'direct:reef:reef',
              metadata: const {'backend': 'direct', 'directProfileId': 'reef'},
            ),
          );
      container.read(isManualModelSelectionProvider.notifier).set(true);
      container.read(selectedModelProvider.notifier).set(_model);
      return container;
    }

    /// The last step of what starts after a yes to [earlier]; the new chat's id.
    Future<String> takenAlong(
      ProviderContainer container,
      EarlierMessages earlier,
    ) async {
      final yes = EarlierMessagesYes(earlier);
      await readyToTakeEarlierMessages(container, yes);
      check(takeAgreedEarlierMessages(container, yes)).isTrue();
      return container.read(activeConversationProvider)!.id;
    }

    for (final MapEntry(key: what, value: start)
        in <String, Future<void> Function(ProviderContainer)>{
          'message': (c) => durableSend(c, 'Any egrets?', null),
          'message whose page got ready itself': (c) =>
              durableSend(c, 'Any egrets?', null, backendPrepared: true),
          'regenerated answer': (c) => regenerateHistoricalMessageById(c, 'a1'),
          'edit': (c) => resendEditedUserMessage(
            c,
            messageId: 'q1',
            newText: 'Any egrets?',
          ),
        }.entries) {
      test('a $what on the account\'s is refused, and leaves the chat as it '
          'was', () async {
        final server = _Server();
        final container = await opened(server);
        await check(start(container)).throws<EarlierMessagesNotSent>(
          (it) => it.has((e) => e.earlier, 'earlier')
            ..has((e) => e.server, 'server').equals('Home')
            ..has((e) => e.serverHost, 'host').isNull()
            ..has((e) => e.hasDocuments, 'documents').isFalse(),
        );
        check(server.completions).isEmpty();
        check(container.read(chatMessagesProvider)).deepEquals(asked);
        check(container.read(activeConversationProvider)?.id).equals(chatId);
      });
    }

    for (final (what, (name, url), others, called)
        in <
          (String, (String, String), List<(String, String)>, (String, String?))
        >[
          (
            'its host, where another server has its name',
            ('Home', 'https://first.example.test'),
            [('Home', 'https://other.example.test')],
            ('Home', 'first.example.test'),
          ),
          (
            'its host and port, where that one is at the same host',
            ('Home', 'http://10.0.0.2:3000'),
            [('Home', 'http://10.0.0.2:8080')],
            ('Home', '10.0.0.2:3000'),
          ),
          (
            'its host and port alone, where both are named after the host',
            ('10.0.0.2', 'http://10.0.0.2:3000'),
            [('10.0.0.2', 'http://10.0.0.2:8080')],
            ('10.0.0.2:3000', null),
          ),
          (
            'its host and port alone, where it is called like its host and the '
                'other is elsewhere',
            ('harbor', 'http://harbor:3000'),
            [('harbor', 'http://10.0.0.2:3000')],
            ('harbor:3000', null),
          ),
          (
            'nothing, where the other account is on the same server',
            ('Home', 'http://10.0.0.2:3000'),
            [('Home', 'http://10.0.0.2:3000')],
            ('Home', null),
          ),
          (
            'nothing, where the other server at its host has another name',
            ('10.0.0.2', 'http://10.0.0.2:3000'),
            [('Lab', 'http://10.0.0.2:8080')],
            ('10.0.0.2', null),
          ),
        ]) {
      test('adds to the server\'s name $what', () async {
        final server = home.copyWith(name: name, url: url);
        final container = await opened(
          _Server(),
          at: () => server,
          accounts: [
            server,
            for (final (index, (name, url)) in others.indexed)
              ServerConfig(id: 'other-$index', name: name, url: url),
          ],
        );
        final earlier = earlierMessagesNotSent(container)!;
        check((earlier.server, earlier.serverHost)).equals(called);
      });
    }

    test('says when a document is in it', () async {
      final container = await opened(
        _Server(),
        messages: [
          asked.first.copyWith(attachmentIds: const ['direct-local:tides']),
          asked.last,
        ],
      );
      check(earlierMessagesNotSent(container)!.hasDocuments).isTrue();
    });

    final tides = asked.first.copyWith(
      files: const [
        {'type': 'file', 'id': 'direct-local:tides', 'name': 'tides.md'},
      ],
    );
    for (final (what, after, holds) in <(String, List<ChatMessage>, bool)>[
      (
        'the last answer was asked for again in its place',
        [
          tides,
          asked.last.copyWith(
            content: 'Three.',
            versions: [
              ChatMessageVersion(
                id: 'a1-1',
                content: 'Two.',
                timestamp: DateTime.utc(2026),
              ),
            ],
          ),
        ],
        false,
      ),
      (
        'another version was kept beside it',
        [
          tides,
          asked.last.copyWith(
            versions: [
              ChatMessageVersion(
                id: 'a1-1',
                content: 'Three.',
                timestamp: DateTime.utc(2026),
              ),
            ],
          ),
        ],
        false,
      ),
      (
        'an earlier question changed',
        [tides.copyWith(content: 'Any owls?'), asked.last],
        false,
      ),
      (
        'another document took the first one\'s place',
        [
          tides.copyWith(
            files: const [
              {'type': 'file', 'id': 'direct-local:moon', 'name': 'moon.md'},
            ],
          ),
          asked.last,
        ],
        false,
      ),
      (
        'more was said',
        [tides, asked.last, asked.first.copyWith(id: 'q2')],
        false,
      ),
      (
        'only follow-ups were suggested',
        [
          tides,
          asked.last.copyWith(followUps: const ['And owls?']),
        ],
        true,
      ),
    ]) {
      test(
        'a yes ${holds ? 'still holds' : 'is asked for again'} where $what',
        () async {
          final container = await opened(
            _Server(),
            messages: [tides, asked.last],
          );
          final earlier = earlierMessagesNotSent(container)!;
          check(earlier.agreement).not((it) => it.contains('Two.'));
          container.read(chatMessagesProvider.notifier).setMessages(after);
          final taken = takenAlong(container, earlier);
          if (holds) {
            check(await taken).not((it) => it.equals(chatId));
            return;
          }
          await check(taken).throws<EarlierMessagesNotSent>(
            (it) => it
                .has((e) => e.earlier.agreement, 'what to ask now')
                .not((it) => it.equals(earlier.agreement)),
          );
          check(container.read(activeConversationProvider)?.id).equals(chatId);
        },
      );
    }

    test('a yes is asked for again where the server\'s address was edited, '
        'which the agreement does not tell', () async {
      var server = home;
      final container = await opened(_Server(), at: () => server);
      final earlier = earlierMessagesNotSent(container)!;
      check(earlier.agreement).not((it) => it.contains('first.example.test'));
      server = home.copyWith(url: 'https://second.example.test');
      container.invalidate(activeServerProvider);
      await container.read(activeServerProvider.future);
      await check(takenAlong(container, earlier)).throws<ChatSendNotSent>();
      check(earlierMessagesNotSent(container)!.agreement)
          .not((it) => it.equals(earlier.agreement));
    });

    _connectionYesCases((more) => opened(_Server(), more: more));

    // What starts after a yes, and what the server is told then.
    final starts =
        <
          String,
          (
            Future<void> Function(ProviderContainer, EarlierMessagesYes?),
            List<String>,
          )
        >{
          'message': (
            (c, yes) => durableSend(c, 'Any egrets?', null, agreed: yes),
            ['Any herons?', 'Two.', 'Any egrets?'],
          ),
          'regenerated answer': (
            (c, yes) => regenerateHistoricalMessageById(c, 'a1', agreed: yes),
            ['Any herons?'],
          ),
          'edit': (
            (c, yes) => resendEditedUserMessage(
              c,
              agreed: yes,
              messageId: 'q1',
              newText: 'Any egrets?',
            ),
            ['Any egrets?'],
          ),
        };
    for (final MapEntry(key: what, value: (start, told)) in starts.entries) {
      test('a $what agreed to takes the chat along and goes out', () async {
        final server = _Server();
        final container = await opened(server);
        final notes = container.read(contextAttachmentsProvider.notifier)
          ..addNote(noteId: 'pier', displayName: 'Pier notes');
        final yes = EarlierMessagesYes(earlierMessagesNotSent(container)!);
        await start(container, yes);
        await server.completed.future;
        // What the box holds goes with a new question, once.
        final asks = what != 'regenerated answer';
        check('${server.completions.single}'.contains('pier')).equals(asks);
        check(notes.everywhere.isEmpty).equals(asks);
        check([
          for (final message in server.completions.single['messages'] as List)
            (message as Map)['content'],
        ]).deepEquals(told);
        check(container.read(activeConversationProvider)?.id)
            .isNotNull()
            .not((it) => it.equals(chatId));
        check(earlierMessagesNotSent(container)).isNull();
      });

      for (final (why, document) in [
        ('its server is not to be reached', false),
        ('a document is only on this device', true),
      ]) {
        test('a $what agreed to, but refused as $why, leaves the chat as it '
            'was', () async {
          final server = _Server()..refusesSettings = !document;
          final file = document ? ['direct-local:tides'] : null;
          final before = [
            asked.first.copyWith(attachmentIds: file),
            asked.last,
          ];
          final container = await opened(server, messages: before);
          final yes = EarlierMessagesYes(earlierMessagesNotSent(container)!);
          await check(
            what == 'message'
                ? durableSend(container, 'Any egrets?', file, agreed: yes)
                : start(container, yes),
          ).throws<Object>();
          check(server.completions).isEmpty();
          check(container.read(activeConversationProvider)?.id).equals(chatId);
          check(
            container
                .read(chatMessagesProvider)
                .map((message) => message.content),
          ).deepEquals(['Any herons?', 'Two.']);
          check(earlierMessagesNotSent(container)).isNotNull();
        });
      }
    }

    for (final (MapEntry(key: what, value: (start, told)), picked, later) in [
      for (final entry in starts.entries) ...[
        (
          entry,
          const ['direct_server:tide-tables', 'tides'],
          const Model(id: 'model-2', name: 'Model 2'),
        ),
        // Without any tool, and the Direct model picked again.
        (entry, const <String>[], null),
      ],
    ]) {
      test('a $what goes out with what it was agreed to with, '
          '${picked.length} tools, whatever is picked while the account is '
          'asked, and asks it nothing after the handover', () async {
        final server = _Server();
        final container = await opened(server);
        final tools = container.read(selectedToolIdsProvider.notifier);
        final terminal = container.read(selectedTerminalIdProvider.notifier);
        tools.set(picked);
        terminal.set('pier');
        await pumpEventQueue();
        final after =
            later ??
            container.read(directModelRegistryProvider).replaceProfileModels(
              DirectConnectionProfile(
                id: 'reef',
                name: 'Reef',
                adapterKey: 'ollama',
                baseUrl: 'http://reef.example.test',
              ),
              [DirectRemoteModel(id: 'reef')],
            ).single;
        server.onSettings = () {
          container.read(selectedModelProvider.notifier).set(after);
          tools.set(['direct_server:gone', 'gone']);
          terminal.set('gone');
        };
        container.listen(activeConversationProvider, (_, next) {
          if (next?.id != chatId) server.refusesSettings = true;
        });
        final yes = EarlierMessagesYes(earlierMessagesNotSent(container)!);
        // The page waits itself, and reads the tools after it.
        if (what == 'message') await readyToTakeEarlierMessages(container, yes);
        await (what == 'message'
            ? durableSend(
                container,
                'Any egrets?',
                null,
                toolIds: container.read(selectedToolIdsProvider),
                agreed: yes,
              )
            : start(container, yes));
        check(container.read(chatMessagesProvider).last.error).isNull();
        await server.completed.future;
        final request = server.completions.single;
        check([
          for (final message in request['messages'] as List)
            (message as Map)['content'],
        ]).deepEquals(told);
        check(request['model']).equals('model-1');
        final sentTools = '${request['tool_ids']} ${request['tool_servers']}';
        check(sentTools.contains('tides')).equals(picked.isNotEmpty);
        check(sentTools).not((it) => it.contains('gone'));
        check(request['terminal_id']).equals('pier');
        check(container.read(selectedModelProvider)?.id).equals(after.id);
      });

      if (picked.isNotEmpty) continue;
      for (final taken in [false, true]) {
        test('a $what of an account that may not have temporary chats '
            '${taken ? 'any more once it was agreed to ' : ''}is refused and '
            'asks nothing', () async {
          final server = _Server();
          var may = taken;
          final container = await opened(server, mayHaveOne: () => may);
          final yes = taken
              ? EarlierMessagesYes(earlierMessagesNotSent(container)!)
              : null;
          server.onSettings = () {
            may = false;
            container.invalidate(temporaryChatAllowedProvider);
          };
          await check(start(container, yes))
              .throws<TemporaryChatCannotGoOnException>();
          check(server.completions).isEmpty();
          check(container.read(activeConversationProvider)?.id).equals(chatId);
          check(container.read(chatMessagesProvider).map((m) => m.content))
              .deepEquals(['Any herons?', 'Two.']);
        });
      }
    }

    _whatWasAgreedToCases(opened, starts, asked, chatId);

    test('stays as it was when the connection it would hang on changed after '
        'the waits', () async {
      final socket = _Socket(home);
      final container = await opened(_Server(), socket: socket);
      final yes = EarlierMessagesYes(earlierMessagesNotSent(container)!);
      await readyToTakeEarlierMessages(container, yes);
      socket.session = 'socket-b';
      check(() => takeAgreedEarlierMessages(container, yes))
          .throws<ChatSendNotSent>();
      check(container.read(activeConversationProvider)?.id).equals(chatId);
      // The waits again, on the new one.
      await readyToTakeEarlierMessages(container, yes);
      check(takeAgreedEarlierMessages(container, yes)).isTrue();
      check(container.read(activeConversationProvider)!.id)
          .startsWith('local:socket-b:');
    });

    test('a message agreed to takes along just the context that was looked '
        'at', () async {
      final server = _Server();
      final container = await opened(server);
      final tray = container.read(contextAttachmentsProvider.notifier);
      void add(String name) => tray.addWeb(
        displayName: name,
        content: 'About $name.',
        url: 'https://birds.example.test/$name',
      );
      add('herons');
      await durableSend(
        container,
        'Any egrets?',
        null,
        agreed: EarlierMessagesYes(earlierMessagesNotSent(container)!),
        // Another one is added right after.
        onContextTaken: (taken) {
          check(taken.map((one) => one.displayName)).deepEquals(['herons']);
          add('owls');
        },
      );
      await server.completed.future;
      final request = jsonEncode(server.completions.single);
      check(request).contains('birds.example.test/herons');
      check(request).not((it) => it.contains('birds.example.test/owls'));
    });

    test('a waiting message removed before the handover can be put back '
        'after it', () async {
      final container = await opened(_Server());
      container.listen(chatDraftQueueProvider, (_, _) {});
      container.read(chatMessagesProvider.notifier).setMessages([
        asked.first,
        asked.last.copyWith(isStreaming: true),
      ]);
      final queue = container.read(chatDraftQueueProvider.notifier);
      final draft = queue.enqueue('Any egrets?')!;
      final from = container.read(activeChatDraftQueueProvider)!;
      check(queue.removeDraft(draft.id)).isTrue();
      container.read(chatMessagesProvider.notifier).finishStreaming();
      final next = await takenAlong(
        container,
        earlierMessagesNotSent(container)!,
      );
      container.read(chatMessagesProvider.notifier).setMessages([
        asked.first,
        asked.last.copyWith(isStreaming: true),
      ]);
      check(queue.restoreDraft(from, draft, 0)).isTrue();
      final now = container.read(activeChatDraftQueueProvider)!;
      check((now.chatId, now.drafts.single.text)).equals((next, 'Any egrets?'));

      // Not under another account, should the chat be open there.
      check(queue.removeDraft(draft.id)).isTrue();
      final chat = container.read(activeConversationProvider);
      changeAccount();
      container.read(activeConversationProvider.notifier).set(chat);
      check(queue.restoreDraft(from, draft, 0)).isFalse();
    });

    _saveChatCases(opened, chatId, asked);

    test('goes on as the account\'s after a yes, with its waiting messages and '
        'its draft, and nothing late finds the old one', () async {
      final server = _Server();
      final container = await opened(server);
      container.read(chatMessagesProvider.notifier).setMessages([
        asked.first,
        asked.last.copyWith(isStreaming: true),
      ]);
      final queue = container.read(chatDraftQueueProvider.notifier);
      container.listen(chatDraftQueueProvider, (_, _) {});
      final before = captureChatMutationOwner(
        container,
        container.read(activeConversationProvider),
      );
      final draft = container.read(composerDraftContextProvider);
      check(queue.enqueue('Any egrets?')).isNotNull();
      Future<void> queueIs(bool Function(ChatDraftQueue?) holds) {
        final told = Completer<void>();
        final watch = container.listen(activeChatDraftQueueProvider, (_, now) {
          if (!told.isCompleted && holds(now)) told.complete();
        }, fireImmediately: true);
        return told.future.whenComplete(watch.close);
      }

      container.read(chatMessagesProvider.notifier).finishStreaming();
      await queueIs((now) => now?.admissionFailed ?? false);
      // Nobody was asked: the message waits.
      check(server.completions).isEmpty();

      final earlier = earlierMessagesNotSent(container)!;
      final certified = container.read(
        openWebUiCertifiedDatabaseServerProvider.notifier,
      )..set('another');
      await check(takenAlong(container, earlier)).throws<ChatSendNotSent>();
      check(container.read(activeConversationProvider)?.id).equals(chatId);
      certified.set(home.id);
      final next = await takenAlong(container, earlier);
      final chatNow = container.read(activeConversationProvider)!;
      check(chatNow.id).equals(next);
      check(next).not((it) => it.equals(chatId));
      check(earlierMessagesNotSent(container)).isNull();
      check(chatMutationTokenStillActive(container, before)).isFalse();
      final draftNow = container.read(composerDraftContextProvider);
      check(
        draftFollowsChat(
          container.read,
          previousId: draft.chatId,
          nextId: draftNow.chatId,
        ),
      ).isTrue();
      check((draftNow.owner, draftNow.scope, draftNow.store))
          .equals((draft.owner, draft.scope, draft.store));

      check(container.read(activeChatDraftQueueProvider)?.drafts.single.text)
          .equals('Any egrets?');
      queue.retryAdmission();
      await queueIs((now) => now == null);
      await server.completed.future;
      check([
        for (final message in server.completions.single['messages'] as List)
          (message as Map)['content'],
      ]).deepEquals(['Any herons?', 'Two.', 'Any egrets?']);
    });
  });
}
