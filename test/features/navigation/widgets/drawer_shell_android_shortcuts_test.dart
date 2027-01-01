import 'package:conduit/features/artifacts/providers/library_providers.dart';
import 'package:conduit/features/navigation/providers/sidebar_providers.dart';
import 'package:conduit/features/navigation/widgets/drawer_shell_page.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:conduit_core/features/navigation/models/sidebar_navigation_model.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  testWidgets('Android takes Control, names its keys to the system, and '
      'leaves Escape to Back', (tester) async {
    PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.android;
    addTearDown(PlatformUiCapabilities.resetDebugOverrides);
    const channel = MethodChannel('conduit/keyboard_shortcuts');
    final lists = <List<String>>[];
    final messenger = tester.binding.defaultBinaryMessenger
      ..setMockMethodCallHandler(channel, (call) async {
        lists.add([
          for (final row in (call.arguments as List).cast<Map>())
            [
              '${row['title']}:',
              if (row['control'] == true) 'ctrl',
              if (row['shift'] == true) 'shift',
              row['key'],
            ].join(' '),
        ]);
        return null;
      });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          libraryContentProvider.overrideWithValue(LibraryContent.notes),
          appSettingsProvider.overrideWithValue(const AppSettings()),
          sidebarNavigationSnapshotProvider.overrideWithValue(
            SidebarNavigationSnapshot(
              tabs: const [SidebarTabId.chats, SidebarTabId.notes],
              selectedTab: SidebarTabId.chats,
            ),
          ),
          dictationAllowedProvider.overrideWithValue(true),
          voiceCallAllowedProvider.overrideWithValue(false),
        ],
        child: const MaterialApp(
          localizationsDelegates: conduitLocalizationsDelegates,
          home: AppKeyboardShortcuts(
            child: Focus(autofocus: true, child: Text('Content')),
          ),
        ),
      ),
    );
    await tester.pump();

    // No third tab and no voice call here, so neither is named.
    expect(lists.single, [
      'New Chat: ctrl n',
      'Search: ctrl k',
      'Chats: ctrl 1',
      'Notes: ctrl 2',
      'Settings: ctrl ,',
      'Go to Message Field: shift escape',
      'Start or Stop Dictation: ctrl shift l',
    ]);

    final container = ProviderScope.containerOf(
      tester.element(find.text('Content')),
    );
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyK);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pump();
    expect(container.read(sidebarHeaderSearchExpandedProvider), isTrue);

    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    expect(container.read(sidebarHeaderSearchExpandedProvider), isTrue);
  });
}
