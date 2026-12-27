import 'dart:async';

import 'package:conduit/features/chat/providers/text_to_speech_provider.dart';
import 'package:conduit/features/chat/widgets/assistant_message_widget.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/server_speech/own_speech.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  testWidgets('Read Aloud says which version of an answer is shown', (
    tester,
  ) async {
    final read = <(String, String, String)>[];
    final work = _Inline();
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          textToSpeechControllerProvider.overrideWith(() => _Speech(read)),
          workerManagerProvider.overrideWithValue(work),
          openWebUiAuthSessionEpochProvider.overrideWith(
            (ref) => ref.watch(_session),
          ),
          isChatStreamingProvider.overrideWithValue(false),
        ],
        child: MaterialApp(
          theme: AppTheme.light(TweakcnThemes.t3Chat),
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: AssistantMessageWidget(
              message: ChatMessage(
                id: 'answer',
                role: 'assistant',
                content: 'Three herons.',
                model: 'newer-model',
                timestamp: DateTime(2026),
                versions: [
                  ChatMessageVersion(
                    // Written again, an answer keeps its id.
                    id: 'answer',
                    model: 'older-model',
                    content: 'Two herons.',
                    timestamp: DateTime(2026),
                  ),
                ],
              ),
              isStreaming: false,
              showFollowUps: false,
              animateOnMount: false,
              onCopy: () {},
              onRegenerate: () {},
              onDelete: () {},
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.volume_up_outlined));
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel('Prev'));
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.volume_up_outlined));
    await tester.pumpAndSettle();
    expect(read, [
      ('answer', 'newer-model', 'Three herons.'),
      ('answer', 'older-model', 'Two herons.'),
    ]);

    // The words take a while: whose they are is told as it is pressed.
    final container = ProviderScope.containerOf(
      tester.element(find.byType(AssistantMessageWidget)),
    );
    final ready = work.ready = Completer<void>();
    await tester.tap(find.bySemanticsLabel('Next'));
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.volume_up_outlined));
    await tester.pump();
    container.read(_session.notifier).next();
    ready.complete();
    await tester.pumpAndSettle();
    expect(read, hasLength(3));
    expect(owners.last.isCurrent(container.read), isFalse);
  });
}

/// Whose each reading was.
final owners = <AnswerOwner>[];

/// The session in charge.
final _session = NotifierProvider<_Session, Object>(_Session.new);

class _Session extends Notifier<Object> {
  @override
  Object build() => Object();
  void next() => state = Object();
}

class _Speech extends TextToSpeechController {
  _Speech(this.read);

  final List<(String, String, String)> read;

  @override
  TextToSpeechState build() =>
      const TextToSpeechState(initialized: true, available: true);

  @override
  Future<void> readShown({
    required String messageId,
    required AnswerOwner owner,
    required String text,
  }) async {
    read.add((messageId, owner.model!, text));
    owners.add(owner);
  }
}

/// Runs its tasks at once.
class _Inline extends WorkerManager {
  _Inline() : super(maxConcurrentTasks: 1);

  Completer<void>? ready;

  @override
  Future<R> schedule<Q, R>(
    WorkerTask<Q, R> callback,
    Q message, {
    String? debugLabel,
  }) async {
    await ready?.future;
    return callback(message);
  }
}
