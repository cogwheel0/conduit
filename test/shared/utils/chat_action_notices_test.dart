import 'dart:async';

import 'package:conduit/features/hermes/widgets/hermes_session_tile.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/app_localizations_en.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:conduit/shared/utils/chat_action_notices.dart';
import 'package:conduit/shared/utils/conversation_context_menu.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show isChatStreamingProvider;
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_session.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/primary_account_providers.dart'
    show personInChargeProvider;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

final _en = AppLocalizationsEn();

final class _InCharge extends Notifier<String> {
  @override
  String build() => 'harbour';

  set now(String value) => state = value;
}

final _inCharge = NotifierProvider<_InCharge, String>(_InCharge.new);

final class _Config extends HermesConfigController {
  @override
  HermesConfig build() => _of('harbour');

  static HermesConfig _of(String name) => HermesConfig(
    enabled: true,
    connectionId: name,
    baseUrl: 'https://$name.example',
    apiKey: 'synthetic-key',
  );

  set now(String name) => state = _of(name);
}

final class _NoChat extends ActiveConversationNotifier {
  @override
  Conversation? build() => null;
}

/// The session list, whose next read [list] holds back, and the copies [fork] makes.
final class _Sessions extends HermesSessionsController {
  static Completer<List<HermesSessionSummary>>? list;
  static int forks = 0;

  @override
  Future<List<HermesSessionSummary>> build() async =>
      await list?.future ?? const [];

  @override
  Future<String?> fork(String id) async {
    forks++;
    list = Completer();
    ref.invalidateSelf();
    return 'copy-1';
  }
}

void main() {
  setUp(() {
    _Sessions.list = null;
    _Sessions.forks = 0;
  });

  Future<ProviderContainer> pump(WidgetTester tester, Widget body) async {
    final container = ProviderContainer(
      overrides: [
        personInChargeProvider.overrideWith((ref) => ref.watch(_inCharge)),
        hermesConfigProvider.overrideWith(_Config.new),
        hermesSessionsProvider.overrideWith(_Sessions.new),
        activeConversationProvider.overrideWith(_NoChat.new),
        isChatStreamingProvider.overrideWith((ref) => false),
      ],
    );
    addTearDown(container.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: AppTheme.light(TweakcnThemes.t3Chat),
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: AdaptiveScaffold(body: body),
        ),
      ),
    );
    await tester.pumpAndSettle();
    return container;
  }

  final copying = find.text(_en.chatCopying);

  void switchAccount(ProviderContainer app, String name) =>
      app.read(_inCharge.notifier).now = name;
  void switchConnection(ProviderContainer app, String name) =>
      (app.read(hermesConfigProvider.notifier) as _Config).now = name;

  for (final (what, start, message, switchTo) in [
    (
      'a copy of a chat goes with its account',
      startChatCopy,
      _en.chatCopying,
      switchAccount,
    ),
    (
      'a copy of a Hermes session goes with its connection',
      startHermesSessionCopy,
      _en.chatCopying,
      switchConnection,
    ),
    (
      'an undo in a Hermes session goes with its connection',
      startHermesUndo,
      _en.hermesUndoingLastTurn,
      switchConnection,
    ),
    (
      'a title for a chat goes with its account',
      startChatTitle,
      _en.generatingTitle,
      switchAccount,
    ),
    (
      'a temporary chat being saved goes with its account',
      startChatSave,
      _en.saving,
      switchAccount,
    ),
  ]) {
    testWidgets('what is said of $what, and holds back none of the '
        'next one\'s', (tester) async {
      final said = find.text(message);
      var sent = 0;
      final app = await pump(
        tester,
        Align(
          key: const Key('page'),
          alignment: Alignment.bottomCenter,
          child: TextButton(
            onPressed: () => sent++,
            child: const Text('Send'),
          ),
        ),
      );
      final context = tester.element(find.byKey(const Key('page')));

      // Before anything is said of it.
      final early = start(context, 'same-id');
      expect(early, isNotNull);
      expect(start(context, 'same-id'), isNull, reason: 'a second press');
      final other = start == startChatCopy
          ? startHermesSessionCopy
          : startChatCopy;
      final beside = other(context, 'same-id');
      expect(beside, isNotNull, reason: 'another owner\'s, or something else');
      beside!();
      await tester.pump(const Duration(milliseconds: 200));
      switchTo(app, 'orchard');
      await tester.pump(const Duration(seconds: 2));
      await tester.pumpAndSettle();
      expect(said, findsNothing, reason: 'said to the next one');

      // The next one has a chat of the same id. The answer to the last one's copy
      // ends nothing of it.
      final next = start(context, 'same-id');
      expect(next, isNotNull);
      early!();
      expect(start(context, 'same-id'), isNull);
      await tester.pump(const Duration(seconds: 1));
      await tester.pumpAndSettle();
      expect(said, findsOne);
      // What is at the bottom of the page doesn't wait for it.
      await tester.pump(const Duration(seconds: 1));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Send'));
      expect(sent, 1);

      // While it is said.
      switchTo(app, 'harbour');
      await tester.pumpAndSettle();
      expect(said, findsNothing);
      next!();
      final again = start(context, 'same-id');
      expect(again, isNotNull);
      again!();
      await tester.pumpAndSettle();
    });
  }

  testWidgets('a Fork is under way until the list has the copy', (
    tester,
  ) async {
    await pump(
      tester,
      const HermesSessionTile(
        session: HermesSessionSummary(
          id: 'stored-1',
          title: 'Synthetic picnic',
        ),
      ),
    );
    final fork = tester
        .widget<ConduitContextMenu>(find.byType(ConduitContextMenu))
        .actions
        .singleWhere((action) => action.label == _en.hermesSessionFork);
    final done = fork.onSelected();
    await tester.pump(const Duration(seconds: 1));
    await tester.pumpAndSettle();
    expect(copying, findsOne);
    await fork.onSelected();
    expect(_Sessions.forks, 1);

    _Sessions.list!.complete(const []);
    await done;
    await tester.pumpAndSettle(const Duration(seconds: 1));
    expect(copying, findsNothing);
    expect(find.text(_en.hermesSessionForkFailed), findsNothing);
  });
}
