import 'dart:async';

import 'package:conduit/features/chat/widgets/reads_finished_answers.dart';
import 'package:conduit/platform/native_screens.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/read_aloud/read_finished_answers.dart';
import 'package:conduit_core/features/chat/read_aloud/text_to_speech_controller.dart';
import 'package:conduit_core/features/chat/server_speech/own_speech.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/ports/app_lifecycle.dart';
import 'package:conduit_core/providers/host_ports.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

class _Messages extends ChatMessagesNotifier {
  @override
  List<ChatMessage> build() => const [];

  void show(List<ChatMessage> messages) => state = messages;
}

class _Speech extends TextToSpeechController {
  final asked = <String>[];

  @override
  TextToSpeechState build() => const TextToSpeechState();

  @override
  Future<void> readShown({
    required String messageId,
    required AnswerOwner owner,
    required String text,
  }) async => asked.add(messageId);
}

class _On extends ReadFinishedAnswers {
  @override
  bool build() => true;
}

class _Lifecycle implements AppLifecyclePort {
  @override
  AppLifecyclePhase? current = AppLifecyclePhase.resumed;

  @override
  Stream<AppLifecyclePhase> get changes => _changes.stream;
  final _changes = StreamController<AppLifecyclePhase>.broadcast();
}

ChatMessage _answer(String id, {bool writing = false}) => ChatMessage(
  id: id,
  role: 'assistant',
  content: writing ? '' : 'Noon.',
  timestamp: DateTime.utc(2026, 12, 27),
  isStreaming: writing,
);

void main() {
  testWidgets('answers are read while their chat is on screen in the app in '
      'front, also under a sheet, and not under another page', (tester) async {
    final lifecycle = _Lifecycle();
    final native = ValueNotifier(false);
    addTearDown(native.dispose);
    final navigator = GlobalKey<NavigatorState>();
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          chatMessagesProvider.overrideWith(_Messages.new),
          textToSpeechControllerProvider.overrideWith(_Speech.new),
          voiceSamplesAllowedProvider.overrideWithValue(true),
          readFinishedAnswersProvider.overrideWith(_On.new),
          appLifecycleProvider.overrideWithValue(lifecycle),
          nativeScreenPushedProvider.overrideWithValue(native),
        ],
        child: MaterialApp(
          navigatorKey: navigator,
          home: const ReadsFinishedAnswers(child: Text('Tides')),
        ),
      ),
    );
    final container = ProviderScope.containerOf(
      tester.element(find.text('Tides')),
    );
    final messages = container.read(chatMessagesProvider.notifier) as _Messages;
    final speech =
        container.read(textToSpeechControllerProvider.notifier) as _Speech;
    Future<void> answered(String id) async {
      messages.show([_answer(id, writing: true)]);
      await tester.pump(const Duration(seconds: 1));
      messages.show([_answer(id)]);
      await tester.pump(const Duration(seconds: 1));
    }

    await answered('shown');
    lifecycle.current = AppLifecyclePhase.paused;
    await answered('in the background');
    lifecycle.current = AppLifecyclePhase.inactive;
    await answered('under Control Center');
    lifecycle.current = AppLifecyclePhase.resumed;
    native.value = true;
    await answered('under a native screen');
    native.value = false;

    showModalBottomSheet<void>(
      context: navigator.currentContext!,
      builder: (_) => const Text('A sheet'),
    );
    await tester.pumpAndSettle();
    await answered('under a sheet');
    navigator.currentState!.pop();
    await tester.pumpAndSettle();

    navigator.currentState!.push(
      MaterialPageRoute<void>(builder: (_) => const Text('Settings')),
    );
    await tester.pumpAndSettle();
    await answered('under a page');
    navigator.currentState!.pop();
    await tester.pumpAndSettle();
    await answered('shown again');
    expect(speech.asked, ['shown', 'under a sheet', 'shown again']);
  });
}
