import 'dart:async';
import 'dart:convert';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/read_aloud/finished_answer_reading.dart';
import 'package:conduit_core/features/chat/read_aloud/read_finished_answers.dart';
import 'package:conduit_core/features/chat/read_aloud/text_to_speech_controller.dart';
import 'package:conduit_core/features/chat/server_speech/own_speech.dart'
    show AnswerOwner;
import 'package:conduit_core/features/chat/composer/composer_draft_context.dart'
    show hermesChatDrafts;
import 'package:conduit_core/features/chat/composer/sent_messages.dart';
import 'package:conduit_core/features/chat/services/chat_message_actions.dart';
import 'package:conduit_core/features/chat/services/historical_message_regeneration.dart'
    show regenerateHistoricalMessageById;
import 'package:conduit_core/features/chat/views/transcript_rows.dart'
    show assistantVersionPagerIndices;
import 'package:conduit_core/features/hermes/controllers/hermes_busy_turn_controller.dart';
import 'package:conduit_core/features/hermes/models/hermes_capabilities.dart';
import 'package:conduit_core/features/hermes/models/hermes_chat_input.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/features/hermes/models/hermes_run_event.dart';
import 'package:conduit_core/features/hermes/providers/hermes_gone_drafts.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_api_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_backend_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_copied_history_store.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_transport.dart';
import 'package:conduit_core/features/hermes/services/hermes_local_document_trust_store.dart';
import 'package:conduit_core/features/hermes/services/hermes_message_mapper.dart'
    show hermesMessagesToChatMessages, keepShownHermesMessageIds;
import 'package:conduit_core/features/hermes/services/hermes_run_transport.dart'
    show kHermesResponsesMode;
import 'package:conduit_core/features/hermes/services/hermes_session_open.dart';
import 'package:conduit_core/features/hermes/services/hermes_session_provenance.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/app_lifecycle.dart' show AppLifecyclePhase;
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/host_ports.dart' show appLifecycleProvider;
import 'package:conduit_core/testing/fake_app_lifecycle.dart';
import 'package:conduit_core/testing/still_time.dart';
import 'package:dio/dio.dart'
    show CancelToken, DioException, RequestOptions, Response;
import 'package:drift/native.dart';
import 'package:fake_async/fake_async.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import 'support/edit_gateway.dart';

part 'hermes_asked_again_chat.dart';
part 'hermes_message_behind_cut_cases.dart';

void main() {
  _messagesBehindACut();

  setUp(() => PreferencesStore.debugOverride(InMemoryKeyValueStore()));
  tearDown(PreferencesStore.debugReset);

  for (final authority in [false, true]) {
    group('a question edited while it is answered, over '
        '${authority ? 'a session authority' : 'the legacy wire'},', () {
      const edited = ['Snacks?', 'Rolls.', 'Ice?', '…'];
      const before = ['Snacks?', 'Rolls.', 'Cake?', 'Half a cake'];

      test('goes once Hermes ended that answer, and stands above the new one '
          'alone', () async {
        final chat = await _Chat.answering(authority: authority);
        final hermes = chat.hermes;
        final seen = <String>{};
        chat.app.listen(
          chatMessagesProvider,
          (_, _) => seen.addAll(chat.page().take(2)),
        );
        final sent = chat.edit('Ice?');
        await pumpEventQueue();
        check(chat.page()).deepEquals(edited);
        check(hermes.wasStopped).isTrue();
        // What it still says goes nowhere.
        hermes.says(' and more');
        await pumpEventQueue();
        check(chat.page()).deepEquals(edited);
        check(hermes.gateway.calls('prompt.submit')).length.equals(1);
        check(chat.taken).equals(0);

        hermes.unwinds();
        await pumpEventQueue();
        check(hermes.rows).deepEquals(['Snacks?', 'Rolls.', 'Ice?']);
        check(chat.taken).equals(1);
        check(chat.page()).deepEquals(edited);

        hermes
          ..says('Cold ice')
          ..ends();
        await pumpEventQueue();
        check(await sent).isTrue();
        check(chat.page()).deepEquals([...edited.take(3), 'Cold ice']);
        // The answer above was never written into.
        check(seen).deepEquals({'Snacks?', 'Rolls.'});
      });

      test('comes back where Hermes takes no cut then', () async {
        final chat = await _Chat.answering(authority: authority);
        final sent = chat.edit('Ice?');
        final refused = check(sent).throws<HermesTurnRefused>(
          (it) => it.has((it) => it.error, 'error').isNotNull(),
        );
        await pumpEventQueue();
        chat.hermes
          ..refusesCuts = true
          ..unwinds();
        await refused;
        check(chat.page()).deepEquals(before);
        check(chat.taken).equals(0);
        check(chat.hermes.rows).deepEquals([...before.take(3), 'Half a cake']);
      });

      test('comes back where Hermes does not end that answer', () {
        fakeAsync((time) {
          late _Chat chat;
          _Chat.answering(authority: authority).then((it) => chat = it);
          time.flushMicrotasks();
          time.elapse(const Duration(seconds: 1));
          Object? refused;
          chat
              .edit('Ice?')
              .then<void>((_) {}, onError: (Object e) => refused = e);
          time.elapse(const Duration(seconds: 9));
          check(chat.page()).deepEquals(edited);
          check(refused).isNull();
          time.elapse(const Duration(seconds: 2));
          check(refused).isA<HermesTurnRefused>();
          check(chat.page()).deepEquals(before);
          check(chat.taken).equals(0);
          check(chat.hermes.gateway.calls('prompt.submit')).length.equals(1);

          // Its words are kept until it is saved once more, or given up.
          SentMessage? kept() => chat.app.read(sentMessagesProvider).of('u2');
          check(kept()).isNotNull();
          giveUpRefusedEdit(chat.app, 'u2');
          check(kept()).isNull();
        });
      });

      for (final leaves in [false, true]) {
        test('is over where ${leaves ? 'the chat is left' : 'Stop is pressed'}, '
            'though Hermes does not end that answer', () {
          fakeAsync((time) {
            late _Chat chat;
            _Chat.answering(authority: authority).then((it) => chat = it);
            time.elapse(const Duration(seconds: 1));
            Object? refused;
            var over = false;
            chat
                .edit('Ice?')
                .then<void>((_) {}, onError: (Object e) => refused = e)
                .whenComplete(() => over = true);
            time.elapse(const Duration(seconds: 1));
            if (leaves) {
              chat.app.read(activeConversationProvider.notifier).set(null);
            } else {
              chat.app.read(stopGenerationSettledProvider)().ignore();
            }
            time.elapse(const Duration(seconds: 12));
            check(over).isTrue();
            if (leaves) {
              check(refused).isNull();
            } else {
              check(refused).isA<HermesTurnStopped>();
              check(chat.page()).deepEquals(before);
            }
          });
        });

        test('is not sent where ${leaves ? 'the chat is left' : 'Stop is pressed'} '
            'before that', () async {
          final chat = await _Chat.answering(authority: authority);
          final sent = chat.edit('Ice?');
          final ended = leaves
              ? sent
              : check(sent).throws<HermesTurnStopped>();
          await pumpEventQueue();
          if (leaves) {
            chat.app.read(activeConversationProvider.notifier).set(null);
          } else {
            await chat.app.read(stopGenerationSettledProvider)();
          }
          chat.hermes.unwinds();
          await ended;
          await pumpEventQueue();
          check(chat.hermes.gateway.calls('prompt.submit')).length.equals(1);
          check(chat.hermes.rows).deepEquals([...before.take(3), 'Half a cake']);
          if (!leaves) check(chat.page()).deepEquals(before);
        });
      }
    });
  }

  // The session is cut before the prompt goes out: the old rows are gone there.
  test('an edit that Hermes refuses after its cut stands in the chat, and goes '
      'out from there', () async {
    final chat = await _Chat.opened(authority: true);
    chat.hermes.refusesPrompts = true;
    check(await chat.edit('Ice?')).isTrue();
    check(chat.page()).deepEquals(['Snacks?', 'Rolls.', 'Ice?', '!']);
    check(chat.hermes.rows).deepEquals(['Snacks?', 'Rolls.']);
    check(chat.taken).equals(1);

    chat.hermes.refusesPrompts = false;
    final again = regenerateHistoricalMessageById(
      chat.app,
      chat.app.read(chatMessagesProvider).last.id,
    );
    await pumpEventQueue();
    chat.hermes
      ..says('Cold ice')
      ..ends();
    await again;
    check(chat.page()).deepEquals(['Snacks?', 'Rolls.', 'Ice?', 'Cold ice']);
    check(chat.hermes.rows)
        .deepEquals(['Snacks?', 'Rolls.', 'Ice?', 'Cold ice']);
  });

  for (final (what, stores, fails, stopsNext) in [
    ('it never stored are in the message box', false, true, false),
    (
      'it never stored, and whose retry is stopped before it is taken, are in the '
          'message box',
      false,
      true,
      true,
    ),
    ('it stored are not', true, true, false),
    ('it answered are not', true, false, false),
  ]) {
    test('the words of an edit that Hermes took and $what as its chat is opened '
        'again', () async {
      final chat = await _Chat.opened(authority: true);
      final (:scope, :store) = hermesChatDrafts(chat.app.read, 'pier');
      final sent = chat.edit('Ice?');
      await pumpEventQueue();
      chat.hermes.says('Cold');
      if (!stores) {
        chat.hermes.stored.transcript = chat.hermes.stored.transcript.take(2).toList();
      }
      if (fails) {
        chat.hermes.breaksOff();
      } else {
        chat.hermes.ends();
      }
      check(await sent).isTrue();
      check(chat.messages.last.error != null).equals(fails);
      if (stopsNext) {
        chat.hermes.gateway.holdSubmit = Completer<void>();
        final again = regenerateHistoricalMessageById(
          chat.app,
          chat.messages.last.id,
        );
        await pumpEventQueue();
        check(chat.hermes.gateway.methods.last).equals('prompt.submit');
        await chat.app.read(stopGenerationSettledProvider)();
        // It goes before Hermes takes the question.
        chat.hermes.gateway.leave(history: true);
        chat.hermes.stored.transcript = chat.hermes.stored.transcript.take(2).toList();
        await again;
        check(chat.messages.last.error).isNull();
      }

      chat.app.read(activeConversationProvider.notifier).set(null);
      await pumpEventQueue();
      await store.settleEdits(
        scope,
        'local:hermes_stored-1',
        questionsAt: (_) async => [
          for (final row in chat.hermes.stored.transcript)
            if (row['role'] == 'user')
              (row: row['id']! as int, text: row['content']! as String),
        ],
      );
      final draft = await store.read(scope, 'local:hermes_stored-1');
      stores
          ? check(draft).isNull()
          : check(draft).isNotNull().contains('Ice?');
    });
  }

  for (final stores in [true, false]) {
    test('an edit that is stopped after Hermes took it stands in its chat, and is '
        '${stores ? 'only there' : 'in the message box where Hermes did not store '
              'it'} as that is opened again', () async {
      final chat = await _Chat.opened(authority: true);
      final (:scope, :store) = hermesChatDrafts(chat.app.read, 'pier');
      final sent = chat.edit('Ice?');
      await pumpEventQueue();
      chat.hermes.says('Cold');
      await pumpEventQueue();
      final stopped = chat.app.read(stopGenerationSettledProvider)();
      await pumpEventQueue();
      check(chat.hermes.wasStopped).isTrue();
      chat.hermes.unwinds();
      if (!stores) {
        chat.hermes.stored.transcript = chat.hermes.stored.transcript.take(2).toList();
      }
      await stopped;
      check(await sent).isTrue();
      await pumpEventQueue();
      check(chat.page()).deepEquals(['Snacks?', 'Rolls.', 'Ice?', 'Cold']);
      const id = 'local:hermes_stored-1';
      check(await store.read(scope, id)).isNull();
      if (!stores) {
        // The open chat is read again, without the question.
        final open = chat.app.read(activeConversationProvider)!;
        chat.app
            .read(activeConversationProvider.notifier)
            .set(open.copyWith(messages: chat.messages.take(2).toList()));
        await pumpEventQueue();
        check(chat.page()).deepEquals(['Snacks?', 'Rolls.']);
      }

      chat.app.read(activeConversationProvider.notifier).set(null);
      await pumpEventQueue();
      // Before Hermes is asked, nobody knows.
      check(await store.read(scope, id)).isNull();
      check(await store.hasUnsettledEdits(scope, id)).isTrue();
      await store.settleEdits(
        scope,
        id,
        questionsAt: (_) async => [
          for (final row in chat.hermes.stored.transcript)
            if (row['role'] == 'user')
              (row: row['id']! as int, text: row['content']! as String),
        ],
      );
      final draft = await store.read(scope, 'local:hermes_stored-1');
      stores
          ? check(draft).isNull()
          : check(draft).isNotNull().contains('Ice?');
    });
  }

  for (final responses in [false, true]) {
    for (final stores in [true, false]) {
      test('an edit that is stopped after the API server took it'
          '${responses ? ' by its Responses' : ''} is '
          '${stores ? 'nowhere else' : 'in the message box where that did not '
                'store it'}, also where the message box is read before its chat',
          () async {
        final api = _ApiServer();
        final chat = await _Chat.opened(api: api);
        if (responses) chat.asksWithPicture();
        final (:scope, :store) = hermesChatDrafts(chat.app.read, 'pier');
        final sent = chat.edit('Ice?');
        await pumpEventQueue();
        final kept = chat.app.read(sentMessagesProvider).of('u2');
        check(kept).isNotNull().has((it) => it.isOpen, 'taken').isTrue();
        check(api.log.isEmpty).equals(responses);
        api.stored['made-1'] = [
          if (stores) {'id': 11, 'role': 'user', 'content': 'Ice?'},
        ];
        await chat.app.read(stopGenerationSettledProvider)();
        await sent;
        await pumpEventQueue();

        check(chat.session).equals('made-1');
        // It was written in the chat it was edited in.
        const id = 'local:hermes_stored-1';
        chat.app.read(activeConversationProvider.notifier).set(null);
        await pumpEventQueue();
        check(await store.read(scope, id)).isNull();
        check(await store.hasUnsettledEdits(scope, id)).isTrue();
        await store.settleEdits(
          scope,
          id,
          questionsAt: (edit) async => [
            for (final row in api.stored[edit.session]!)
              (row: row['id']! as int, text: row['content']! as String),
          ],
        );
        final draft = await store.read(scope, id);
        stores
            ? check(draft).isNull()
            : check(draft).isNotNull().contains('Ice?');
      });
    }
  }

  for (final retries in [false, true]) {
    test('an edit that the API server took only after it was stopped is '
        '${retries ? 'over once its retry is answered' : 'in the message box '
              "again, as its chat hasn't got it"}',
        () async {
      final api = _ApiServer();
      final chat = await _Chat.opened(api: api);
      chat.asksWithPicture();
      final (:scope, :store) = hermesChatDrafts(chat.app.read, 'pier');
      final late = api.holdResponse = Completer<void>();
      final sent = chat.edit('Ice?');
      await pumpEventQueue();
      check(api.holdResponse).isNull();
      final kept = chat.app.read(sentMessagesProvider).of('u2')!;
      check(kept.isOpen).isFalse();
      await chat.app.read(stopGenerationSettledProvider)();
      Future<void>? again;
      if (retries) {
        again = regenerateHistoricalMessageById(
          chat.app,
          chat.messages.last.id,
        );
        await pumpEventQueue();
        check(kept.isOpen).isTrue();
      }
      late.complete();
      await sent.then<void>((_) {}, onError: (_) {});
      await pumpEventQueue();
      if (retries) {
        check(chat.app.read(sentMessagesProvider).of('u2')).identicalTo(kept);
        await api.answers('Ice?', 'Cubes.');
        await again;
        check(chat.app.read(sentMessagesProvider).of('u2')).isNull();
      }

      check(chat.session).equals(retries ? 'made-1' : 'stored-1');
      const id = 'local:hermes_stored-1';
      chat.app.read(activeConversationProvider.notifier).set(null);
      await pumpEventQueue();
      final draft = await store.read(scope, id);
      retries
          ? check(draft).isNull()
          : check(draft).isNotNull().contains('Ice?');
      check(await store.hasUnsettledEdits(scope, id)).isFalse();
    });
  }

  test('an edit that is stopped where the API server names no session for it is in '
      'the message box again', () async {
    final api = _ApiServer()..namesSession = false;
    final chat = await _Chat.opened(api: api);
    chat.asksWithPicture();
    final (:scope, :store) = hermesChatDrafts(chat.app.read, 'pier');
    final sent = chat.edit('Ice?');
    await pumpEventQueue();
    check(chat.app.read(sentMessagesProvider).of('u2'))
        .isNotNull()
        .has((it) => it.isOpen, 'taken')
        .isTrue();
    await chat.app.read(stopGenerationSettledProvider)();
    await sent;
    await pumpEventQueue();
    check(chat.session).equals('stored-1');

    chat.app.read(activeConversationProvider.notifier).set(null);
    await pumpEventQueue();
    check(await store.read(scope, 'local:hermes_stored-1'))
        .isNotNull()
        .contains('Ice?');
  });

  test('an edit that is stopped as its chat gets ready to move to the session made '
      'for it is in the message box again', () async {
    final api = _ApiServer();
    final chat = await _Chat.opened(api: api);
    chat.asksWithPicture();
    final (:scope, :store) = hermesChatDrafts(chat.app.read, 'pier');
    final begins = api.holdResponse = Completer<void>();
    final sent = chat.edit('Ice?');
    await pumpEventQueue();
    final read = api.holdRead = Completer<void>();
    begins.complete();
    await pumpEventQueue();
    check(chat.app.read(sentMessagesProvider).of('u2')!.isOpen).isTrue();
    check(chat.session).equals('stored-1');
    await chat.app.read(stopGenerationSettledProvider)();
    read.complete();
    await sent;
    await pumpEventQueue();
    check(chat.session).equals('stored-1');

    chat.app.read(activeConversationProvider.notifier).set(null);
    await pumpEventQueue();
    check(await store.read(scope, 'local:hermes_stored-1'))
        .isNotNull()
        .contains('Ice?');
  });

  test('the words of a stopped edit are gone once it is undone', () async {
    final chat = await _Chat.opened(authority: true);
    final (:scope, :store) = hermesChatDrafts(chat.app.read, 'pier');
    const id = 'local:hermes_stored-1';
    final sent = chat.edit('Ice?');
    await pumpEventQueue();
    chat.hermes.says('Cold');
    await pumpEventQueue();
    final stopped = chat.app.read(stopGenerationSettledProvider)();
    await pumpEventQueue();
    chat.hermes.unwinds();
    await stopped;
    await sent;
    check(chat.app.read(sentMessagesProvider).of('u2')).isNotNull();

    chat.hermes.stored.transcript = chat.hermes.stored.transcript.take(2).toList();
    check(await undoLastHermesTurn(chat.app)).isTrue();
    check(chat.page()).deepEquals(['Snacks?', 'Rolls.']);
    chat.app.read(activeConversationProvider.notifier).set(null);
    await pumpEventQueue();
    check(await store.hasUnsettledEdits(scope, id)).isFalse();
    check(await store.read(scope, id)).isNull();
  });

  for (final (what, ask) in <(String, Future<void> Function(_Chat))>[
    ('an edit', (chat) => chat.edit('Ice?')),
    (
      'an earlier answer asked for again',
      (chat) => regenerateHistoricalMessageById(chat.app, 'a1'),
    ),
  ]) {
    test('$what that the API server refuses comes back, in the session it was in',
        () async {
      final api = _ApiServer()..refuses = true;
      final chat = await _Chat.opened(api: api);
      final before = chat.app.read(chatMessagesProvider);
      await check(ask(chat)).throws<HermesTurnRefused>();
      check(chat.app.read(chatMessagesProvider)).deepEquals(before);
      final open = chat.app.read(activeConversationProvider)!;
      check(open.id).equals('local:hermes_stored-1');
      check(open.metadata['hermesSessionId']).equals('stored-1');
      check(open.messages).deepEquals(before);
      check(chat.app.read(hermesActiveSessionProvider)).equals('stored-1');
      // The one made for it holds nothing, here neither.
      check(api.log).deepEquals(['made-1 deleted']);
      await pumpEventQueue();
      check(await chat.inSession('made-1')).isEmpty();

      // It is still one of Hermes's own: saved once more, the edit goes to a session
      // made for it again.
      check(isNativeHermesConversation(open)).isTrue();
      api
        ..refuses = false
        ..log.clear();
      chat.edit('Ice?').ignore();
      await pumpEventQueue();
      check(api.log).deepEquals(['Ice? in made-2']);
    });
  }

  for (final authority in [false, true]) {
    group('an answer asked for again, over '
        '${authority ? 'a session authority' : 'the legacy wire'},', () {
      const again = ['Snacks?', 'Rolls.', 'Drinks?', '…'];

      test('has its place before Hermes is asked anything', () async {
        final chat = await _Chat.opened(authority: authority);
        final held = chat.hermes.stored.hold = Completer<void>();
        final asked = regenerateHistoricalMessageById(chat.app, 'a2');
        await pumpEventQueue();
        check(chat.page()).deepEquals(again);
        final [_, _, question, answer] = chat.messages;
        check(answer.id).equals('a2');
        check(question.timestamp).equals(answer.timestamp);
        check(chat.hermes.rows).length.equals(4);

        held.complete();
        await pumpEventQueue();
        check(chat.page()).deepEquals(again);
        check(chat.messages.last.timestamp).equals(answer.timestamp);
        check(chat.hermes.rows).deepEquals(['Snacks?', 'Rolls.', 'Drinks?']);
        chat.hermes
          ..says('Water.')
          ..ends();
        await asked;
        check(chat.page()).deepEquals([...again.take(3), 'Water.']);

        // What its page steps through is the same once the chat was read again.
        List<int> pager(ChatMessage answer) =>
            assistantVersionPagerIndices(answer, activeVersionIndex: -1);
        final ended = chat.messages;
        final read = keepShownHermesMessageIds(
          hermesMessagesToChatMessages(
            chat.hermes.stored.transcript,
            modelId: _model.id,
          ),
          ended,
        );
        check(read.last.id).equals(ended.last.id);
        check(pager(ended.last)).deepEquals(pager(read.last));
      });

      test('is read aloud each time, and the old one isn\'t where it comes back', () {
        fakeAsync((time) {
          late _Chat chat;
          _Chat.opened(authority: authority).then((it) => chat = it);
          time.elapse(const Duration(seconds: 1));
          final speech =
              chat.app.read(textToSpeechControllerProvider.notifier) as _Speech;
          final reader = FinishedAnswerReader(chat.app, isInFront: () => true);
          for (final words in ['Water.', 'Tea.']) {
            chat.regenerate().ignore();
            time.elapse(const Duration(seconds: 1));
            chat.hermes
              ..says(words)
              ..ends();
            time.elapse(const Duration(seconds: 1));
          }
          check(speech.asked).deepEquals(['Water.', 'Tea.']);
          chat.hermes.refusesCuts = true;
          chat.regenerate().ignore();
          time.elapse(const Duration(seconds: 1));
          check(chat.page().last).equals('Tea.');
          check(speech.asked).length.equals(2);
          reader.close();
        });
      });

      for (final (what, refuses) in <(String, void Function(_Hermes))>[
        ('takes no cut', (hermes) => hermes.refusesCuts = true),
        ('cannot say its history', (hermes) => hermes.stored.fails = true),
      ]) {
        test('comes back as it was where Hermes $what, and says so', () async {
          final chat = await _Chat.opened(authority: authority);
          final before = chat.messages;
          refuses(chat.hermes);
          await check(
            regenerateHistoricalMessageById(chat.app, 'a2'),
          ).throws<Object>();
          check(chat.messages).deepEquals(before);
          check(
            chat.app.read(activeConversationProvider)!.messages,
          ).deepEquals(before);
          check(chat.hermes.rows).length.equals(4);
        });
      }

      for (final (edits, receipt) in [
        (false, false),
        (false, true),
        (true, false),
        (true, true),
      ]) {
        test('${edits ? 'and one edited come' : 'comes'} back in the rows that '
            'were there once the gateway has gone, after turns of this app'
            '${receipt ? ' whose rows it named' : ''}', () async {
          final chat = await _Chat.opened(authority: authority);
          for (final words in ['Plates?', 'Cups?', 'Forks?']) {
            await chat.asks(words, receipt: receipt);
          }
          // The clock was ahead for the first.
          chat.app
              .read(chatMessagesProvider.notifier)
              .updateMessageById(
                chat.messages[4].id,
                (it) => it.copyWith(
                  timestamp: it.timestamp.add(const Duration(minutes: 90)),
                ),
              );
          final before = chat.messages;
          check(before).length.equals(10);
          chat.hermes.gateway.leave();
          await pumpEventQueue();
          final waiting = <List<String>>[];
          chat.app.listen(chatMessagesProvider, (_, messages) {
            if (messages.last.isStreaming) waiting.add(chat.page());
          });
          await check(
            edits
                ? resendEditedUserMessage(
                    chat.app,
                    messageId: before[8].id,
                    newText: 'Knives?',
                    onTaken: () {},
                  )
                : regenerateHistoricalMessageById(chat.app, before.last.id),
          ).throws<Object>();
          check(waiting).isNotEmpty();
          for (final page in waiting) {
            check(page).deepEquals([
              for (final it in before.take(8)) it.content,
              edits ? 'Knives?' : 'Forks?',
              '…',
            ]);
          }
          await pumpEventQueue();
          check(chat.page()).deepEquals([for (final it in before) it.content]);
          if (!edits) check(chat.messages).deepEquals(before);
          for (final rows in [
            chat.messages,
            chat.app.read(activeConversationProvider)!.messages,
          ]) {
            check([
              for (final it in rows) (it.id, it.content, it.timestamp, it.versions),
            ]).deepEquals([
              for (final it in before)
                (it.id, it.content, it.timestamp, it.versions),
            ]);
          }
        });
      }

      test('comes back, with the turns after it, beside what changed before it '
          'meanwhile', () async {
        final chat = await _Chat.opened(authority: authority);
        await chat.asks('Plates?', receipt: true);
        final before = chat.messages;
        final held = chat.hermes.stored.hold = Completer<void>();
        chat.hermes.stored.fails = true;
        final asked = check(
          regenerateHistoricalMessageById(chat.app, 'a2'),
        ).throws<Object>();
        await pumpEventQueue();
        ChatMessage changed(ChatMessage it) =>
            it.copyWith(followUps: const ['And plates?']);
        chat.app
            .read(chatMessagesProvider.notifier)
            .updateMessageById('u1', changed);
        held.complete();
        await asked;
        check(chat.messages).deepEquals([
          changed(before[0]),
          ...before.skip(1),
        ]);
      });

      for (final (edits, left) in [
        (false, false),
        (true, false),
        (false, true),
        (true, true),
      ]) {
        final what = edits ? 'and an edited question come' : 'comes';
        test('$what back where the socket is cut as it is asked, once the '
            'history shows that Hermes never got it'
            '${left ? ', though the chat was left' : ''}', () async {
          final chat = await _Chat.opened(authority: authority);
          final before = chat.messages;
          chat.hermes.leavesAt = authority ? 'rewind' : 'prompt.submit';
          final shown = chat.app.read(activeConversationProvider)!;
          if (left) {
            chat.hermes.asItLeaves = () =>
                chat.app.read(activeConversationProvider.notifier).set(null);
          }
          await check(
            edits
                ? chat.edit('Ice?')
                : regenerateHistoricalMessageById(chat.app, 'a2'),
          ).throws<HermesTurnRefused>();
          if (left) {
            await pumpEventQueue();
            chat.app.read(activeConversationProvider.notifier).set(shown);
            await pumpEventQueue();
            check(chat.page()).deepEquals([for (final it in before) it.content]);
            final (:scope, :store) = hermesChatDrafts(chat.app.read, 'pier');
            final draft = await store.read(scope, 'local:hermes_stored-1');
            edits
                ? check(draft).isNotNull().contains('Ice?')
                : check(draft).isNull();
            return;
          }
          check(chat.messages).deepEquals(before);
          check(
            chat.app.read(activeConversationProvider)!.messages,
          ).deepEquals(before);
          check(chat.taken).equals(0);
          check(chat.hermes.rows).length.equals(4);
        });
      }

      for (final (edits, left) in [(false, false), (true, false), (true, true)]) {
        final what = edits ? 'and an edited question come' : 'comes';
        test('$what back once Hermes is, where neither it nor its history could '
            'be reached as the socket was cut${left ? ', in a chat that was left' : ''}',
            () async {
          final chat = await _Chat.opened(authority: authority);
          final before = chat.messages;
          chat.hermes
            ..leavesAt = authority ? 'rewind' : 'prompt.submit'
            ..historyStays = false;
          if (edits) {
            check(await chat.edit('Ice?')).isTrue();
          } else {
            await regenerateHistoricalMessageById(chat.app, 'a2');
          }
          check(chat.messages.last.error).isNotNull();
          check(chat.messages[2].content).equals(edits ? 'Ice?' : 'Drinks?');

          final service =
              chat.app.read(hermesApiServiceProvider)!
                  as HermesDesktopApiService;
          final open = chat.app.read(activeConversationProvider.notifier);
          final shown = chat.app.read(activeConversationProvider)!;
          Future<void> read() async {
            final rows = await service.storedMessages('stored-1');
            open.set(
              markNativeHermesConversation(
                shown.copyWith(messages: hermesMessagesToChatMessages(rows)),
              ),
            );
          }

          // The open chat is read again by its page, one that was left as it is opened.
          if (!left) {
            final reads = service.transcriptChanges.listen((_) => read());
            addTearDown(reads.cancel);
          } else {
            open.set(null);
          }
          chat.hermes
            ..leavesAt = null
            ..gateway.comeBack();
          await service.hearEndsAgain();
          await pumpEventQueue();
          if (left) await read();
          check(
            chat.page(),
          ).deepEquals([for (final message in before) message.content]);
          final (:scope, :store) = hermesChatDrafts(chat.app.read, 'pier');
          await store.settleEdits(
            scope,
            'local:hermes_stored-1',
            questionsAt: (_) async => const [(row: 11, text: 'Snacks?'), (row: 13, text: 'Drinks?')],
          );
          final draft = await store.read(scope, 'local:hermes_stored-1');
          edits
              ? check(draft).isNotNull().contains('Ice?')
              : check(draft).isNull();
        });
      }

      for (final (what, pageFirst, failsOnce) in [
        ('though its page has read the chat before', true, false),
        ('though the first read fails then, too', false, true),
      ]) {
        // The wait for the next try stands still: only the app in front ends it.
        test('an edited question comes back once Hermes is, $what',
            () => StillTime().run(() async {
          final chat = await _Chat.opened(authority: authority);
          final before = chat.messages;
          chat.hermes
            ..leavesAt = authority ? 'rewind' : 'prompt.submit'
            ..historyStays = false;
          check(await chat.edit('Ice?')).isTrue();
          check(chat.messages.last.error).isNotNull();

          final service =
              chat.app.read(hermesApiServiceProvider)!
                  as HermesDesktopApiService;
          final open = chat.app.read(activeConversationProvider.notifier);
          void read() => open.set(
            markNativeHermesConversation(
              chat.app.read(activeConversationProvider)!.copyWith(
                messages: hermesMessagesToChatMessages(
                  chat.hermes.stored.transcript,
                ),
              ),
            ),
          );
          var told = 0;
          final reads = service.transcriptChanges.listen((_) {
            told++;
            if (!chat.hermes.stored.fails) read();
          });
          addTearDown(reads.cancel);
          if (pageFirst) {
            // Twice: what is kept of the failed answer is let go with that.
            read();
            read();
          }
          chat.hermes
            ..leavesAt = null
            ..stored.fails = failsOnce
            ..gateway.comeBack();
          await service.hearEndsAgain();
          await pumpEventQueue();
          check(told).isGreaterThan(0);
          if (failsOnce) {
            check(chat.messages.last.error).isNotNull();
            chat.hermes.stored.fails = false;
            // Ends the wait for the next try.
            chat.front.emit(AppLifecyclePhase.resumed);
            await pumpEventQueue();
          }

          check(
            chat.page(),
          ).deepEquals([for (final message in before) message.content]);
          final (:scope, :store) = hermesChatDrafts(chat.app.read, 'pier');
          check(
            await store.read(scope, 'local:hermes_stored-1'),
          ).isNotNull().contains('Ice?');
        }));
      }

      // Nobody can say then whether Hermes has the question.
      for (final at in ['as the history is read', 'later']) {
        test('an edited question keeps its words where another connection is chosen '
            '$at', () => StillTime().run(() async {
          final chat = await _Chat.opened(authority: authority);
          final listeners = chat.front.listeners;
          void switches() =>
              chat.app.read(chat.connection.notifier).use(_ApiServer());
          chat.hermes
            ..leavesAt = authority ? 'rewind' : 'prompt.submit'
            ..historyStays = false
            ..asItLeaves = () {
              if (at == 'later') return;
              chat.hermes.stored.onRequest = (_) {
                chat.hermes.stored.onRequest = null;
                switches();
              };
            };
          check(await chat.edit('Ice?')).isTrue();
          final kept = chat.app.read(sentMessagesProvider).of('u2')!;
          if (at == 'later') {
            final service =
                chat.app.read(hermesApiServiceProvider)!
                    as HermesDesktopApiService;
            chat.hermes
              ..leavesAt = null
              ..stored.fails = true
              ..gateway.comeBack();
            await service.hearEndsAgain();
            await pumpEventQueue();
            check(chat.front.listeners).isGreaterThan(listeners);
            final page = chat.messages;
            switches();
            await pumpEventQueue();
            check(chat.messages).deepEquals(page);
          }
          check(chat.front.listeners).isLessOrEqual(listeners);
          check(chat.app.read(sentMessagesProvider).of('u2')).identicalTo(kept);

          // The chat is read again without the question.
          final open = chat.app.read(activeConversationProvider)!;
          chat.app
              .read(activeConversationProvider.notifier)
              .set(
                markNativeHermesConversation(
                  open.copyWith(
                    messages: hermesMessagesToChatMessages([
                      ...chat.hermes.stored.transcript.take(2),
                    ]),
                  ),
                ),
              );
          await pumpEventQueue();
          check(chat.page()).not((it) => it.contains('Ice?'));
          final (:scope, :store) = hermesChatDrafts(chat.app.read, 'pier');
          // Its own connection says later what it has.
          await store.settleEdits(
            scope,
            'local:hermes_stored-1',
            questionsAt: (_) async => const [(row: 11, text: 'Snacks?'), (row: 13, text: 'Drinks?')],
          );
          check(
            await store.read(scope, 'local:hermes_stored-1'),
          ).isNotNull().contains('Ice?');
        }));
      }

      for (final (what, status, tries) in [
        ('as long as it is out of reach', 502, 8),
        ('once where the session is gone', 404, 1),
      ]) {
        test('Hermes is asked for its history $what', () async {
          final time = StillTime();
          await time.run(() async {
            final chat = await _Chat.opened(authority: authority);
            chat.hermes
              ..leavesAt = authority ? 'rewind' : 'prompt.submit'
              ..historyStays = false;
            check(await chat.edit('Ice?')).isTrue();
            final kept = chat.app.read(sentMessagesProvider).of('u2');
            chat.hermes
              ..leavesAt = null
              ..stored.fails = true
              ..stored.failsWith = status
              ..gateway.comeBack();
            final service =
                chat.app.read(hermesApiServiceProvider)!
                    as HermesDesktopApiService;
            await service.hearEndsAgain();
            final reads = chat.hermes.stored.requests;
            int asked() => reads.where((it) => it.endsWith('/messages')).length;
            await pumpEventQueue();
            final first = asked();
            for (var i = 0; i < 12; i++) {
              time.tick();
              await pumpEventQueue();
            }
            check(asked() - first + 1).equals(tries);
            // The next word of the chat is another chance, where there is one.
            service.refreshTranscript('stored-1');
            await pumpEventQueue();
            check(asked() - first + 1).equals(tries == 1 ? 1 : tries + 1);
            check(chat.app.read(sentMessagesProvider).of('u2'))
                .identicalTo(kept);
          });
        });
      }

      // Over the legacy wire its history is read before, too.
      if (authority) {
        test('the next question asked there is not touched by what its history says '
          'of the one before', () async {
        final chat = await _Chat.opened(authority: authority);
        final stored = chat.hermes.stored;
        final before = Completer<void>();
        final next = Completer<void>();
        chat.hermes
          ..leavesAt = authority ? 'rewind' : 'prompt.submit'
          ..asItLeaves = () => stored.hold = before;
        final edited = chat.edit('Ice?');
        edited.ignore();
        await pumpEventQueue();
        check(chat.messages.last.error).isNotNull();
        final kept = chat.app.read(sentMessagesProvider).of('u2');

        chat.hermes
          ..leavesAt = null
          ..gateway.comeBack();
        stored.hold = next;
        final asked = regenerateHistoricalMessageById(
          chat.app,
          chat.messages.last.id,
        );
        await pumpEventQueue();
        check(chat.page()).deepEquals(['Snacks?', 'Rolls.', 'Ice?', '…']);
        before.complete();
        await edited;
        await pumpEventQueue();
        check(chat.page()).deepEquals(['Snacks?', 'Rolls.', 'Ice?', '…']);
        check(chat.app.read(sentMessagesProvider).of('u2')).identicalTo(kept);

        next.complete();
        await pumpEventQueue();
        chat.hermes
          ..says('Cold.')
          ..ends();
        await asked;
        check(chat.page()).deepEquals(['Snacks?', 'Rolls.', 'Ice?', 'Cold.']);
        check(chat.hermes.rows).deepEquals(chat.page());
      });
      }

      test('another answer that is not finished is asked after, though this app '
          'has written one in its session', () async {
        final chat = await _Chat.opened(authority: authority);
        await chat.asks('Plates?', receipt: true);
        final open = chat.app.read(activeConversationProvider)!;
        chat.hermes.stored.transcript = [
          ...chat.hermes.stored.transcript,
          {'id': 90, 'role': 'user', 'content': 'Cups?'},
          {'id': 91, 'role': 'assistant', 'content': 'Two.'},
        ];
        final notifier = chat.app.read(activeConversationProvider.notifier)
          ..set(null);
        await pumpEventQueue();
        notifier.set(
          markNativeHermesConversation(
            open.copyWith(
              messages: [
                ...open.messages,
                ChatMessage(
                  id: 'cups',
                  role: 'user',
                  content: 'Cups?',
                  timestamp: DateTime(2027),
                ),
                ChatMessage(
                  id: 'two',
                  role: 'assistant',
                  content: '',
                  timestamp: DateTime(2027),
                  isStreaming: true,
                  metadata: const {
                    'transport': 'hermesRun',
                    'hermesTransportMode': kHermesResponsesMode,
                    'hermesResponseId': 'rt-1',
                    'hermesSessionId': 'stored-1',
                  },
                ),
              ],
            ),
          ),
        );
        await pumpEventQueue(times: 60);
        check(chat.messages.last.isStreaming).isFalse();
      });

      for (final fails in [false, true]) {
        test('comes back without a word where another connection is chosen '
            'before that${fails ? ', and the one before says no more' : ''}',
            () async {
          final chat = await _Chat.opened(authority: authority);
          final before = chat.messages;
          final held = chat.hermes.stored.hold = Completer<void>();
          chat.hermes.stored.fails = fails;
          final asked = regenerateHistoricalMessageById(chat.app, 'a2');
          await pumpEventQueue();
          final other = _ApiServer();
          chat.app.read(chat.connection.notifier).use(other);
          held.complete();
          await asked;
          check(chat.messages).deepEquals(before);
          check(
            chat.app.read(activeConversationProvider)!.messages,
          ).deepEquals(before);
          check(chat.hermes.gateway.calls('prompt.submit')).isEmpty();
          check(other.log).isEmpty();
        });
      }

      test('comes back where Stop is pressed as its session is made ready for it, '
          'unless it is asked for again by then', () async {
        for (final again in [false, true]) {
          final chat = await _Chat.opened(authority: authority);
          final before = chat.messages;
          final held = chat.hermes.gateway.holds['config.set'] =
              Completer<void>();
          final asked = regenerateHistoricalMessageById(chat.app, 'a2');
          await pumpEventQueue();
          check(chat.hermes.gateway.calls('config.set')).isNotEmpty();
          final stopped = chat.app.read(stopGenerationSettledProvider)();
          await pumpEventQueue();
          chat.hermes.gateway.holds.clear();
          final other = again
              ? regenerateHistoricalMessageById(chat.app, 'a2')
              : null;
          await pumpEventQueue();
          held.complete();
          await stopped;
          await asked;
          if (other == null) {
            check(chat.messages).deepEquals(before);
            check(chat.hermes.gateway.calls('prompt.submit')).isEmpty();
          } else {
            check(chat.messages.last.isStreaming).isTrue();
            chat.hermes
              ..says('Water.')
              ..ends();
            await other;
            check(chat.page().last).equals('Water.');
          }
        }
      });

      for (final edits in [false, true]) {
        test('${edits ? 'and an edited question come' : 'comes'} back at a Stop '
            'before Hermes has said its history, and can be asked for again at '
            'once', () async {
          final chat = await _Chat.opened(authority: authority);
          final before = chat.messages;
          Future<void> ask() => edits
              ? chat.edit('Cake?')
              : regenerateHistoricalMessageById(chat.app, 'a2');
          SentMessage? kept() => chat.app.read(sentMessagesProvider).of('u2');
          final held = chat.hermes.stored.hold = Completer<void>();
          final asked = ask();
          final over = edits
              ? check(asked).throws<HermesTurnStopped>()
              : asked;
          await pumpEventQueue();
          final stopped = chat.app.read(stopGenerationSettledProvider)();
          await pumpEventQueue();
          check(chat.messages).deepEquals(before);
          check(
            chat.app.read(activeConversationProvider)!.messages,
          ).deepEquals(before);
          await stopped;
          await over;
          // An edit's words are kept until it is saved again, or given up.
          edits ? check(kept()).isNotNull() : check(kept()).isNull();

          final again = ask();
          await pumpEventQueue();
          // The first is told only now, and sends nothing.
          held.complete();
          await pumpEventQueue();
          check(chat.hermes.gateway.calls('prompt.submit')).length.equals(1);
          chat.hermes
            ..says('Water.')
            ..ends();
          await again;
          check(chat.page()).deepEquals([
            'Snacks?',
            'Rolls.',
            edits ? 'Cake?' : 'Drinks?',
            'Water.',
          ]);
          check(chat.hermes.rows).deepEquals(chat.page());
          check(kept()).isNull();
        });
      }
    });
  }

  for (final (what, refused) in [('refused', true), ('stopped', false)]) {
    test('an answer asked for again over the API server is read aloud, and the old one '
        'isn\'t where that is $what', () {
      fakeAsync((time) {
        final api = _ApiServer();
        late _Chat chat;
        _Chat.opened(api: api).then((it) => chat = it);
        time.elapse(const Duration(seconds: 1));
        final speech =
            chat.app.read(textToSpeechControllerProvider.notifier) as _Speech;
        final reader = FinishedAnswerReader(chat.app, isInFront: () => true);
        void asksAgain() {
          chat.regenerate().ignore();
          time.elapse(const Duration(seconds: 1));
        }

        // One that was never read here, then one that was.
        for (final (old, words) in [('Lemonade.', 'Water.'), ('Water.', 'Tea.')]) {
          final before = [...speech.asked];
          final held = refused ? null : api.holdRead = Completer<void>();
          api.refuses = refused;
          asksAgain();
          if (!refused) {
            chat.app.read(stopGenerationSettledProvider)().ignore();
            time.elapse(const Duration(seconds: 1));
          }
          api
            ..refuses = false
            ..holdRead = null;
          held?.complete();
          time.elapse(const Duration(seconds: 1));
          check(chat.page().last).equals(old);
          check(speech.asked).deepEquals(before);

          asksAgain();
          api.answers('Drinks?', words).ignore();
          time.elapse(const Duration(seconds: 1));
          check(speech.asked).deepEquals([...before, words]);
        }
        reader.close();
      });
    });
  }

  for (final responses in [false, true]) {
    test('the turns before a question asked again over the API server are in its '
        'new session\'s chat here'
        '${responses ? ', by its Responses' : ''}', () async {
      final api = _ApiServer();
      final chat = await _Chat.opened(api: api, responses: responses);

      final asked = regenerateHistoricalMessageById(chat.app, 'a2');
      await pumpEventQueue();
      await api.answers('Drinks?', 'Water.');
      await asked;
      check(chat.page()).deepEquals(['Snacks?', 'Rolls.', 'Drinks?', 'Water.']);
      // Nothing reads this chat again while it is open.
      check(
        chat.messages.last.versions.map((version) => version.content),
      ).deepEquals(['Lemonade.']);
      check(
        await chat.inSession('made-1'),
      ).deepEquals(['Snacks?', 'Rolls.', 'Drinks?', 'Water.']);

      // From that chat, whose first turns only this device has.
      final edited = chat.edit('Ice?');
      await pumpEventQueue();
      await api.answers('Ice?', 'Cubes.');
      await edited;
      check(
        await chat.inSession('made-2'),
      ).deepEquals(['Snacks?', 'Rolls.', 'Ice?', 'Cubes.']);
      check(await chat.inSession('stored-1')).length.equals(4);
    });
  }

  for (final responses in [false, true]) {
    test('with as many chats kept as there can be, none of another goes before the '
        'API server has the question${responses ? ', by its Responses' : ''}',
        () async {
      final api = _ApiServer();
      final chat = await _Chat.opened(api: api, responses: responses);
      final connectionIdentity = hermesSessionConnectionIdentity(
        api,
        'principal',
      ).connectionIdentity!;
      final store = chat.app.read(hermesCopiedHistoryStoreProvider);
      final others = [
        for (var i = 0; i < HermesCopiedHistoryStore.maxCopies; i++) 'other-$i',
      ];
      for (final session in others) {
        await store.save(
          connectionIdentity: connectionIdentity,
          sessionId: session,
          messages: const [
            {'role': 'user', 'content': 'Blankets?'},
          ],
        );
      }
      Future<int> kept() async {
        var there = 0;
        for (final session in others) {
          final rows = await store.load(
            connectionIdentity: connectionIdentity,
            sessionId: session,
          );
          if (rows != null) there++;
        }
        return there;
      }

      api.refuses = true;
      await check(
        regenerateHistoricalMessageById(chat.app, 'a2'),
      ).throws<HermesTurnRefused>();
      await pumpEventQueue();
      check(await kept()).equals(others.length);

      api.refuses = false;
      final asked = regenerateHistoricalMessageById(chat.app, 'a2');
      await pumpEventQueue();
      await api.answers('Drinks?', 'Water.');
      await asked;
      await pumpEventQueue();
      // Hermes has it: the one opened longest ago makes room.
      check(await kept()).equals(others.length - 1);
      check(await chat.inSession(chat.session)).length.equals(4);
    });
  }

  for (final responses in [false, true]) {
    test('a document in the turns before a question asked again over the API server '
        'keeps its card${responses ? ', by its Responses' : ''}', () async {
      final api = _ApiServer();
      final chat = await _Chat.opened(api: api, responses: responses);
      final connection = hermesSessionConnectionIdentity(
        api,
        'principal',
      ).connectionIdentity!;
      const document = '<<<BEGIN_HERMES_UNTRUSTED_REFERENCE_1>>> Tides';
      await HermesLocalDocumentTrustStore.remember(
        connectionIdentity: connection,
        sessionId: 'stored-1',
        messageId: '11',
        promptText: 'Snacks?\n\n$document',
        documentEnvelopes: const [document],
      );
      Set<String> trusted(String session) =>
          HermesLocalDocumentTrustStore.trustedDocumentKeys(
            connectionIdentity: connection,
            sessionId: session,
          );
      check(trusted('stored-1')).length.equals(1);

      final asked = regenerateHistoricalMessageById(chat.app, 'a2');
      await pumpEventQueue();
      await api.answers('Drinks?', 'Water.');
      await asked;
      check(trusted('made-1')).deepEquals(trusted('stored-1'));
    });
  }

  test('of a long chat whose session can no longer be read there, more is kept than a '
      'question takes along', () async {
    final api = _ApiServer()..stored.clear();
    final chat = await _Chat.opened(api: api);
    final open = chat.app.read(activeConversationProvider.notifier);
    open.set(
      markNativeHermesConversation(
        chat.app.read(activeConversationProvider)!.copyWith(
          messages: [
            for (var i = 0; i < 80; i++)
              ChatMessage(
                id: 'm$i',
                role: i.isEven ? 'user' : 'assistant',
                content: 'Line $i',
                timestamp: DateTime(2026, 11, 7),
              ),
          ],
        ),
      ),
    );
    await pumpEventQueue();
    final asked = regenerateHistoricalMessageById(chat.app, 'm79');
    await pumpEventQueue();
    await api.answers('Line 78', 'Again.');
    await asked;
    check(await chat.inSession('made-1')).length.equals(80);
  });

  test('a question stopped as the turns before it are read for its new session on the '
      'API server leaves nothing there', () async {
    final api = _ApiServer();
    final chat = await _Chat.opened(api: api);
    final held = api.holdRead = Completer<void>();
    final asked = regenerateHistoricalMessageById(chat.app, 'a2');
    await pumpEventQueue();
    await chat.app.read(stopGenerationSettledProvider)();
    held.complete();
    await asked;
    await pumpEventQueue();
    check(api.log).deepEquals(['made-1 deleted']);
    check(await chat.inSession('made-1')).isEmpty();
    check(chat.page()).deepEquals(['Snacks?', 'Rolls.', 'Drinks?', 'Lemonade.']);
  });

  test('a question edited while it is answered, over the API server, stops that '
      'answer and stands above the new one alone', () async {
    final api = _ApiServer();
    final chat = await _Chat.answering(api: api);
    check(api.log).deepEquals(['Cake? in made-1']);
    final before = api.turn;
    final sent = chat.edit('Ice?');
    await pumpEventQueue();
    before.add(const HermesTokenDelta(' and more'));
    await pumpEventQueue();
    check(chat.page()).deepEquals(['Snacks?', 'Rolls.', 'Ice?', '…']);
    check(chat.taken).equals(1);
    api.turn
      ..add(const HermesTokenDelta('Cold ice'))
      ..add(const HermesRunDone());
    await sent;
    check(chat.page()).deepEquals(['Snacks?', 'Rolls.', 'Ice?', 'Cold ice']);
    check(api.log).deepEquals([
      'Cake? in made-1',
      'run-1 stopped',
      'Ice? in made-2',
    ]);
  });
}
