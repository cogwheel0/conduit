import 'package:checks/checks.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/read_aloud/finished_answer_reading.dart';
import 'package:conduit_core/features/chat/read_aloud/read_finished_answers.dart';
import 'package:conduit_core/features/chat/read_aloud/text_to_speech_controller.dart';
import 'package:conduit_core/features/chat/server_speech/own_speech.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/ports/app_lifecycle.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/host_ports.dart';
import 'package:conduit_core/testing.dart';
import 'package:fake_async/fake_async.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

/// The reader over the app's own transcript: its words are shown as they come
/// ([streamingContentProvider]), and are in the messages only at the end.
class _Speech extends TextToSpeechController {
  final asked = <(String, String)>[];

  @override
  TextToSpeechState build() => const TextToSpeechState();

  @override
  Future<void> readShown({
    required String messageId,
    required AnswerOwner owner,
    required String text,
  }) async => asked.add((messageId, text));
}

class _On extends ReadFinishedAnswers {
  @override
  bool build() => true;
}

/// Tells whether anybody listens to the words.
class _Words extends StreamingContent {
  static bool heard = false;

  @override
  String? build() {
    ref
      ..onAddListener(() => heard = true)
      ..onCancel(() => heard = false);
    return super.build();
  }
}

final _at = DateTime.utc(2026, 12, 28);

ChatMessage _message(String id, {String role = 'assistant'}) => ChatMessage(
  id: id,
  role: role,
  content: role == 'user' ? 'When is high tide?' : '',
  timestamp: _at,
  model: role == 'assistant' ? 'heron' : null,
  isStreaming: role == 'assistant',
);

void main() {
  late ProviderContainer container;
  late FakeAppLifecycle lifecycle;
  late ChatMessagesNotifier messages;
  late _Speech speech;
  late FinishedAnswerReader reader;
  late FakeAsync time;

  void run(String name, void Function() body) => test(name, () {
    fakeAsync((async) {
      time = async;
      _Words.heard = false;
      lifecycle = FakeAppLifecycle();
      container = ProviderContainer(
        overrides: [
          appLifecycleProvider.overrideWithValue(lifecycle),
          apiServiceProvider.overrideWithValue(null),
          socketServiceProvider.overrideWithValue(null),
          streamingContentProvider.overrideWith(_Words.new),
          textToSpeechControllerProvider.overrideWith(_Speech.new),
          readFinishedAnswersProvider.overrideWith(_On.new),
          voiceSamplesAllowedProvider.overrideWithValue(true),
          // A chat opened with its answer half written shows it as ended.
          activeConversationProvider.overrideWithBuild((_, _) => null),
        ],
      );
      messages = container.read(chatMessagesProvider.notifier);
      speech =
          container.read(textToSpeechControllerProvider.notifier) as _Speech;
      reader = FinishedAnswerReader(
        container,
        isInFront: () => lifecycle.current == AppLifecyclePhase.resumed,
      );
      messages.setMessages([_message('q1', role: 'user'), _message('a1')]);
      async.flushMicrotasks();
      check(messages.isMessageStreaming('a1')).isTrue();
      body();
      reader.close();
      container.dispose();
      lifecycle.dispose();
      async.flushTimers();
    });
  });

  void pass([int ms = 500]) => time.elapse(Duration(milliseconds: ms));

  void goesOn(int words, {bool anew = false}) {
    for (var i = 0; i < words; i++) {
      final shown = container.read(streamingContentProvider) ?? '';
      anew
          ? messages.replaceLastMessageContent('$shown wave')
          : messages.appendToMessageById('a1', ' wave');
      pass();
    }
  }

  void leaves() {
    lifecycle.emit(AppLifecyclePhase.paused);
    time.flushMicrotasks();
    reader.noLongerInFront();
  }

  void returns() {
    lifecycle.emit(AppLifecyclePhase.resumed);
    pass(100);
  }

  void ends() {
    messages.finishStreaming();
    pass(1000);
  }

  run('an answer never left is read at its end', () {
    goesOn(4);
    ends();
    check(speech.asked).length.equals(1);
  });

  for (final (how, anew) in [('word by word', false), ('drawn anew', true)]) {
    run('an answer that goes on after the return, $how, is read at its '
        'end', () {
      goesOn(4, anew: anew);
      leaves();
      pass(6000);
      returns();
      goesOn(8, anew: anew);
      check(speech.asked).isEmpty();
      ends();
      check(speech.asked).length.equals(1);
    });
  }

  run('left twice, it is read once', () {
    goesOn(4);
    for (var i = 0; i < 2; i++) {
      leaves();
      goesOn(4);
      returns();
      goesOn(4);
    }
    ends();
    check(speech.asked).length.equals(1);
  });

  run('one that pauses as the connection is taken up again, too', () {
    goesOn(4);
    leaves();
    pass(4000);
    returns();
    final shown = container.read(chatMessagesProvider);
    messages.setMessages([
      shown.first,
      shown.last.copyWith(content: 'wave', isStreaming: false),
    ]);
    pass(1000);
    messages.reconcileDirectStreamingMessageById('a1');
    goesOn(8);
    ends();
    check(speech.asked).length.equals(1);
  });

  for (final (what, wait) in [('at once', 0), ('with its end later', 3000)]) {
    run('one that ended meanwhile is not, its last words told $what', () {
      goesOn(4);
      leaves();
      pass(20000);
      returns();
      messages
        ..appendToLastMessage(' and all')
        ..appendToLastMessage(' the rest.');
      pass(wait);
      ends();
      check(speech.asked).isEmpty();
    });
  }

  run('nor one that only shows a step anew before its last words', () {
    goesOn(4);
    leaves();
    pass(20000);
    returns();
    // The words shown so far go into the messages with it: they are no news.
    messages.setFollowUps('a1', ['And the next one?']);
    pass(1000);
    messages.appendToLastMessage(' and all the rest.');
    ends();
    check(speech.asked).isEmpty();
  });

  run('nor one whose words all came while the app was away', () {
    goesOn(4);
    leaves();
    goesOn(8);
    returns();
    pass(3000);
    ends();
    check(speech.asked).isEmpty();
  });

  run('a comparison that goes on after the return is read, too', () {
    messages.setMessages([
      _message('q1', role: 'user'),
      _message('a1'),
      _message('b1'),
    ]);
    void both(int words) {
      for (var i = 0; i < words; i++) {
        messages
          ..appendToSlotMessage('a1', ' wave')
          ..appendToSlotMessage('b1', ' wave');
        pass();
      }
    }

    both(4);
    leaves();
    both(4);
    returns();
    both(4);
    messages
      ..finishSlotMessage('a1')
      ..finishSlotMessage('b1');
    pass(1000);
    check(speech.asked).length.equals(1);
  });

  run('its words are listened to only from the leaving until it is seen to go '
      'on', () {
    goesOn(4);
    check(_Words.heard).isFalse();
    leaves();
    returns();
    check(_Words.heard).isTrue();
    goesOn(8);
    check(_Words.heard).isFalse();
    leaves();
    ends();
    check(_Words.heard).isFalse();
  });
}
