import 'dart:convert';

import 'package:conduit/features/chat/widgets/made_items.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/services/navigation_service.dart';
import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:conduit_core/features/artifacts/made_item.dart';
import 'package:conduit_core/features/artifacts/made_item_opening.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

const _tides = '0b6f2c1e-6a53-4f0e-8f55-3c1f6f1f7f10';
const _harbour = '1c7a3d2f-7b64-4a1f-9a66-4d2a7a2a8a21';

List<Map<String, dynamic>> _made(String kind, String id, String title) => [
  {
    'type': 'function_call',
    'call_id': 'c-$id',
    'name': 'manage_$kind',
    'tool_id': 'builtin:manage_$kind',
    'arguments': '{"method":"create"}',
  },
  {
    'type': 'function_call_output',
    'call_id': 'c-$id',
    'output': jsonEncode({'status': 'success', 'id': id, 'title': title}),
  },
];

void main() {
  Future<AppLocalizations> pump(
    WidgetTester tester,
    MadeItemOpening opening,
  ) async {
    final router = GoRouter(
      initialLocation: '/chat',
      routes: [
        GoRoute(
          path: '/chat',
          builder: (_, _) => Scaffold(
            body: MadeItems(
              message: ChatMessage(
                id: 'a1',
                role: 'assistant',
                content: '',
                timestamp: DateTime(2026),
                output: [
                  ..._made('note', _tides, 'Tide times'),
                  ..._made('canvas', _harbour, ''),
                ],
              ),
              versionIndex: -1,
            ),
          ),
          routes: [
            GoRoute(
              path: Routes.chatNote,
              name: RouteNames.chatNote,
              builder: (_, state) => Text('note ${state.pathParameters['id']}'),
            ),
          ],
        ),
      ],
    );
    NavigationService.attachRouter(router);
    addTearDown(router.dispose);
    addTearDown(NavigationService.detachRouter);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [madeItemOpeningProvider.overrideWithValue(opening)],
        child: MaterialApp.router(
          theme: AppTheme.light(TweakcnThemes.t3Chat),
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          routerConfig: router,
        ),
      ),
    );
    await tester.pumpAndSettle();
    return AppLocalizations.of(tester.element(find.byType(MadeItems)))!;
  }

  testWidgets(
    'a note opens in Notes, and a canvas at its page in the browser',
    (tester) async {
      final launched = <String>[];
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('plugins.flutter.io/url_launcher'),
        (call) async {
          launched.add((call.arguments as Map)['url'] as String);
          return true;
        },
      );
      final l10n = await pump(
        tester,
        MadeItemOpening(
          notes: true,
          webClient: Uri.parse('https://chat.example.com'),
        ),
      );

      await tester.tap(find.text(l10n.untitled));
      await tester.pumpAndSettle();
      expect(launched, ['https://chat.example.com/canvases/$_harbour']);

      await tester.tap(find.text('Tide times'));
      await tester.pumpAndSettle();
      expect(find.text('note $_tides'), findsOneWidget);
    },
  );

  testWidgets('a canvas that no browser opened says so', (tester) async {
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/url_launcher'),
      (_) async => false,
    );
    final l10n = await pump(
      tester,
      MadeItemOpening(
        notes: true,
        webClient: Uri.parse('https://chat.example.com'),
      ),
    );
    await tester.tap(find.text(l10n.untitled));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(find.text(l10n.artifactNotOpened), findsOneWidget);
    await tester.pumpAndSettle(const Duration(seconds: 5));
  });

  testWidgets('what does not open is a title and no button', (tester) async {
    final l10n = await pump(
      tester,
      const MadeItemOpening(notes: false, webClient: null),
    );
    final semantics = tester.ensureSemantics();

    for (final (title, kind) in [
      ('Tide times', l10n.folderProjectKindNote),
      (l10n.untitled, l10n.madeItemCanvas),
    ]) {
      expect(
        tester.getSemantics(find.bySemanticsLabel('$title, $kind')),
        isSemantics(isButton: false, hasTapAction: false),
      );
    }
    await tester.tap(find.text('Tide times'));
    await tester.pumpAndSettle();
    expect(find.byType(MadeItems), findsOneWidget);
    semantics.dispose();
  });
}
