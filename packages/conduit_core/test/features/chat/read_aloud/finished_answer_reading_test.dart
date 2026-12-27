import 'package:checks/checks.dart';
import 'package:conduit_core/features/chat/composer/composer_draft_binding.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/read_aloud/finished_answer_reading.dart';
import 'package:conduit_core/features/chat/read_aloud/read_finished_answers.dart';
import 'package:conduit_core/features/chat/read_aloud/text_to_speech_controller.dart';
import 'package:conduit_core/features/chat/server_speech/own_speech.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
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
}) => ChatMessage(
  id: id,
  role: role,
  content: text,
  timestamp: _at,
  model: 'heron',
  isStreaming: writing,
  error: error,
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
    state = TextToSpeechState(
      status: TtsPlaybackStatus.speaking,
      activeMessageId: messageId,
    );
  }

  @override
  Future<void> stop() async => state = const TextToSpeechState();

  void fails() =>
      state = const TextToSpeechState(status: TtsPlaybackStatus.error);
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
          readFinishedAnswersProvider.overrideWith(_Switch.new),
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
    answer(
      'a2',
      'Noo',
      meanwhile: container.read(finishedAnswerReadersProvider).answerStopped,
    );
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
      owner: AnswerOwner.open(container.read, model: 'heron'),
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
