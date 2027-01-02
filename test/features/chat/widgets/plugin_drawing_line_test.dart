import 'package:checks/checks.dart';
import 'package:conduit/features/chat/providers/text_to_speech_provider.dart';
import 'package:conduit/features/chat/widgets/assistant_message_widget.dart';
import 'package:conduit/features/chat/widgets/plugin_drawing_line.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/app_localizations_en.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:conduit/shared/widgets/web_content_embed.dart';
import 'package:conduit_core/conduit_core.dart' show OpenExternalUrlPort;
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/host_ports.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

final class _Tts extends TextToSpeechController {
  @override
  TextToSpeechState build() => const TextToSpeechState();
}

final class _Chat extends ActiveConversationNotifier {
  _Chat(this.id);

  final String id;

  @override
  Conversation? build() => Conversation(
    id: id,
    title: 'Tides',
    createdAt: DateTime.utc(2026),
    updatedAt: DateTime.utc(2026),
  );
}

final class _Browser implements OpenExternalUrlPort {
  final opened = <String>[];

  @override
  Future<bool> open(Uri url) async {
    opened.add('$url');
    return true;
  }
}

void main() {
  const answer =
      'Before.\n\n@@@VIZ-START\n<style>p { color: red }</style>\n<svg></svg>\n'
      '@@@VIZ-END\n\nAfter.';
  const page = '<html data-iv-build="2.2.6"><script>"@@@VIZ-START"</script>';
  final l10n = AppLocalizationsEn();

  Widget app(Widget body, {List<Override> overrides = const []}) =>
      ProviderScope(
        overrides: [
          textToSpeechControllerProvider.overrideWith(_Tts.new),
          streamingHapticsEnabledProvider.overrideWithValue(false),
          ...overrides,
        ],
        child: MaterialApp(
          theme: AppTheme.light(TweakcnThemes.t3Chat),
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(body: body),
        ),
      );

  Future<void> showAnswer(
    WidgetTester tester,
    String content, {
    bool streaming = false,
  }) async {
    await tester.pumpWidget(
      app(
        AssistantMessageWidget(
          message: ChatMessage(
            id: 'a1',
            role: 'assistant',
            content: content,
            timestamp: DateTime.utc(2026),
            isStreaming: streaming,
            embeds: const [
              {'src': page},
            ],
            metadata: {'responseDone': !streaming},
          ),
          isStreaming: streaming,
          animateOnMount: false,
          onCopy: () {},
          onRegenerate: () {},
          onDelete: () {},
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
  }

  Future<_Browser> showLine(WidgetTester tester, {required String chat}) async {
    final browser = _Browser();
    await tester.pumpWidget(
      app(
        const PluginDrawingLine(),
        overrides: [
          apiServiceProvider.overrideWithValue(null),
          activeServerProvider.overrideWith(
            (ref) async => const ServerConfig(
              id: 's1',
              name: 'Glaze',
              url: 'https://glaze.example.org',
            ),
          ),
          activeConversationProvider.overrideWith(() => _Chat(chat)),
          openExternalUrlProvider.overrideWithValue(browser),
        ],
      ),
    );
    await tester.pumpAndSettle();
    return browser;
  }

  void showsNoSource() {
    for (final part in ['VIZ', 'color: red', '<svg>']) {
      check(
        because: part,
        find.textContaining(part, findRichText: true).evaluate(),
      ).isEmpty();
    }
  }

  testWidgets('a line stands for the drawing, its source and its empty page '
      'are not there', (tester) async {
    await showAnswer(tester, answer);
    showsNoSource();
    check(find.byType(WebContentEmbed).evaluate()).isEmpty();
    for (final words in ['Before.', 'After.', l10n.pluginDrawingNotShown]) {
      check(
        because: words,
        find.textContaining(words, findRichText: true).evaluate(),
      ).isNotEmpty();
    }
  });

  testWidgets('it stands there while the drawing is still written', (
    tester,
  ) async {
    await showAnswer(
      tester,
      answer.substring(0, answer.indexOf('<svg>')),
      streaming: true,
    );
    showsNoSource();
    check(find.byType(PluginDrawingLine).evaluate()).length.equals(1);
  });

  testWidgets('it opens the chat in the browser', (tester) async {
    final browser = await showLine(tester, chat: 'chat-9');
    await tester.tap(find.text(l10n.videoOpenInBrowser));
    await tester.pumpAndSettle();
    check(browser.opened).deepEquals(['https://glaze.example.org/c/chat-9']);
  });

  testWidgets('a temporary chat has no page to open', (tester) async {
    await showLine(tester, chat: 'local:chat-9');
    check(find.text(l10n.pluginDrawingNotShown).evaluate()).length.equals(1);
    check(find.text(l10n.videoOpenInBrowser).evaluate()).isEmpty();
  });
}
