import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/chat/composer/composer_draft_binding.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/read_aloud/finished_answer_reading.dart';
import 'package:conduit_core/features/chat/read_aloud/read_finished_answers.dart';
import 'package:conduit_core/features/chat/read_aloud/text_to_speech_controller.dart';
import 'package:conduit_core/features/chat/server_speech/own_speech.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart'
    show currentUserProvider2;
import 'package:conduit_core/models/chat_comparison.dart'
    show kMessageAuthorIdMetadataKey;
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/chat_picks_session.dart';
import 'package:fake_async/fake_async.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

final _at = DateTime.utc(2026, 12, 27);

ChatMessage _message(
  String id, {
  String role = 'assistant',
  String text = '',
  bool writing = false,
  ChatMessageError? error,
  int versions = 0,
  String? by,
  bool byServer = false,
}) => ChatMessage(
  id: id,
  role: role,
  content: text,
  timestamp: _at,
  model: 'heron',
  isStreaming: writing,
  serverWritten: byServer ? 'subagentResults' : null,
  error: error,
  metadata: by == null ? null : {kMessageAuthorIdMetadataKey: by},
  versions: [
    for (var i = 0; i < versions; i++)
      ChatMessageVersion(id: '$id-$i', content: 'Old.', timestamp: _at),
  ],
);

class _Messages extends ChatMessagesNotifier {
  @override
  List<ChatMessage> build() => const [];

  void show(List<ChatMessage> messages) => state = messages;
}

class _Speech extends TextToSpeechController {
  final asked = <(String, String)>[];

  @override
  TextToSpeechState build() => const TextToSpeechState();

  @override
  Future<void> readShown({
    required String messageId,
    required AnswerOwner owner,
    required String text,
  }) async {
    asked.add((messageId, text));
    // As the real one: named first, over what the last reading left; then
    // prepared; then heard.
    final request = ++_request;
    state = state.copyWith(activeMessageId: messageId);
    await null;
    if (request != _request) return;
    state = TextToSpeechState(
      status: TtsPlaybackStatus.loading,
      activeMessageId: messageId,
    );
    await prepared;
    if (request != _request) return;
    heard.add(messageId);
    state = TextToSpeechState(
      status: TtsPlaybackStatus.speaking,
      activeMessageId: messageId,
    );
  }

  var _request = 0;
  Future<void>? prepared;
  final heard = <String>[];

  @override
  Future<void> stop() async {
    _request++;
    state = const TextToSpeechState();
  }

  void progresses() => state = state.copyWith(activeSentenceIndex: 1);

  void fails() => state = TextToSpeechState(
    status: TtsPlaybackStatus.error,
    activeMessageId: state.activeMessageId,
  );
}

class _Switch extends ReadFinishedAnswers {
  @override
  bool build() => true;

  void become(bool on) => state = on;
}

class _Box implements ComposerDraftInput {
  @override
  String snapshotDraft() => '';

  @override
  bool restoreDraft(String snapshot) => true;

  @override
  void replacePlainText(String text) {}

  @override
  void addListener(void Function() listener) {}

  @override
  void removeListener(void Function() listener) {}
}

class _MayReadAloud extends Notifier<bool> {
  @override
  bool build() => true;

  void become(bool may) => state = may;
}

final _mayReadAloud = NotifierProvider<_MayReadAloud, bool>(_MayReadAloud.new);

final _calls = NotifierProvider<_Calls, bool>(_Calls.new);

class _Calls extends Notifier<bool> {
  @override
  bool build() => false;

  void become(bool runs) => state = runs;
}

void main() {
  late ProviderContainer container;
  late _Messages messages;
  late _Speech speech;
  late FinishedAnswerReader reader;
  late bool inFront;
  late FakeAsync time;

  void run(String name, void Function() body) => test(name, () {
    fakeAsync((async) {
      time = async;
      inFront = true;
      container = ProviderContainer(
        overrides: [
          chatMessagesProvider.overrideWith(_Messages.new),
          textToSpeechControllerProvider.overrideWith(_Speech.new),
          currentUserProvider2.overrideWithValue(
            const User(
              id: 'wren',
              username: 'Wren',
              email: 'wren@example.com',
              role: 'user',
            ),
          ),
          readFinishedAnswersProvider.overrideWith(_Switch.new),
          activeChatPermissionsProvider.overrideWith(
            (ref) => (
              delete: true,
              deleteMessage: true,
              edit: true,
              rate: true,
              readAloud: ref.watch(_mayReadAloud),
              regenerate: true,
              share: true,
            ),
          ),
          voiceSamplesAllowedProvider.overrideWith((ref) => !ref.watch(_calls)),
          activeConversationProvider.overrideWithBuild(
            (_, _) => Conversation(
              id: 'c1',
              title: 'Tides',
              createdAt: _at,
              updatedAt: _at,
            ),
          ),
        ],
      );
      messages = container.read(chatMessagesProvider.notifier) as _Messages;
      speech =
          container.read(textToSpeechControllerProvider.notifier) as _Speech;
      reader = FinishedAnswerReader(container, isInFront: () => inFront);
      body();
      reader.close();
      container.dispose();
      async.flushTimers();
    });
  });

  final question = _message('q1', role: 'user', text: 'When is high tide?');

  final afterNoon = [
    question,
    _message('a1', text: 'Noon.'),
    _message('q2', role: 'user', text: 'And low tide?'),
  ];

  void pass([Duration time_ = const Duration(seconds: 1)]) => time
    ..elapse(time_)
    ..flushMicrotasks();

  /// Answer [id] is written after [before] and ends.
  void answer(
    String id,
    String text, {
    List<ChatMessage>? before,
    ChatMessageError? error,
    int versions = 0,
    void Function()? meanwhile,
  }) {
    final first = before ?? [question];
    messages.show([...first, _message(id, writing: true)]);
    pass();
    meanwhile?.call();
    messages.show([
      ...first,
      _message(id, text: text, error: error, versions: versions),
    ]);
    time.flushMicrotasks();
  }

  void stopped(Set<String> ids) =>
      container.read(finishedAnswerReadersProvider).answersStopped(ids);

  /// [first] ends, and the person's next question is being answered before
  /// it has settled; [between] comes as [first] ends.
  void nextAtOnce({void Function()? between}) {
    messages.show([question, _message('a1', writing: true)]);
    pass();
    between?.call();
    messages.show(afterNoon.take(2).toList());
    pass(const Duration(milliseconds: 100));
    messages.show([...afterNoon, _message('a2', writing: true)]);
    pass();
    messages.show([...afterNoon, _message('a2', text: 'Midnight.')]);
    pass();
  }

  run('an answer whose next question is answered at once is read too', () {
    nextAtOnce();
    speech.stop();
    pass();
    check(speech.asked.map((asked) => asked.$1)).deepEquals(['a1', 'a2']);
  });

  run('a stop is for its own answer, not for the next or another one', () {
    nextAtOnce(between: () => stopped({'a1'}));
    check(speech.asked.map((asked) => asked.$1)).deepEquals(['a2']);
    speech.stop();
    answer('a3', 'Six.', meanwhile: () => stopped({'elsewhere'}));
    pass();
    check(speech.asked.last.$1).equals('a3');
  });

  run('a stop leaves another person\'s answer beside it to be read', () {
    messages.show([
      question,
      _message('mine', writing: true, by: 'wren'),
      _message('theirs', writing: true, by: 'rowan'),
    ]);
    pass();
    container.read(stopGenerationProvider)();
    final mine = _message('mine', text: 'Noo', by: 'wren');
    messages.show([
      question,
      mine,
      _message('theirs', writing: true, by: 'rowan'),
    ]);
    pass();
    messages.show([
      question,
      mine,
      _message('theirs', text: 'Midnight.', by: 'rowan'),
    ]);
    pass();
    check(speech.heard).deepEquals(['theirs']);
    // Nor is the stopped one read once its stored copy comes.
    speech.stop();
    answer('mine', 'Noon, as stored.');
    pass();
    check(speech.heard).deepEquals(['theirs']);
  });

  run('covered as an answer ends, however shortly, it is not read', () {
    answer('a1', 'Noon.');
    pass(const Duration(milliseconds: 100));
    reader.noLongerInFront();
    pass();
    check(speech.asked).isEmpty();

    // Covered between two of its messages, it ends in front again.
    messages.show([question, _message('b1', writing: true)]);
    pass();
    final first = _message('b1', text: 'I look.');
    messages.show([question, first]);
    pass(const Duration(milliseconds: 100));
    reader.noLongerInFront();
    for (final text in ['', 'Mid', 'Midnight']) {
      messages.show([
        question,
        first,
        _message('b2', text: text, writing: true),
      ]);
      pass();
    }
    messages.show([question, first, _message('b2', text: 'Midnight.')]);
    pass();
    check(speech.heard).deepEquals(['b2']);
  });

  run('an answer that ended while the app was away is not read on return', () {
    void leavesAsItIsWritten() {
      messages.show([question, _message('a1', text: 'No', writing: true)]);
      pass();
      inFront = false;
      reader.noLongerInFront();
      pass();
      inFront = true;
      pass();
    }

    // Told of only now, at once or with the words it missed first.
    leavesAsItIsWritten();
    messages.show([question, _message('a1', text: 'Noon.')]);
    pass();
    leavesAsItIsWritten();
    messages.show([question, _message('a1', text: 'Noon', writing: true)]);
    pass(const Duration(milliseconds: 100));
    messages.show([question, _message('a1', text: 'Noon.', versions: 1)]);
    pass();
    check(speech.asked).isEmpty();

    // Still written after the return, it ends in front.
    leavesAsItIsWritten();
    for (final text in ['Noon', 'Noon, or']) {
      messages.show([question, _message('a1', text: text, writing: true)]);
      pass();
    }
    messages.show([question, _message('a1', text: 'Noon.', versions: 2)]);
    pass();
    check(speech.heard).deepEquals(['a1']);
  });

  for (final (where, pausesAway) in [('away', true), ('back', false)]) {
    run(
      'an answer that pauses once you are $where, and goes on, is read at its '
      'end',
      () {
        void shows(String text, {bool writing = true}) => messages.show([
          question,
          _message('a1', text: text, writing: writing),
        ]);
        shows('No');
        pass();
        inFront = false;
        reader.noLongerInFront();
        pass();
        if (!pausesAway) inFront = true;
        // The connection is taken up again: nothing is written for a while.
        shows('No', writing: false);
        pass();
        inFront = true;
        check(speech.asked).isEmpty();

        for (final text in ['Noon', 'Noon, or', 'Noon, or near']) {
          shows(text);
          pass();
        }
        shows('Noon, or near it.', writing: false);
        pass();
        check(speech.asked).deepEquals([('a1', 'Noon, or near it.')]);
      },
    );

    run('an answer that pauses once you are $where, and only comes whole, is '
        'not', () {
      messages.show([question, _message('a1', text: 'No', writing: true)]);
      pass();
      inFront = false;
      reader.noLongerInFront();
      pass();
      if (!pausesAway) inFront = true;
      messages.show([question, _message('a1', text: 'No')]);
      pass();
      inFront = true;
      // Read anew, it shows running until its end is known.
      messages.show([question, _message('a1', text: 'Noon.', writing: true)]);
      pass(const Duration(seconds: 2));
      messages.show([question, _message('a1', text: 'Noon.')]);
      pass();
      check(speech.asked).isEmpty();
    });
  }

  run('an answer asked for again while it waits is read in its new words', () {
    answer('a1', 'Noon.');
    pass();
    answer('a2', 'Midnight.', before: afterNoon);
    pass();
    messages.show([...afterNoon, _message('a2', writing: true, versions: 1)]);
    pass();
    speech.stop();
    pass();
    check(speech.asked.map((asked) => asked.$1)).deepEquals(['a1']);
    messages.show([...afterNoon, _message('a2', text: 'Six.', versions: 1)]);
    pass();
    check(speech.asked.last).equals(('a2', 'Six.'));
  });

  run('one stopped and asked for again at once is read', () {
    messages.show([question, _message('a1', writing: true)]);
    pass();
    stopped({'a1'});
    messages.show([question, _message('a1', text: 'Noo')]);
    pass(const Duration(milliseconds: 100));
    messages.show([question, _message('a1', writing: true, versions: 1)]);
    pass();
    messages.show([question, _message('a1', text: 'Noon.', versions: 1)]);
    pass();
    check(speech.asked).deepEquals([('a1', 'Noon.')]);
  });

  run('a report of the server\'s is no question: the answer goes on', () {
    messages.show([question, _message('a1', writing: true)]);
    pass();
    final first = [
      question,
      _message('a1', text: 'I look.'),
      _message('r1', role: 'user', text: 'Done.', byServer: true),
    ];
    messages.show(first.take(2).toList());
    pass(const Duration(milliseconds: 100));
    messages.show([...first, _message('a2', text: 'No', writing: true)]);
    pass();
    check(speech.asked).isEmpty();
    messages.show([...first, _message('a2', text: 'Noon.')]);
    pass();
    check(speech.asked.map((asked) => asked.$1)).deepEquals(['a2']);
    check(speech.asked.single.$2).contains('Noon.');
  });

  run('a stop takes the whole answer, over a row between its messages', () {
    messages.show([question, _message('a1', writing: true)]);
    pass();
    final first = [
      question,
      _message('a1', text: 'I look.'),
      _message('t1', role: 'tool', text: 'Tides.').copyWith(model: null),
    ];
    messages.show([...first, _message('a2', writing: true)]);
    pass();
    container.read(stopGenerationProvider)();
    messages.show([...first, _message('a2', text: 'Noo')]);
    pass();
    check(speech.asked).isEmpty();
  });

  run('a reading still prepared ends with the page, one that is heard not', () {
    final slow = Completer<void>();
    speech.prepared = slow.future;
    answer('a1', 'Noon.');
    pass();
    reader.close();
    pass();
    slow.complete();
    pass();
    check(speech.heard).isEmpty();
    check(container.read(textToSpeechControllerProvider).hasPlayback).isFalse();

    speech.prepared = null;
    reader = FinishedAnswerReader(container, isInFront: () => inFront);
    answer('a2', 'Midnight.');
    pass();
    reader.close();
    pass();
    check(speech.heard).deepEquals(['a2']);
    check(container.read(textToSpeechControllerProvider).hasPlayback).isTrue();
  });

  run('three answers are read in turn, however long each takes to start', () {
    final asked = [
      question,
      for (final id in ['a1', 'a2', 'a3']) ...[
        _message(id, text: 'Noon.'),
        _message('q-$id', role: 'user', text: 'And then?'),
      ],
    ];
    final slow = Completer<void>();
    speech.prepared = slow.future;
    answer('a1', 'Noon.');
    pass();
    answer('a2', 'Midnight.', before: asked.sublist(0, 3));
    pass();
    answer('a3', 'Six.', before: asked.sublist(0, 5));
    pass();
    check(speech.asked).length.equals(1);
    slow.complete();
    speech.prepared = null;
    pass();
    speech.stop();
    pass();
    speech.stop();
    pass();
    check(speech.heard).deepEquals(['a1', 'a2', 'a3']);
  });

  run('an answer waits for one the person has read, however far that is', () {
    speech.readShown(
      messageId: 'a0',
      owner: AnswerOwner.open(container.read, writer: (model: 'heron', transport: null)),
      text: 'Earlier.',
    );
    answer('a1', 'Noon.');
    pass();
    speech.progresses();
    pass();
    speech.stop();
    pass();
    check(speech.heard).deepEquals(['a0', 'a1']);
  });

  run('the page covered drops what waits, and leaves what is heard', () {
    answer('a1', 'Noon.');
    pass();
    answer('a2', 'Midnight.', before: afterNoon);
    pass();
    reader.noLongerInFront();
    pass();
    check(container.read(textToSpeechControllerProvider).activeMessageId)
        .equals('a1');
    speech.stop();
    pass();
    check(speech.heard).deepEquals(['a1']);
  });

  run('a reading that would start too late is not heard', () {
    for (final (id, change) in [
      ('a1', () => reader.noLongerInFront()),
      ('a2', () => container.read(_calls.notifier).become(true)),
      ('a3', container.read(chatPicksSessionProvider.notifier).newConversation),
    ]) {
      container.read(_calls.notifier).become(false);
      final slow = Completer<void>();
      speech.prepared = slow.future;
      answer(id, 'Noon.');
      pass();
      check(speech.asked.last.$1).equals(id);
      change();
      messages.show([question, _message(id, text: 'Noon, as stored.')]);
      pass();
      slow.complete();
      pass();
      check(container.read(textToSpeechControllerProvider).hasPlayback)
          .isFalse();
    }
    check(speech.heard).isEmpty();
  });

  run('an answer is read once it is finished, without its markup', () {
    answer('a1', '**Noon.**');
    check(speech.asked).isEmpty();
    pass();
    check(speech.asked).deepEquals([('a1', 'Noon.')]);
  });

  run('an answer that was there, or came whole, is not read', () {
    messages.show(afterNoon);
    pass();
    check(speech.asked).isEmpty();
  });

  run('an answer of several messages is read as one, at its end', () {
    messages.show([question, _message('a1', writing: true)]);
    pass();
    messages.show([question, _message('a1', text: 'I look.')]);
    // Between two of its messages nothing is written.
    pass(const Duration(milliseconds: 200));
    final first = _message('a1', text: 'I look.');
    messages.show([question, first, _message('a2', writing: true)]);
    pass();
    check(speech.asked).isEmpty();
    messages.show([question, first, _message('a2', text: 'Noon.')]);
    pass();
    check(speech.asked).length.equals(1);
    check(speech.asked.single.$1).equals('a2');
    check(speech.asked.single.$2)
      ..contains('I look.')
      ..contains('Noon.');
  });

  run('one that ends twice is read once, and one asked for again anew', () {
    answer('a1', 'Noon.');
    pass();
    speech.stop();
    answer('a1', 'Noon, as stored.');
    pass();
    check(speech.asked).length.equals(1);
    speech.stop();
    answer('a1', 'One o\'clock.', versions: 1);
    pass();
    check(speech.asked.last).equals(('a1', 'One o\'clock.'));
  });

  run('one that failed, was stopped or says nothing is not read', () {
    answer('a1', 'Noo', error: const ChatMessageError(content: 'Broke off'));
    pass();
    answer('a2', 'Noo', meanwhile: () => stopped({'a2'}));
    pass();
    answer('a3', '  ');
    pass();
    check(speech.asked).isEmpty();
    // The stop was for that answer.
    answer('a4', 'Noon.');
    pass();
    check(speech.asked).deepEquals([('a4', 'Noon.')]);
  });

  final notNow = <String, void Function(bool)>{
    'the app is not in front': (on) => inFront = !on,
    'a call runs': (on) => container.read(_calls.notifier).become(on),
    'the account may not have answers read': (on) =>
        container.read(_mayReadAloud.notifier).become(!on),
    'it is switched off': (on) =>
        (container.read(readFinishedAnswersProvider.notifier) as _Switch)
            .become(!on),
  };
  for (final MapEntry(key: what, value: set) in notNow.entries) {
    run('one that ends while $what is not read, nor later', () {
      answer('a1', 'Noon.', meanwhile: () => set(true));
      pass();
      set(false);
      pass();
      check(speech.asked).isEmpty();
    });

    run('one that ends while $what and another is read does not wait', () {
      answer('a1', 'Noon.');
      pass();
      answer('a2', 'Midnight.', before: afterNoon, meanwhile: () => set(true));
      pass();
      set(false);
      speech.stop();
      pass();
      check(speech.asked).deepEquals([('a1', 'Noon.')]);
    });

    run('one that waits is not read once $what', () {
      answer('a1', 'Noon.');
      pass();
      answer('a2', 'Midnight.', before: afterNoon);
      pass();
      set(true);
      speech.stop();
      pass();
      set(false);
      pass();
      check(speech.asked).deepEquals([('a1', 'Noon.')]);
    });
  }

  run('nothing is read into a dictation', () {
    var listens = true;
    final box = ComposerDraftBinding(
      _Box(),
      boxes: container.read(messageBoxesProvider),
      listening: () => listens,
      onFailure: (_, _) {},
    );
    addTearDown(box.dispose);
    answer('a1', 'Noon.');
    pass();
    listens = false;
    pass();
    check(speech.asked).isEmpty();
  });

  run('the next waits its turn, and a stop ends only the one being read', () {
    answer('a1', 'Noon.');
    pass();
    answer('a2', 'Midnight.', before: afterNoon);
    pass();
    check(speech.asked).length.equals(1);
    speech.stop();
    pass();
    check(speech.asked.last).equals(('a2', 'Midnight.'));
  });

  run('what the person asks for is read alone', () {
    answer('a1', 'Noon.');
    pass();
    answer(
      'a2',
      'Midnight.',
      before: [
        question,
        _message('a1', text: 'Noon.'),
      ],
    );
    pass();
    speech.readShown(
      messageId: 'a0',
      owner: AnswerOwner.open(container.read, writer: (model: 'heron', transport: null)),
      text: 'Earlier.',
    );
    pass();
    speech.stop();
    pass();
    check(speech.asked.map((asked) => asked.$1)).deepEquals(['a1', 'a0']);
  });

  run('a reading that fails takes what waits with it', () {
    answer('a1', 'Noon.');
    pass();
    answer(
      'a2',
      'Midnight.',
      before: [
        question,
        _message('a1', text: 'Noon.'),
      ],
    );
    pass();
    speech.fails();
    pass();
    check(speech.asked).length.equals(1);
  });

  run('another chat takes nothing along', () {
    answer('a1', 'Noon.');
    pass();
    answer(
      'a2',
      'Midnight.',
      before: [
        question,
        _message('a1', text: 'Noon.'),
      ],
    );
    pass();
    container.read(chatPicksSessionProvider.notifier).newConversation();
    speech.stop();
    pass();
    check(speech.asked).length.equals(1);

    // Nor does an answer that was being written as the chat was left.
    messages.show([question, _message('a3', writing: true)]);
    pass();
    container.read(chatPicksSessionProvider.notifier).newConversation();
    messages.show([_message('b1', text: 'Another chat.')]);
    pass();
    check(speech.asked).length.equals(1);
  });
}
