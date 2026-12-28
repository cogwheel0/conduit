import 'package:conduit/features/chat/services/chat_refusal_notices.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/app_localizations_en.dart';
import 'package:conduit_core/ports/ui_request_port.dart';
import 'package:conduit_core/sync/refused_chat_changes.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

class _Requests extends NullUiRequestPort {
  final said = <String>[];

  @override
  void notify(
    UiNoticeLevel level,
    String message, {
    bool Function()? whileMeant,
    bool foreignWords = false,
  }) => said.add(message);
}

void main() {
  final en = AppLocalizationsEn();
  late _Requests requests;
  late ChatRefusalNotices notices;
  late Object owner;
  BuildContext? screen;

  const quiet = Duration(seconds: 3);

  Future<void> start(WidgetTester tester) async {
    requests = _Requests();
    owner = Object();
    await tester.pumpWidget(
      Localizations(
        locale: const Locale('en'),
        delegates: AppLocalizations.localizationsDelegates,
        child: Builder(
          builder: (context) {
            screen = context;
            return const SizedBox.shrink();
          },
        ),
      ),
    );
    await tester.pump();
    notices = ChatRefusalNotices(
      requests: requests,
      owner: () => owner,
      screen: () => screen,
    );
    addTearDown(notices.dispose);
  }

  testWidgets('one refusal names its chat, a long title cut', (tester) async {
    await start(tester);
    notices.add(ChatRefusal.moved, 'Herons');
    await tester.pump(quiet);
    expect(requests.said, [en.chatMoveRefused('Herons')]);

    notices.add(ChatRefusal.gone, 'Herons and egrets ' * 9);
    await tester.pump(quiet);
    expect(
      requests.said.last,
      en.chatGoneFromServer('Herons and egrets Herons and egrets Her…'),
    );
  });

  testWidgets('ten at the first start are said once', (tester) async {
    await start(tester);
    for (var i = 0; i < 10; i++) {
      const of = [ChatRefusal.changed, ChatRefusal.moved, ChatRefusal.gone];
      notices.add(of[i % of.length], 'Chat $i');
      await tester.pump(const Duration(seconds: 1));
    }
    await tester.pump(quiet);
    expect(requests.said, [en.chatChangesRefused]);
  });

  testWidgets('a folder is named once for its chats, whatever else was '
      'refused', (tester) async {
    await start(tester);
    notices
      ..add(ChatRefusal.folder, 'Reeds')
      ..add(ChatRefusal.changed, 'Herons')
      ..add(ChatRefusal.folder, 'Reeds')
      ..add(ChatRefusal.gone, 'Egrets');
    await tester.pump(quiet);
    expect(requests.said, [
      en.chatFolderRefused('Reeds'),
      en.chatChangesRefused,
    ]);
  });

  for (final (refusals, sentence) in [
    ([ChatRefusal.changed, ChatRefusal.changed], en.chatChangeRefused),
    ([ChatRefusal.moved, ChatRefusal.changed], en.chatChangeRefused),
    ([ChatRefusal.changed, ChatRefusal.gone], en.chatGoneFromServer),
  ]) {
    testWidgets('one chat with ${refusals.map((r) => r.name).join(' and ')} '
        'is named, once', (tester) async {
      await start(tester);
      for (final refusal in refusals) {
        notices.add(refusal, 'Herons');
      }
      await tester.pump(quiet);
      expect(requests.said, [sentence('Herons')]);
    });
  }

  testWidgets('one found in the background is said once the app is back', (
    tester,
  ) async {
    await start(tester);
    final binding = tester.binding;
    addTearDown(
      () => binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed),
    );
    for (final state in [
      AppLifecycleState.inactive,
      AppLifecycleState.hidden,
      AppLifecycleState.paused,
    ]) {
      binding.handleAppLifecycleStateChanged(state);
    }
    notices.add(ChatRefusal.moved, 'Herons');
    await tester.pump(quiet);
    expect(requests.said, isEmpty);

    for (final state in [
      AppLifecycleState.hidden,
      AppLifecycleState.inactive,
      AppLifecycleState.resumed,
    ]) {
      binding.handleAppLifecycleStateChanged(state);
    }
    await tester.pump(quiet);
    expect(requests.said, [en.chatMoveRefused('Herons')]);
  });

  testWidgets('one waits for a screen, and is not said to the next '
      'session', (tester) async {
    await start(tester);
    final shown = screen;
    screen = null;
    notices.add(ChatRefusal.changed, 'Herons');
    await tester.pump(quiet);
    expect(requests.said, isEmpty);
    screen = shown;
    await tester.pump(quiet);
    expect(requests.said, [en.chatChangeRefused('Herons')]);

    notices.add(ChatRefusal.gone, 'Egrets');
    owner = Object();
    await tester.pump(quiet);
    expect(requests.said, hasLength(1));
  });
}
