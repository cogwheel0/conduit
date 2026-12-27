import 'package:conduit/features/chat/widgets/composer_keys.dart';
import 'package:conduit/features/navigation/providers/sidebar_providers.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:conduit/shared/widgets/sidebar_layout_contract.dart';
import 'package:conduit_core/models/model.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'sidebar_page_test_support.dart';

/// The app's shell on a phone, with taps between the keys: a tap leaves the
/// focus with no control, or takes it from the message box.
void main() {
  late List<String> done;
  late FocusNode box;

  for (final platform in [TargetPlatform.android, TargetPlatform.iOS]) {
    final primary = platform == TargetPlatform.android
        ? LogicalKeyboardKey.controlLeft
        : LogicalKeyboardKey.metaLeft;

    group(platform.name, () {
      Future<void> press(
        WidgetTester tester,
        LogicalKeyboardKey key, {
        required List<LogicalKeyboardKey> holding,
      }) async {
        for (final held in holding) {
          await tester.sendKeyDownEvent(held);
        }
        await tester.sendKeyEvent(key);
        for (final held in holding.reversed) {
          await tester.sendKeyUpEvent(held);
        }
        await tester.pumpAndSettle();
      }

      Future<void> shiftEscape(WidgetTester tester) => press(
        tester,
        LogicalKeyboardKey.escape,
        holding: [LogicalKeyboardKey.shiftLeft],
      );

      Future<void> pump(WidgetTester tester) async {
        PlatformUiCapabilities.debugPlatformOverride = platform;
        addTearDown(PlatformUiCapabilities.resetDebugOverrides);
        tester.view.physicalSize = const Size(400, 800);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        done = [];
        box = FocusNode();
        addTearDown(box.dispose);
        await tester.pumpWidget(
          sidebarTestBuildHarness(
            controllers: SidebarTestSidebarHarnessControllers(),
            shellChat: _Chat(box: box, done: done),
            models: const [Model(id: 'finch', name: 'Finch')],
          ),
        );
        await tester.pumpAndSettle();
      }

      SidebarDrawerController sidebar(WidgetTester tester) =>
          SidebarDrawerControllerScope.maybeOf(
            tester.element(find.byType(_Chat, skipOffstage: false)),
          )!;

      ProviderContainer container(WidgetTester tester) =>
          ProviderScope.containerOf(
            tester.element(find.byType(_Chat, skipOffstage: false)),
            listen: false,
          );

      Future<void> openSidebar(WidgetTester tester) async {
        box.requestFocus();
        await tester.pump();
        sidebar(tester).open();
        await tester.pumpAndSettle();
        expect(sidebar(tester).isOpen, isTrue);
        expect(FocusManager.instance.primaryFocus, isA<FocusScopeNode>());
      }

      testWidgets(
        'Shift-Escape goes from the open sidebar to the message box',
        (tester) async {
          await pump(tester);
          await openSidebar(tester);

          await shiftEscape(tester);
          expect(sidebar(tester).isOpen, isFalse);
          expect(box.hasFocus, isTrue);
        },
      );

      testWidgets('Shift-Escape goes from the search to the message box', (
        tester,
      ) async {
        await pump(tester);
        await press(tester, LogicalKeyboardKey.keyK, holding: [primary]);
        expect(
          container(tester).read(sidebarSearchFieldFocusNodeProvider).hasFocus,
          isTrue,
        );

        await shiftEscape(tester);
        expect(sidebar(tester).isOpen, isFalse);
        expect(box.hasFocus, isTrue);
      });

      testWidgets('a new chat starts from the open sidebar', (tester) async {
        await pump(tester);
        await openSidebar(tester);

        await press(tester, LogicalKeyboardKey.keyN, holding: [primary]);
        expect(sidebar(tester).isOpen, isFalse);
      });

      testWidgets('dictation starts with nothing focused, but not from behind '
          'a dialog', (tester) async {
        await pump(tester);
        // As New Chat leaves it, pressed by a finger.
        final chat = tester.element(find.byType(_Chat));
        Navigator.of(chat, rootNavigator: true).focusNode.requestFocus();
        await tester.pump();
        final dictate = [primary, LogicalKeyboardKey.shiftLeft];

        await press(tester, LogicalKeyboardKey.keyL, holding: dictate);
        expect(done, ['dictate']);

        showDialog<void>(
          context: chat,
          builder: (context) => const Text('Over the shell'),
        ).ignore();
        await tester.pumpAndSettle();
        await press(tester, LogicalKeyboardKey.keyL, holding: dictate);
        expect(done, ['dictate']);
      });
    });
  }
}

/// A chat with a message box that notes what the keys ask of it.
class _Chat extends ConsumerStatefulWidget {
  const _Chat({required this.box, required this.done});

  final FocusNode box;
  final List<String> done;

  @override
  ConsumerState<_Chat> createState() => _ChatState();
}

class _ChatState extends ConsumerState<_Chat> {
  late final ComposerKeysPlace _place;

  @override
  void initState() {
    super.initState();
    _place = ref.read(composerKeysProvider).add((
      onScreen: () => mounted,
      focus: widget.box.requestFocus,
      dictate: () => widget.done.add('dictate'),
      call: () => widget.done.add('call'),
    ));
  }

  @override
  void dispose() {
    _place.leave();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) =>
      Material(child: TextField(focusNode: widget.box));
}
