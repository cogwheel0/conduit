import 'package:checks/checks.dart';
import 'package:conduit/features/chat/providers/text_to_speech_provider.dart';
import 'package:conduit/features/chat/widgets/assistant_message_widget.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

class _InactiveTts extends TextToSpeechController {
  @override
  TextToSpeechState build() => const TextToSpeechState();
}

void main() {
  const thinking = '<think>Is it deep?</think>';
  final copied = <Object?>[];
  setUp(() {
    copied.clear();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, (call) async {
          if (call.method == 'Clipboard.setData') {
            copied.add((call.arguments as Map)['text']);
          }
          return null;
        });
  });
  tearDown(
    () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, null),
  );

  Future<void> show(
    WidgetTester tester,
    String content, {
    List<ChatMessageVersion> versions = const [],
    String Function()? grouped,
  }) async {
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          textToSpeechControllerProvider.overrideWith(_InactiveTts.new),
          streamingHapticsEnabledProvider.overrideWithValue(false),
        ],
        child: MaterialApp(
          theme: AppTheme.light(TweakcnThemes.t3Chat),
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: AssistantMessageWidget(
              message: ChatMessage(
                id: 'pond',
                role: 'assistant',
                content: content,
                timestamp: DateTime.utc(2026),
                versions: versions,
                metadata: const {'responseDone': true},
              ),
              animateOnMount: false,
              resolveGroupedResponseText: grouped,
              onCopy: () {},
              onRegenerate: () {},
              onDelete: () {},
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> openMore(WidgetTester tester) async {
    await tester.tap(
      find.byKey(const ValueKey('assistant-response-overflow-button')),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('an answer with thinking is copied with it from More, one '
      'without has no such entry', (tester) async {
    await show(tester, '${thinking}Measure it.');
    await openMore(tester);
    await tester.tap(find.text('Copy with Thinking'));
    await tester.pumpAndSettle();
    check(copied)
        .deepEquals(['> **Thinking**\n>\n> Is it deep?\n\nMeasure it.']);

    await show(tester, 'Measure it.');
    await openMore(tester);
    check(find.text('Delete').evaluate()).isNotEmpty();
    check(find.text('Copy with Thinking').evaluate()).isEmpty();
  });

  testWidgets('it copies the whole grouped answer, and the version on '
      'screen', (tester) async {
    await show(
      tester,
      'Then the liner.',
      grouped: () => '${thinking}Measure it.\n\nThen the liner.',
      versions: [
        ChatMessageVersion(
          id: 'pond-1',
          content: '<think>A guess.</think>Dig first.',
          timestamp: DateTime.utc(2025),
        ),
      ],
    );
    await openMore(tester);
    await tester.tap(find.text('Copy with Thinking'));
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.chevron_left));
    await tester.pumpAndSettle();
    await openMore(tester);
    await tester.tap(find.text('Copy with Thinking'));
    await tester.pumpAndSettle();
    check(copied).deepEquals([
      '> **Thinking**\n>\n> Is it deep?\n\nMeasure it.\n\nThen the liner.',
      '> **Thinking**\n>\n> A guess.\n\nDig first.',
    ]);
  });
}
