import 'dart:async';
import 'dart:io' show Directory, File;

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/chat/composer/composer_busy.dart';
import 'package:conduit_core/features/chat/models/chat_context_attachment.dart';
import 'package:conduit_core/features/chat/providers/context_attachments_provider.dart';
import 'package:conduit_core/features/chat/providers/attached_files_provider.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/services/chat_backend_readiness.dart';
import 'package:conduit_core/features/chat/services/chat_draft_queue.dart';
import 'package:conduit_core/features/direct_connections/services/direct_chat_bridge.dart'
    show DirectChatInputException, kDirectTransport;
import 'package:conduit_core/features/direct_connections/models/direct_connection_profile.dart';
import 'package:conduit_core/features/direct_connections/models/direct_remote_model.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart'
    show currentUserProvider2;
import 'package:conduit_core/features/direct_connections/services/direct_model_registry.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_run_transport.dart'
    show kHermesTransport;
import 'package:conduit_core/features/hermes/services/hermes_session_provenance.dart';
import 'package:conduit_core/features/librechat/models/librechat_account.dart';
import 'package:conduit_core/features/librechat/models/librechat_server.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart';
import 'package:conduit_core/features/librechat/providers/librechat_sync_providers.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/services/chat_completion_transport.dart'
    show kMessageNotSentMessage;
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:conduit_core/providers/openwebui_accounts_controller.dart'
    show forgetWaitingMessages, waitingMessagesProvider;
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/file_refusal.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/services/media_upload.dart'
    show kDirectChatOtherModelMessage;
import 'package:conduit_core/sync/id_remapper.dart' show RemapEvent;
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:drift/native.dart';
import 'package:riverpod/misc.dart' show Override, ProviderListenable;
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

/// The queue in every chat but a Hermes Desktop Gateway session's own: offered
/// behind any running answer, sent once it ends, committed when the send says,
/// held after a failed answer, and gone with its account or its temporary
/// chat. The send itself is the test's ([chatDraftQueueSendProvider]).
void main() {
  final now = DateTime.utc(2026, 12, 11);
  Conversation chat(String id, {Map<String, dynamic>? metadata}) =>
      Conversation(
        id: id,
        title: 'Kiln schedule',
        createdAt: now,
        updatedAt: now,
        metadata: metadata ?? const <String, dynamic>{},
      );

  final routes =
      <String, ({Conversation chat, Model? model, List<Override> overrides})>{
        'LibreChat': (
          chat: withChatStorageProvenance(
            chat('lc-1'),
            ChatStorageKind.libreChat,
          ),
          model: null,
          overrides: const <Override>[],
        ),
        'a Direct connection, kept on the device': (
          chat: withChatStorageProvenance(
            chat('direct-local:d1', metadata: {'backend': kDirectTransport}),
            ChatStorageKind.directLocal,
          ),
          model: null,
          overrides: const <Override>[],
        ),
        "Hermes's API server": (
          chat: markNativeHermesConversation(
            chat(
              'local:hermes_s1',
              metadata: {'backend': 'hermes', 'hermesSessionId': 's1'},
            ),
          ),
          model: hermesSyntheticModel(),
          overrides: const <Override>[],
        ),
        'a temporary Open WebUI chat': (
          chat: chat('local:t1'),
          model: null,
          overrides: <Override>[
            temporaryChatEnabledProvider.overrideWith(_TemporaryOn.new),
          ],
        ),
        'a temporary Direct chat': (
          chat: chat('local:dt1', metadata: {'backend': kDirectTransport}),
          model: null,
          overrides: const <Override>[],
        ),
        'reviewer mode': (
          chat: chat('chat-r1'),
          model: null,
          overrides: const <Override>[],
        ),
        'a Direct model in an Open WebUI chat': (
          chat: chat('chat-o2'),
          model: _directModel(),
          overrides: const <Override>[],
        ),
        "a Hermes Desktop Gateway's agent in an Open WebUI chat": (
          chat: chat('chat-o3'),
          model: hermesSyntheticModel(),
          overrides: const <Override>[],
        ),
        "a Hermes Desktop Gateway's agent in a temporary chat": (
          chat: chat('local:t3'),
          model: hermesSyntheticModel(),
          overrides: <Override>[
            temporaryChatEnabledProvider.overrideWith(_TemporaryOn.new),
          ],
        ),
      };

  for (final MapEntry(key: name, value: route) in routes.entries) {
    test('$name: a message typed during an answer is queued, and sent '
        'once the answer ends', () async {
      final q = _Queue.start(
        route.chat,
        model: route.model,
        reviewer: name == 'reviewer mode',
        desktop: name.contains('Desktop Gateway'),
        overrides: route.overrides,
      );

      check(q.read(chatDraftQueueOfferProvider)).isTrue();
      final facts = q.read(composerBusyFactsProvider);
      check(facts.hermes).equals(ComposerBusyHermes.none);
      final box = composerBusyActions(facts, typed: true);
      check((box.queue, box.steer)).equals((true, false));
      check(box.returnKey).equals(ComposerBusyReturn.queue);
      check(q.read(composerRedirectOfferedProvider)).isFalse();
      check(q.queue.enqueue('And the shelves?')).isNotNull();
      check(q.sent).isEmpty();

      q.finishAnswer();
      await q.sentOnce;
      check(q.sent).deepEquals(['And the shelves?']);
      check(q.active).isNull();
    });
  }

  test('context its model cannot use is refused at Queue and stays in the '
      'composer, as at Send', () {
    const note = ChatContextAttachment(
      id: 'note-1',
      type: ChatContextAttachmentType.note,
      displayName: 'Glaze notes',
    );
    final libreChat = _Queue.start(routes['LibreChat']!.chat);
    libreChat.read(contextAttachmentsProvider.notifier).add(note);
    check(() => libreChat.queue.enqueue('And the glaze?'))
        .throws<ChatContextNotTakenException>();
    check(libreChat.read(contextAttachmentsProvider)).deepEquals([note]);
    check(libreChat.read(chatDraftQueueProvider)).isEmpty();

    final openWebUi = _Queue.start(chat('chat-o1'));
    openWebUi.read(contextAttachmentsProvider.notifier).add(note);
    check(openWebUi.queue.enqueue('And the glaze?')).isNotNull();
    check(openWebUi.active!.drafts.single.contextAttachments)
        .deepEquals([note]);
  });

  test("a Hermes Desktop Gateway's own chat keeps its own queue", () {
    final q = _Queue.start(
      routes["Hermes's API server"]!.chat,
      model: hermesSyntheticModel(),
      desktop: true,
    );
    check(q.read(chatDraftQueueOfferProvider)).isFalse();
    check(q.queue.enqueue('Steer me')).isNull();
  });

  group('commit', () {
    test(
      'the drafts stay until the send commits them, and leave then',
      () async {
        final q = _Queue.start(routes['LibreChat']!.chat)
          ..commitOn = Completer();
        q.queue.enqueue('First');
        q.finishAnswer();
        await q.sendAsked;
        check(q.active!.drafts.single.text).equals('First');
        check(q.active!.isFrozen(q.active!.drafts.single.id)).isTrue();

        q.commitOn!.complete();
        await q.sentOnce;
        check(q.active).isNull();
      },
    );

    test('a send that returns without committing sent nothing: the drafts '
        'stay, refused, with the send\'s words', () async {
      final q = _Queue.start(routes["Hermes's API server"]!.chat)
        ..commits = false;
      q.queue.enqueue('Plan the route');
      q.finishAnswer();
      await q.refused;

      check(q.active!.drafts.single.text).equals('Plan the route');
      check(q.active!.admissionFailed).isTrue();
      check(q.active!.refusal).equals(kMessageNotSentMessage);
    });

    for (final (refusal, words, reason) in [
      (
        DirectChatInputException('Attach at most 4 pictures.'),
        'Attach at most 4 pictures.',
        null,
      ),
      (
        const ChatContextNotTakenException(),
        const ChatContextNotTakenException().message,
        ChatDraftRefusalReason.contextNotTaken,
      ),
      (
        const ChatBackendNotReadyException(
          ChatBackendNotReady.directChatOtherModel,
        ),
        kDirectChatOtherModelMessage,
        null,
      ),
    ]) {
      test('a refusal before the commit keeps the drafts, in its own words '
          '(${refusal.runtimeType})', () async {
        final q = _Queue.start(
          routes['a Direct connection, kept on the device']!.chat,
        )..refuseWith = refusal;
        q.queue.enqueue('Compare these');
        q.finishAnswer();
        await q.refused;

        check(q.active!.refusal).equals(words);
        check(q.active!.refusalReason).equals(reason);
        check(q.active!.backendRefusal).equals(
          refusal is ChatBackendNotReadyException ? refusal.reason : null,
        );
        check(q.sent).isEmpty();

        q.refuseWith = null;
        q.queue.retryAdmission();
        // Before the batch goes, which takes the queue with it.
        check(q.active!.backendRefusal).isNull();
        await q.sentOnce;
        check(q.sent).deepEquals(['Compare these']);
      });
    }

    for (final name in [
      'a temporary Open WebUI chat',
      'a temporary Direct chat',
    ]) {
      test('$name left while its batch waits to go takes its queue with '
          'it', () async {
        final route = routes[name]!;
        final q = _Queue.start(route.chat, overrides: route.overrides)
          ..admissionWait = Completer();
        q.queue.enqueue('Keep me');
        q.finishAnswer();
        await q.settled();

        q.leaveFor(chat('chat-9'));
        q.admissionWait!.complete();
        await pumpEventQueue();
        check(q.sent).isEmpty();
        check(q.read(chatDraftQueueProvider)).isEmpty();
      });
    }
  });

  group('after the answer', () {
    test('a failed answer holds the queue until Send', () async {
      final q = _Queue.start(routes['LibreChat']!.chat);
      q.queue.enqueue('Then the glaze');
      q.finishAnswer(failed: true);
      check(q.active!.held).isTrue();
      await q.settled();
      check(q.sent).isEmpty();

      q.queue.retryAdmission();
      await q.sentOnce;
      check(q.sent).deepEquals(['Then the glaze']);
    });

    test('a held queue offers no Send Now: with no answer running there is '
        'nothing to stop, and its own Send is the way', () async {
      final q = _Queue.start(routes['LibreChat']!.chat);
      final draft = q.queue.enqueue('Then the glaze')!;
      check(chatDraftSendNowOffered(q.active!, answering: true)).isTrue();
      q.finishAnswer(failed: true);

      check(
        chatDraftSendNowOffered(
          q.active!,
          answering: q.read(chatMainAnswerActiveProvider),
        ),
      ).isFalse();
      check(await q.queue.sendNow(draft.id))
          .equals(ChatDraftSendNowOutcome.unavailable);
      check(q.sent).isEmpty();
      check(q.stops).equals(0);
    });

    test('a refused batch offers no Send Now: Try Again is the way', () async {
      final q = _Queue.start(
        routes['a Direct connection, kept on the device']!.chat,
      )..refuseWith = DirectChatInputException('Attach at most 4 pictures.');
      q.queue.enqueue('Compare these');
      q.finishAnswer();
      await q.refused;

      check(chatDraftSendNowOffered(q.active!, answering: false)).isFalse();
    });

    for (final failure in ['a refused Stop', 'a failed wait']) {
      test('$failure after a refused batch says nothing of that batch\'s '
          'reason', () async {
        final q = _Queue.start(
          routes['a Direct connection, kept on the device']!.chat,
        )..refuseWith = const ChatContextNotTakenException();
        final first = q.queue.enqueue('Compare these')!;
        final second = q.queue.enqueue('And these')!;
        q.finishAnswer();
        await q.refused;
        check(q.active!.refusalReason)
            .equals(ChatDraftRefusalReason.contextNotTaken);

        q.refuseWith = null;
        if (failure == 'a refused Stop') {
          q
            ..startAnswer()
            ..stopAccepts = false;
          check(q.read(chatMainAnswerActiveProvider)).isTrue();
          check(q.queue.removeDraft(second.id)).isTrue();
          check(await q.queue.sendNow(first.id))
              .equals(ChatDraftSendNowOutcome.stopFailed);
        } else {
          q.admissionFails = true;
          check(q.queue.removeDraft(second.id)).isTrue();
          await q.queueWhere((queue) => queue?.admissionFailed ?? false);
        }
        check(q.active!.admissionFailed).isTrue();
        check(q.active!.refusal).isNull();
        check(q.active!.refusalReason).isNull();
      });
    }

    test('a later answer that ends well lets a held queue go', () async {
      final q = _Queue.start(routes['LibreChat']!.chat);
      q.queue.enqueue('Then the glaze');
      q.finishAnswer(failed: true);
      check(q.active!.held).isTrue();

      q.startAnswer();
      check(q.read(chatMainAnswerActiveProvider)).isTrue();
      q.finishAnswer();
      await q.sentOnce;
      check(q.sent).deepEquals(['Then the glaze']);
    });

    // The hold reads only the chat's last answer, whatever the backend;
    // Open WebUI's row guards against it being exempted again.
    for (final name in ['LibreChat', 'an Open WebUI chat']) {
      test('$name: an answer that failed while its chat was not on screen '
          'holds the queue when the chat comes back', () async {
        final ({Conversation chat, Model? model}) route =
            name == 'an Open WebUI chat'
            ? (chat: chat('chat-o1'), model: null)
            : (chat: routes[name]!.chat, model: routes[name]!.model);
        final q = _Queue.start(route.chat, model: route.model);
        q.queue.enqueue('Then the glaze');
        final away = q.read(chatMessagesProvider);

        q.leaveFor(chat('chat-idle'));
        await q.settled();
        q.comeBack(route.chat, away, failed: true);
        await q.settled();
        check(q.sent).isEmpty();
        check(q.active!.held).isTrue();

        q.queue.retryAdmission();
        await q.sentOnce;
        check(q.sent).deepEquals(['Then the glaze']);
      });
    }

    for (final heldBefore in [false, true]) {
      test('an answer that ended well while its chat was not on screen sends '
          'the queue when the chat comes back'
          '${heldBefore ? ', held by an earlier failure' : ''}', () async {
        final c = routes['LibreChat']!.chat;
        final q = _Queue.start(c);
        q.queue.enqueue('Then the glaze');
        if (heldBefore) {
          // Held, then the user sends again and leaves while it answers.
          q.finishAnswer(failed: true);
          check(q.active!.held).isTrue();
          q.startAnswer();
          check(q.read(chatMainAnswerActiveProvider)).isTrue();
        }
        final away = q.read(chatMessagesProvider);

        q.leaveFor(chat('chat-idle'));
        await q.settled();
        check(q.sent).isEmpty();
        q.comeBack(c, away, failed: false);
        await q.sentOnce;
        check(q.sent).deepEquals(['Then the glaze']);
      });
    }

    for (final answered in [false, true]) {
      test(
        answered
            ? 'a held queue whose only draft is removed, then put back after '
                  'another answer ended well, goes'
            : 'a held queue whose only draft is removed and put back stays '
                  'held',
        () async {
          final q = _Queue.start(routes['LibreChat']!.chat);
          q.queue.enqueue('Then the glaze');
          q.finishAnswer(failed: true);
          final from = q.active!;
          check(q.queue.removeDraft(from.drafts.single.id)).isTrue();
          check(q.active).isNull();
          if (answered) {
            q.startAnswer();
            check(q.read(chatMainAnswerActiveProvider)).isTrue();
            q.finishAnswer();
            check(q.read(chatMainAnswerActiveProvider)).isFalse();
          }

          final sending = answered ? q.sentOnce : null;
          check(q.queue.restoreDraft(from, from.drafts.single, 0)).isTrue();
          await q.settled();
          if (!answered) {
            check(q.sent).isEmpty();
            check(q.active!.held).isTrue();
            return;
          }
          check(q.active?.held ?? false).isFalse();
          await sending;
          check(q.sent).deepEquals(['Then the glaze']);
        },
      );
    }

    for (final away in [false, true]) {
      test(
        'an answer that fails while a batch waits to go holds the batch'
        '${away ? ', when it fails while its chat is not on screen' : ''}',
        () async {
          final c = routes['LibreChat']!.chat;
          final q = _Queue.start(c)..admissionWait = Completer();
          q.queue.enqueue('Then the glaze');
          q.finishAnswer();
          await q.settled();
          q.startAnswer();
          check(q.read(chatMainAnswerActiveProvider)).isTrue();
          if (away) {
            final left = q.read(chatMessagesProvider);
            q.leaveFor(chat('chat-idle'));
            await q.settled();
            q.comeBack(c, left, failed: true);
            await q.settled();
          } else {
            q.finishAnswer(failed: true);
          }
          q.admissionWait!.complete();
          await pumpEventQueue();
          check(q.sent).isEmpty();
          check(q.active!.held).isTrue();

          q.queue.retryAdmission();
          await q.sentOnce;
          check(q.sent).deepEquals(['Then the glaze']);
        },
      );
    }

    test('a LibreChat reply still running after its text has ended holds '
        'the batch until its run ends', () async {
      final c = routes['LibreChat']!.chat;
      final q = _Queue.start(c);
      q.generations.add(c.id);
      q.queue.enqueue('And the lid?');
      q.finishAnswer();
      check(q.read(chatMainAnswerActiveProvider)).isTrue();
      await q.settled();
      check(q.sent).isEmpty();

      q.generations.remove(c.id);
      await q.sentOnce;
      check(q.sent).deepEquals(['And the lid?']);
    });
  });

  group('owner', () {
    test('another LibreChat account neither sees nor sends the queue, '
        'which comes back with its own and goes once it is asked for', () async {
      final q = _Queue.start(routes['LibreChat']!.chat);
      q.queue.enqueue('Mine');
      q.libreChatAccount.use(_account('lc-other'));
      check(q.active).isNull();
      q.finishAnswer();
      await q.settled();
      check(q.sent).isEmpty();

      q.libreChatAccount.use(_account('lc-acct'));
      await pumpEventQueue();
      check(q.sent).isEmpty();
      check(q.active!)
        ..has((queue) => queue.drafts.single.text, 'text').equals('Mine')
        ..has((queue) => queue.admissionFailed, 'waits').isTrue();
      q.queue.retryAdmission();
      await q.sentOnce;
      check(q.sent).deepEquals(['Mine']);
    });

    test('what waits for LibreChat does not come back with its account after a '
        'sign-out of everything', () async {
      final q = _Queue.start(routes['LibreChat']!.chat);
      q.queue.enqueue('Mine');
      forgetWaitingMessages(q.container);
      q.libreChatAccount.use(null);
      await q.settled();
      q.libreChatAccount.use(_account('lc-acct'));
      await q.settled();
      check(q.active).isNull();
      check(q.sent).isEmpty();
    });

    for (final name in ['a Direct model in an Open WebUI chat', 'LibreChat']) {
      test('$name: what waits as the account is left does not follow the '
          'answer stopped for that, until it is asked for', () async {
        final q = _Queue.start(routes[name]!.chat, model: routes[name]!.model);
        q.queue
          ..enqueue('Mine')
          ..leaveAccount();
        q.finishAnswer();
        await q.settled();
        check(q.sent).isEmpty();
        check(q.active!.admissionFailed).isTrue();

        q.queue.retryAdmission();
        await q.sentOnce;
        check(q.sent).deepEquals(['Mine']);
      });
    }

    // Each of them is in the chat, and out of the queue, at once.
    for (final (name, stays) in [
      ('LibreChat', false),
      ('a temporary Open WebUI chat', false),
      ('a Direct connection, kept on the device', true),
      ("Hermes's API server", true),
    ]) {
      test('$name: a batch on its way to its server as the account is left '
          '${stays ? 'goes there' : 'does not go there'}', () async {
        final route = routes[name]!;
        final q = _Queue.start(
          route.chat,
          model: route.model,
          overrides: route.overrides,
        )..commitOn = Completer();
        q.queue.enqueue('Mine');
        q.finishAnswer();
        await q.sendAsked;
        q.queue.leaveAccount();
        q.commitOn!.complete();
        await q.settled();
        if (stays) {
          check(q.sent).deepEquals(['Mine']);
          return;
        }
        check(q.sent).isEmpty();
        check(q.active!.drafts.single.text).equals('Mine');
        check(q.active!.admissionFailed).isTrue();
      });
    }

    test('what a failed answer held says that it was not sent once its account '
        'is left', () async {
      final q = _Queue.start(routes['LibreChat']!.chat);
      q.queue.enqueue('Mine');
      q.finishAnswer(failed: true);
      await q.settled();
      check(q.active!.held).isTrue();
      q.queue.leaveAccount();
      await q.settled();
      check(q.active!.admissionFailed).isTrue();
      q.queue.retryAdmission();
      await q.sentOnce;
      check(q.sent).deepEquals(['Mine']);
    });

    for (final (name, kept) in [
      ('LibreChat', true),
      ('reviewer mode', true),
      ('a Direct connection, kept on the device', false),
      ("Hermes's API server", false),
      ('a temporary Open WebUI chat', false),
    ]) {
      test('$name: what waits as the account is left '
          '${kept ? 'goes to its draft' : 'has no draft to go to'}', () async {
        final route = routes[name]!;
        final q = _Queue.start(
          route.chat,
          model: route.model,
          reviewer: name == 'reviewer mode',
          overrides: route.overrides,
        );
        q.queue
          ..enqueue('One')
          ..enqueue('Two');
        check(q.read(waitingMessagesProvider)())
            .equals((kept: kept, lost: name == 'a temporary Open WebUI chat'));
        final stored = <String>[];
        var stores = false;
        Future<bool> keep(ChatDraftQueue queue, List<FileUploadState> _) async {
          stored.addAll([for (final draft in queue.drafts) draft.text]);
          // Queued while the others are stored: it is not lost with them.
          if (stores) q.queue.enqueue('Three');
          return stores;
        }

        await q.queue.keepAll(keep);
        check(q.active!.drafts).length.equals(2);
        stores = true;
        stored.clear();
        await q.queue.keepAll(keep);
        check(stored).deepEquals(kept ? ['One', 'Two'] : []);
        check([for (final draft in q.active!.drafts) draft.text])
            .deepEquals(kept ? ['Three'] : ['One', 'Two']);
        q.finishAnswer();
        await q.settled();
        check(q.sent).isEmpty();
      });
    }

    for (final onItsWay in [false, true]) {
      test('what waits in another person\'s chat is there until another account '
          'is in${onItsWay ? ', and goes though it was on its way then' : ''}',
          () async {
        final q = _Queue.start(
          routes['a temporary Open WebUI chat']!.chat.copyWith(
            id: 'chat-of-wren',
            userId: 'wren',
          ),
          owui: true,
        );
        q.queue.enqueue('Mine');
        check(q.read(waitingMessagesProvider)())
            .equals((kept: false, lost: true));
        final wait = Completer<void>();
        if (onItsWay) {
          q.admissionWait = wait;
          q.finishAnswer();
          await pumpEventQueue();
          check(q.active!.phase).equals(ChatDraftQueuePhase.admitting);
        } else {
          await q.queue.keepAll(
            (_, _) async => throw StateError('No draft here'),
          );
          q.finishAnswer();
          await pumpEventQueue();
          // The change was given up, or is still under way.
          check(q.active!.drafts).length.equals(1);
          check(q.sent).isEmpty();
          q.user.use(null);
          await pumpEventQueue();
          check(q.read(chatDraftQueueProvider)).length.equals(1);
        }
        q.user.use(_user('ida'));
        await pumpEventQueue();
        if (onItsWay) wait.completeError(StateError('Synthetic'));
        await pumpEventQueue();
        check(q.read(chatDraftQueueProvider)).isEmpty();
        check(q.sent).isEmpty();
      });
    }

    for (final (what, sent) in [
      ('that still waits for the server goes to its draft', false),
      ('on its way to the server is taken back, and goes to its draft', false),
      ('that is being stored goes out, and to no draft', true),
    ]) {
      test('LibreChat: a batch $what as the account is left', () async {
        final q = _Queue.start(routes['LibreChat']!.chat);
        final hold = Completer<void>();
        if (what.startsWith('that still')) {
          q.admissionWait = hold;
        } else if (sent) {
          q.storedOn = hold;
        } else {
          q.commitOn = hold;
        }
        q.queue.enqueue('Mine');
        final asked = q.admissionWait == null ? q.sendAsked : null;
        q.finishAnswer();
        await (asked ?? pumpEventQueue());
        await pumpEventQueue();
        check(q.active!.phase).equals(ChatDraftQueuePhase.admitting);
        final stored = <String>[];

        final kept = q.queue.keepAll((queue, _) async {
          stored.addAll([for (final draft in queue.drafts) draft.text]);
          return true;
        });
        // One that goes to its draft is waited for by nobody.
        if (!sent) await kept;
        hold.complete();
        await kept;
        await q.settled();
        check(stored).deepEquals(sent ? [] : ['Mine']);
        check(q.sent).deepEquals(sent ? ['Mine'] : []);
        check(q.active).isNull();
      });
    }

    for (final (what, onItsWay) in [
      ('waits for its answer', false),
      ('was taken back on its way, before the draft failed', true),
      ('was taken back on its way, and hears of it later', true),
    ]) {
      test('an account that stays, as a draft could not be stored: what $what '
          'goes on by itself', () async {
        final q = _Queue.start(routes['LibreChat']!.chat);
        final early = what.endsWith('failed');
        if (onItsWay) q.takenOn = Completer();
        q.queue.enqueue('Mine');
        if (onItsWay) {
          q.finishAnswer();
          await pumpEventQueue();
          check(q.active!.phase).equals(ChatDraftQueuePhase.admitting);
        }
        await check(
          q.queue.keepAll((_, _) async {
            if (early) {
              q.takenOn!.complete();
              await pumpEventQueue();
              check(q.active!.admissionFailed).isTrue();
            }
            throw StateError('Synthetic disk failure');
          }),
        ).throws<StateError>();
        if (onItsWay) {
          if (!early) q.takenOn!.complete();
        } else {
          check(q.active!.admissionFailed).isFalse();
          q.finishAnswer();
        }
        await pumpEventQueue();
        check(q.sent).deepEquals(['Mine']);
        check(q.active).isNull();
      });
    }

    test('a draft that could not be stored lets nothing go that waited for '
        'Send before', () async {
      final q = _Queue.start(routes['LibreChat']!.chat);
      q.queue
        ..enqueue('Mine')
        ..leaveAccount();
      await q.settled();
      await check(
        q.queue.keepAll((_, _) async => throw StateError('Synthetic')),
      ).throws<StateError>();
      q.finishAnswer();
      await pumpEventQueue();
      check(q.sent).isEmpty();
      check(q.active!.admissionFailed).isTrue();
    });

    test('a refused batch waits for Send, and says why, when a draft could not '
        'be stored', () async {
      final q = _Queue.start(routes['LibreChat']!.chat)
        ..refuseWith = StateError('Synthetic refusal');
      q.queue.enqueue('Mine');
      final refused = q.refused;
      q.finishAnswer();
      await refused;
      final refusal = q.active!.refusal;
      check(refusal).isNotNull();
      q.refuseWith = null;
      await check(
        q.queue.keepAll((_, _) async => throw StateError('Synthetic')),
      ).throws<StateError>();
      await pumpEventQueue();
      check(q.active!.admissionFailed).isTrue();
      check(q.active!.refusal).equals(refusal);
      check(q.sent).isEmpty();
    });

    test('a message put back after its account was left waits to be asked for, '
        'also in a queue begun since', () async {
      final q = _Queue.start(routes['LibreChat']!.chat);
      final draft = q.queue.enqueue('Mine')!;
      q.queue.leaveAccount();
      final from = q.active!;
      q.queue.removeDraft(draft.id);
      q.queue.enqueue('Later');
      check(q.queue.restoreDraft(from, draft, 0)).isTrue();
      q.finishAnswer();
      await q.settled();
      check(q.sent).isEmpty();
      q.queue.retryAdmission();
      await q.sentOnce;
      check(q.sent).deepEquals(['Mine\n\nLater']);
    });

    test('a Direct chat has its queue under every account', () {
      final account = NotifierProvider<_Holder<Object>, Object>(
        () => _Holder(Object()),
      );
      final q = _Queue.start(
        routes['a Direct connection, kept on the device']!.chat,
        storage: (ref) {
          ref.watch(account);
          final database = AppDatabase(NativeDatabase.memory());
          ref.onDispose(database.close);
          return database;
        },
      );
      q.queue.enqueue('Mine');
      q.read(account.notifier).use(Object());
      check(q.active!.drafts.single.text).equals('Mine');
    });

    test('another Hermes connection neither sees nor sends the queue', () {
      final q = _Queue.start(
        routes["Hermes's API server"]!.chat,
        model: hermesSyntheticModel(),
      );
      q.queue.enqueue('Mine');
      q.hermesConnection.use('conn-2');
      check(q.active).isNull();
      check(q.queue.enqueue('Theirs')).isNotNull();
      check(q.read(chatDraftQueueProvider)).length.equals(2);
    });

    for (final (name, temporary) in [
      ('a temporary Open WebUI chat', true),
      ('a temporary Direct chat', true),
      ('a Direct connection, kept on the device', false),
    ]) {
      test(
        temporary
            ? '$name left goes with its queue; its id changing in place '
                  'keeps it'
            : '$name left keeps its queue',
        () {
          final route = routes[name]!;
          final q = _Queue.start(route.chat, overrides: route.overrides);
          q.queue.enqueue('Keep me');
          final id = route.chat.id;
          q.container
              .read(activeConversationProvider.notifier)
              .remapIdInPlace(fromId: id, toId: '$id-renewed');
          check(q.active!.drafts.single.text).equals('Keep me');

          q.container
              .read(activeConversationProvider.notifier)
              .set(chat('chat-9'));
          check(q.read(chatDraftQueueProvider)).length
              .equals(temporary ? 0 : 1);
        },
      );
    }

    test("a Direct chat's queue follows its new id when it is made", () {
      final q = _Queue.start(
        routes['a Direct connection, kept on the device']!.chat,
      );
      q.queue.enqueue('Next');
      q.container
          .read(activeConversationProvider.notifier)
          .remapIdInPlace(fromId: 'direct-local:d1', toId: 'direct-local:d2');
      check(q.active!.chatId).equals('direct-local:d2');
    });
  });

  for (final (name, chatOf, transport) in [
    ('a LibreChat reply', routes['LibreChat']!.chat, null),
    ('a Hermes reply in an Open WebUI chat', chat('chat-o1'), kHermesTransport),
  ]) {
    test(
      'Send Now stops $name as Stop does, whatever model is selected',
      () async {
        final q = _Queue.start(chatOf);
        if (transport != null) q.answerBy(transport);
        final draft = q.queue.enqueue('Now please')!;
        final outcome = await q.queue.sendNow(draft.id);
        check(outcome).equals(ChatDraftSendNowOutcome.admitted);
        check(q.stops).equals(1);
        check(q.sent).deepEquals(['Now please']);
      },
    );
  }

  for (final renamed in [false, true]) {
    test(
      'Send Now sends only its draft once a run that outlives its Stop '
      'ends, and the others once its answer has'
      '${renamed ? ', when a later frame renames the stopped answer' : ''}',
      () async {
        final c = routes['LibreChat']!.chat;
        final q = _Queue.start(c)..sendStartsAnswer = true;
        q.generations.add(c.id);
        final first = q.queue.enqueue('First')!;
        q.queue.enqueue('Second');

        final outcome = q.queue.sendNow(first.id);
        check(q.stops).equals(1);
        if (renamed) q.renameAnswer('server-a0');
        await pumpEventQueue();
        check(q.sent).isEmpty();

        q.generations.remove(c.id);
        check(await outcome).equals(ChatDraftSendNowOutcome.admitted);
        await q.settled();
        check(q.read(chatMainAnswerActiveProvider)).isTrue();
        check(q.sent).deepEquals(['First']);

        q.finishAnswer();
        await q.sentOnce;
        check(q.sent).deepEquals(['First', 'Second']);
      },
    );
  }

  for (final waitFails in [false, true]) {
    test('a Stop that goes through after a refused one no longer offers Send '
        'Now, whatever becomes of the batch '
        '(${waitFails ? 'its wait fails' : 'it is refused'})', () async {
      final q = _Queue.start(routes['LibreChat']!.chat)..stopAccepts = false;
      final draft = q.queue.enqueue('Now please')!;
      check(await q.queue.sendNow(draft.id))
          .equals(ChatDraftSendNowOutcome.stopFailed);
      check(q.active!.stopRefused).isTrue();

      q.stopAccepts = true;
      if (waitFails) {
        q.admissionFails = true;
      } else {
        q.refuseWith = DirectChatInputException('Attach at most 4 pictures.');
      }
      check(await q.queue.sendNow(draft.id))
          .equals(ChatDraftSendNowOutcome.admissionFailed);
      check(q.active!.stopRefused).isFalse();
      check(chatDraftSendNowOffered(q.active!, answering: false)).isFalse();
    });
  }

  // Stop & Send stopped the answer, and only then was the file refused.
  test('Send Now of a file only on this device to a server\'s model leaves '
      'the answer running', () async {
    final q = _Queue.start(chat('chat-o1'), model: _directModel())
      ..answerBy(kDirectTransport);
    final directory = Directory.systemTemp.createTempSync('queue-routes-');
    addTearDown(() => directory.deleteSync(recursive: true));
    final file = File('${directory.path}/kiln.txt')..writeAsBytesSync([1]);
    q.read(attachedFilesProvider.notifier)
      ..addFiles([LocalAttachment(file: file, displayName: 'kiln.txt')])
      ..updateFileState(
        file.path,
        FileUploadState(
          file: file,
          fileName: 'kiln.txt',
          fileSize: 1,
          progress: 1,
          status: FileUploadStatus.completed,
          fileId: 'direct-local:kiln',
        ),
      );
    final draft = q.queue.enqueue('With kiln.txt')!;
    q
        .read(selectedModelProvider.notifier)
        .set(const Model(id: 'model-1', name: 'Model 1'));

    check(await q.queue.sendNow(draft.id))
        .equals(ChatDraftSendNowOutcome.admissionFailed);

    check(q.stops).equals(0);
    check(q.read(chatMessagesProvider).last.isStreaming).isTrue();
    check(q.active!.fileRefusal).equals(
      const FileRefusal(
        FileRefusalReason.attachedForAnotherModel,
        name: 'kiln.txt',
      ),
    );
    check(q.active!.drafts.single.id).equals(draft.id);
  });
}

/// A model of a Direct connection, minted as the app mints one.
Model _directModel() => DirectModelRegistry().replaceProfileModels(
  DirectConnectionProfile(
    id: 'profile-one',
    name: 'Local provider',
    adapterKey: kOllamaAdapterKey,
    baseUrl: 'http://localhost:11434',
  ),
  [DirectRemoteModel(id: 'model-one')],
).single;

LibreChatAccount _account(String id) => LibreChatAccount(
  id: id,
  server: const LibreChatServer(baseUrl: 'https://librechat.example.test'),
  userId: 'user-$id',
);

/// One chat on screen with an answer running, and a queue whose send is
/// the test's.
User _user(String id) =>
    User(id: id, username: id, email: '$id@example.com', role: 'user');

final class _Queue {
  _Queue._(this.container);

  final ProviderContainer container;
  final List<String> sent = [];
  int stops = 0;

  /// The send commits once this completes (at once when null).
  Completer<void>? commitOn;

  /// The send, in its chat by now, can be taken back until this completes.
  Completer<void>? takenOn;

  /// The send is being stored, and can't be taken back, until this completes.
  Completer<void>? storedOn;

  /// Whether the send commits at all.
  bool commits = true;

  /// The send refuses with this before committing.
  Object? refuseWith;

  /// What a batch waits for before it is admitted (nothing when null).
  Completer<void>? admissionWait;

  /// Whether that wait fails.
  bool admissionFails = false;

  /// Whether the send starts the batch's answer before it commits.
  bool sendStartsAnswer = false;

  /// Whether a Stop is accepted.
  bool stopAccepts = true;

  final _asked = StreamController<void>.broadcast(sync: true);
  final _done = StreamController<void>.broadcast(sync: true);

  late final _Holder<LibreChatAccount?> libreChatAccount;
  late final _Holder<String?> hermesConnection;
  late final _Holder<User?> user;

  static _Queue start(
    Conversation chat, {
    Model? model,
    bool reviewer = false,
    bool desktop = false,
    AppDatabase? Function(Ref ref)? storage,
    List<Override> overrides = const <Override>[],

    /// Ada is signed in to an Open WebUI server, which has the chats.
    bool owui = false,
  }) {
    late _Queue q;
    final user = NotifierProvider<_Holder<User?>, User?>(
      () => _Holder(owui ? _user('ada') : null),
    );
    final libreChat =
        NotifierProvider<_Holder<LibreChatAccount?>, LibreChatAccount?>(
          () => _Holder(_account('lc-acct')),
        );
    final hermes = NotifierProvider<_Holder<String?>, String?>(
      () => _Holder('conn-1'),
    );
    final container = ProviderContainer(
      overrides: [
        appDatabaseProvider.overrideWith(storage ?? (_) => null),
        apiServiceProvider.overrideWithValue(
          owui
              ? ApiService(
                  serverConfig: const ServerConfig(
                    id: 'heron',
                    name: 'Heron',
                    url: 'https://heron.example.test',
                  ),
                  workerManager: WorkerManager(),
                )
              : null,
        ),
        if (owui) currentUserProvider2.overrideWith((ref) => ref.watch(user)),
        openWebUiAuthSessionEpochProvider.overrideWith((ref) {
          ref.watch(user);
          return Object();
        }),
        reviewerModeProvider.overrideWithValue(reviewer),
        primaryAccountKindProvider.overrideWithValue(
          owui ? PrimaryAccountKind.openWebUi : PrimaryAccountKind.libreChat,
        ),
        activeLibreChatAccountProvider.overrideWith(
          (ref) => ref.watch(libreChat),
        ),
        hermesActiveConnectionIdProvider.overrideWith(
          (ref) => ref.watch(hermes),
        ),
        hermesConfigProvider.overrideWith(
          desktop ? _DesktopConfig.new : _ApiConfig.new,
        ),
        libreChatActiveGenerationsProvider.overrideWith(_Generations.new),
        activeConversationProvider.overrideWith(() => _SeededActive(chat)),
        chatMessagesProvider.overrideWith(_Messages.new),
        selectedModelProvider.overrideWith(
          () => _Picked(model ?? const Model(id: 'model-1', name: 'Model 1')),
        ),
        syncEngineProvider.overrideWith(_Engine.new),
        chatDraftQueueAdmissionWaitProvider.overrideWithValue(
          () => q.admissionFails
              ? Future<void>.error(StateError('The chat is busy.'))
              : q.admissionWait?.future,
        ),
        stopGenerationSettledProvider.overrideWithValue(() async {
          q.stops++;
          q.finishAnswer();
          return q.stopAccepts;
        }),
        chatDraftQueueSendProvider.overrideWithValue((
          ref,
          text,
          fileIds, {
          required attachmentStates,
          toolIds,
          contextAttachments,
          onAssistantPlaceholderCreated,
          onCommitted,
          agreed,
          askedBy,
          kept,
        }) async {
          q._asked.add(null);
          try {
            final refusal = q.refuseWith;
            if (refusal != null) throw refusal;
            if (!q.commits) return;
            await q.commitOn?.future;
            final handle = chatSendPlaceholderHandleForTest(
              ref: ref,
              assistantMessageId: 'batch-answer',
              owner: ref.read(activeConversationProvider),
            );
            onAssistantPlaceholderCreated?.call(handle);
            if (q.takenOn case final taken?) {
              await taken.future;
              if (handle.withdrawn) throw ChatSendNotSent('Synthetic');
            }
            if (q.storedOn case final stored?) {
              handle.accepted = true;
              await stored.future;
            }
            q.sent.add(text);
            if (q.sendStartsAnswer) q.startAnswer();
            onCommitted?.call();
          } finally {
            q._done.add(null);
          }
        }),
        ...overrides,
      ],
    );
    addTearDown(container.dispose);
    q = _Queue._(container)
      ..user = container.read(user.notifier)
      ..libreChatAccount = container.read(libreChat.notifier)
      ..hermesConnection = container.read(hermes.notifier);
    container.listen(chatDraftQueueProvider, (_, _) {});
    q.startAnswer();
    return q;
  }

  T read<T>(ProviderListenable<T> provider) => container.read(provider);

  ChatDraftQueueController get queue =>
      container.read(chatDraftQueueProvider.notifier);

  ChatDraftQueue? get active => container.read(activeChatDraftQueueProvider);

  _Generations get generations =>
      container.read(libreChatActiveGenerationsProvider.notifier)
          as _Generations;

  /// Completes when the queue asks its send for a batch.
  Future<void> get sendAsked => _asked.stream.first;

  /// Completes once a send is done, and the queue has taken its outcome.
  Future<void> get sentOnce async {
    await _done.stream.first;
    await settled();
  }

  /// Completes once a batch the queue asked for has been refused.
  Future<void> get refused => sentOnce;

  /// Completes once the open chat's queue is one [test] accepts.
  Future<void> queueWhere(bool Function(ChatDraftQueue? queue) test) {
    final reached = Completer<void>();
    final subscription = container.listen(activeChatDraftQueueProvider, (
      _,
      queue,
    ) {
      if (test(queue) && !reached.isCompleted) reached.complete();
    }, fireImmediately: true);
    return reached.future.whenComplete(subscription.close);
  }

  /// The queue's own scheduling (a microtask, then its claim) has run.
  Future<void> settled() =>
      Future<void>.microtask(() {}).then((_) => Future<void>.microtask(() {}));

  void startAnswer() {
    final notifier = container.read(chatMessagesProvider.notifier);
    notifier.setMessages([
      ...container.read(chatMessagesProvider),
      ChatMessage(
        id: 'u${container.read(chatMessagesProvider).length}',
        role: 'user',
        content: 'How hot for bisque?',
        timestamp: DateTime.utc(2026, 12, 11),
      ),
      ChatMessage(
        id: 'a${container.read(chatMessagesProvider).length}',
        role: 'assistant',
        content: 'About',
        timestamp: DateTime.utc(2026, 12, 11),
        isStreaming: true,
      ),
    ]);
  }

  /// The chat's last answer takes the id [id], as a later frame of its run
  /// names it.
  void renameAnswer(String id) {
    final messages = container.read(chatMessagesProvider);
    container.read(chatMessagesProvider.notifier).setMessages([
      ...messages.take(messages.length - 1),
      messages.last.copyWith(id: id),
    ]);
  }

  /// The running answer is [transport]'s.
  void answerBy(String transport) {
    final messages = container.read(chatMessagesProvider);
    container.read(chatMessagesProvider.notifier).setMessages([
      ...messages.take(messages.length - 1),
      messages.last.copyWith(metadata: {'transport': transport}),
    ]);
  }

  /// Opens [other], an idle chat, while this chat's answer still runs.
  void leaveFor(Conversation other) {
    container.read(activeConversationProvider.notifier).set(other);
    container.read(chatMessagesProvider.notifier).setMessages([
      ChatMessage(
        id: 'other-a',
        role: 'assistant',
        content: 'Done.',
        timestamp: DateTime.utc(2026, 12, 11),
      ),
    ]);
  }

  /// Opens [chat] again, its transcript [left] as it was left, its answer
  /// ended meanwhile (as it was stored where the chat is read from).
  void comeBack(
    Conversation chat,
    List<ChatMessage> left, {
    required bool failed,
  }) {
    container.read(activeConversationProvider.notifier).set(chat);
    container.read(chatMessagesProvider.notifier).setMessages([
      ...left.take(left.length - 1),
      left.last.copyWith(
        isStreaming: false,
        error: failed
            ? const ChatMessageError(content: 'The provider refused.')
            : null,
      ),
    ]);
  }

  void finishAnswer({bool failed = false}) {
    final messages = container.read(chatMessagesProvider);
    container.read(chatMessagesProvider.notifier).setMessages([
      ...messages.take(messages.length - 1),
      messages.last.copyWith(
        isStreaming: false,
        error: failed
            ? const ChatMessageError(content: 'The provider refused.')
            : null,
      ),
    ]);
  }
}

class _SeededActive extends ActiveConversationNotifier {
  _SeededActive(this.initial);

  final Conversation? initial;

  @override
  Conversation? build() => initial;
}

class _Messages extends ChatMessagesNotifier {
  @override
  List<ChatMessage> build() => const [];

  @override
  void setMessages(List<ChatMessage> messages) {
    state = List<ChatMessage>.from(messages);
  }
}

class _Picked extends SelectedModel {
  _Picked(this.initial);

  final Model initial;

  @override
  Model? build() => initial;
}

class _Holder<T> extends Notifier<T> {
  _Holder(this.initial);

  final T initial;

  @override
  T build() => initial;

  void use(T value) => state = value;
}

class _TemporaryOn extends TemporaryChatEnabled {
  @override
  bool build() => true;
}

class _Generations extends LibreChatActiveGenerations {
  @override
  Set<String> build() => const <String>{};
}

class _ApiConfig extends HermesConfigController {
  @override
  HermesConfig build() =>
      const HermesConfig(enabled: true, baseUrl: 'https://hermes.example.test');
}

class _DesktopConfig extends HermesConfigController {
  @override
  HermesConfig build() => const HermesConfig(
    enabled: true,
    baseUrl: 'https://hermes.example.test',
    mode: HermesBackendMode.desktopGateway,
  );
}

class _Engine extends SyncEngine {
  final remaps = StreamController<RemapEvent>.broadcast(sync: true);

  @override
  SyncStatus build() => const SyncStatus();

  @override
  Stream<RemapEvent> get remapEvents => remaps.stream;
}
