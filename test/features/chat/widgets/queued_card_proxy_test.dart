import 'package:checks/checks.dart';
import 'package:conduit/features/chat/widgets/assistant_message_widget.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit_core/auth/proxy_sign_in_needed.dart';
import 'package:conduit_core/features/chat/providers/queued_completion_provider.dart';
import 'package:conduit_core/features/chat/read_aloud/text_to_speech_controller.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

final class _Asks extends Notifier<bool> {
  @override
  bool build() => true;

  void letThrough() => state = false;
}

/// The account's proxy was there from the start, or put there later.
final class _Later extends Notifier<bool> {
  @override
  bool build() => false;

  void put() => state = true;
}

final _later = NotifierProvider<_Later, bool>(_Later.new);

class _Silent extends TextToSpeechController {
  @override
  TextToSpeechState build() => const TextToSpeechState();
}

final _asks = NotifierProvider<_Asks, bool>(_Asks.new);

void main() {
  testWidgets('while the proxy asks for its sign-in, a waiting answer says so '
      'and offers that in place of Retry, which could not reach the server', (
    tester,
  ) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          textToSpeechControllerProvider.overrideWith(_Silent.new),
          proxySignInNeededProvider.overrideWithBuild(
            (ref, _) => ref.watch(_asks) ? 'server' : null,
          ),
          activeServerProvider.overrideWith(
            (ref) async => ServerConfig(
              id: 'server',
              name: 'Harbour',
              url: 'https://harbour.example',
              customHeaders: {
                if (!ref.watch(_later)) 'Cookie': 'proxy_session=expired',
              },
            ),
          ),
          queuedCompletionInfoForMessageProvider('a1').overrideWith(
            (ref) => Stream<QueuedCompletionInfo?>.value(
              const QueuedCompletionInfo(
                databaseOwner: Object(),
                seq: 42,
                chatId: 'chat-1',
                scopedChatId: 'chat-1',
                assistantMessageId: 'a1',
                phase: QueuedCompletionPhase.pending,
                isOffline: true,
                lastError: 'offline',
              ),
            ),
          ),
        ],
        child: MaterialApp(
          theme: AppTheme.light(TweakcnThemes.t3Chat),
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: AssistantMessageWidget(
              message: ChatMessage(
                id: 'a1',
                role: 'assistant',
                content: '',
                timestamp: DateTime(2026),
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
    await tester.pump();
    int shown(String text) => find.text(text).evaluate().length;

    check(shown('Queued for Sending')).equals(1);
    check(shown('Your proxy sign-in has ended.')).equals(1);
    check(shown('Sign In to Proxy Again')).equals(1);
    check(shown('Cancel')).equals(1);
    check(shown('Retry')).equals(0);

    final container = ProviderScope.containerOf(
      tester.element(find.byType(AssistantMessageWidget)),
    );
    container.read(_later.notifier).put();
    await tester.pump();
    await tester.pump();
    check(shown('This server requires proxy authentication')).equals(1);
    check(shown('Authenticate')).equals(1);
    check(shown('Your proxy sign-in has ended.')).equals(0);
    check(shown('Sign In to Proxy Again')).equals(0);
    check(shown('Retry')).equals(0);

    container.read(_asks.notifier).letThrough();
    await tester.pump();
    check(shown('Queued Offline')).equals(1);
    check(shown('Authenticate')).equals(0);
    check(shown('Retry')).equals(1);
  });
}
