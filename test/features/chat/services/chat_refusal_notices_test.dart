import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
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

  testWidgets('a few folders are named, each name cut, and many are said as '
      'one', (tester) async {
    await start(tester);
    final long = 'Trip ${'on ' * 40}';
    for (final name in ['Trips', 'Boats', long]) {
      notices.addFolder(name);
    }
    await tester.pump(quiet);
    final lines = requests.said.single.split('\n');
    check(lines).length.equals(3);
    check(lines.take(2)).deepEquals([
      en.folderChangeRefused('Trips'),
      en.folderChangeRefused('Boats'),
    ]);
    check(lines.last.length)
        .isLessThan(en.folderChangeRefused('').length + 41);

    for (var i = 0; i < 4; i++) {
      notices.addFolder('Folder $i');
    }
    await tester.pump(quiet);
    check(requests.said.last).equals(en.folderChangesRefused);
  });

  testWidgets('a folder is said by name, to its own session only', (
    tester,
  ) async {
    await start(tester);
    notices.addFolder('Trips');
    await tester.pump(quiet);
    check(requests.said).deepEquals([en.folderChangeRefused('Trips')]);
    notices.addFolder('Boats');
    owner = Object();
    await tester.pump(quiet);
    check(requests.said).length.equals(1);
  });

  final cases =
      (jsonDecode(
            File(
              'packages/conduit_core/test/fixtures/refused_chat_notices.json',
            ).readAsStringSync(),
          ) as Map<String, dynamic>)['cases']
          as List<dynamic>;
  for (final one in cases.cast<Map<String, dynamic>>()) {
    testWidgets('${one['name']}', (tester) async {
      await start(tester);
      for (final refused in (one['refused'] as List).cast<Map>()) {
        notices.add(
          ChatRefusal.values.byName(refused['refusal'] as String),
          refused['title'] as String,
        );
      }
      await tester.pump(quiet);
      final title = one['title'] as String? ?? en.newChat;
      expect(requests.said, [
        switch (one['says']) {
          'chatChangeRefused' => en.chatChangeRefused(title),
          'chatMoveRefused' => en.chatMoveRefused(title),
          'chatDeleteRefused' => en.chatDeleteRefused(title),
          'chatGoneFromServer' => en.chatGoneFromServer(title),
          _ => en.chatChangesRefused,
        },
      ]);
    });
  }

  testWidgets('ten at the first start are said once', (tester) async {
    await start(tester);
    for (var i = 0; i < 10; i++) {
      notices.add(ChatRefusal.values[i % ChatRefusal.values.length], 'Chat $i');
      await tester.pump(const Duration(seconds: 1));
    }
    await tester.pump(quiet);
    expect(requests.said, [en.chatChangesRefused]);
  });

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
