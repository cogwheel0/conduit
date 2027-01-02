import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit/core/services/native_sheet_cover.dart';
import 'package:conduit/platform/notice_time.dart';
import 'package:conduit/platform/touch_exploration.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:flutter/rendering.dart' show RenderParagraph, SemanticsAction;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// The workspace editors keep the root navigator's context to report a save
/// after their page may be gone. That context sits above the navigator's
/// overlay, so the iOS banner threw "No Overlay widget found" and a prompt
/// the server had saved was reported as "Couldn't save".
void main() {
  setUp(() {
    PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.iOS;
    PlatformUiCapabilities.debugIOSMajorVersionOverride = 26;
    PlatformUiCapabilities.debugNativeIOS26Override = true;
  });

  tearDown(PlatformUiCapabilities.resetDebugOverrides);

  testWidgets('an iOS banner shows from a root navigator context', (
    tester,
  ) async {
    final navigatorKey = GlobalKey<NavigatorState>();
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: navigatorKey,
        home: const Scaffold(body: SizedBox.expand()),
      ),
    );

    AdaptiveSnackBar.show(
      navigatorKey.currentContext!,
      message: 'Prompt saved',
      type: AdaptiveSnackBarType.success,
    );
    await tester.pump();

    check(tester.takeException()).isNull();
    check(find.text('Prompt saved').evaluate()).isNotEmpty();

    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
  });

  testWidgets('an Android notice with an action leaves by itself', (
    tester,
  ) async {
    PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.android;
    await tester.pumpWidget(
      const MaterialApp(home: Scaffold(body: SizedBox.expand())),
    );
    AdaptiveSnackBar.show(
      tester.element(find.byType(SizedBox).first),
      message: 'Draft not saved',
      action: 'Retry',
    );
    await tester.pumpAndSettle();
    check(find.text('Draft not saved').evaluate()).isNotEmpty();
    check(find.byTooltip('Close').evaluate()).isEmpty();

    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
    check(find.text('Draft not saved').evaluate()).isEmpty();
  });

  for (final platform in [TargetPlatform.android, TargetPlatform.iOS]) {
    testWidgets(
      'on ${platform.name}, the action of a notice does nothing once it '
      'means nothing any more',
      (tester) async {
        PlatformUiCapabilities.debugPlatformOverride = platform;
        await tester.pumpWidget(
          const MaterialApp(home: Scaffold(body: SizedBox.expand())),
        );
        for (final stillMeant in [true, false]) {
          var meant = true;
          var pressed = 0;
          AdaptiveSnackBar.show(
            tester.element(find.byType(SizedBox).first),
            message: 'Channel not saved',
            action: 'Edit Channel',
            onActionPressed: () => pressed++,
            whileMeant: () => meant,
          );
          await tester.pumpAndSettle();
          meant = stillMeant;
          await tester.tap(find.text('Edit Channel'));
          await tester.pumpAndSettle();
          check(pressed).equals(stillMeant ? 1 : 0);
          expect(find.text('Channel not saved'), findsNothing);
        }
      },
    );

    testWidgets('on ${platform.name}, a notice with an action goes as soon as it '
        'means nothing any more', (tester) async {
      PlatformUiCapabilities.debugPlatformOverride = platform;
      await tester.pumpWidget(
        const MaterialApp(home: Scaffold(body: SizedBox.expand())),
      );
      var meant = true;
      AdaptiveSnackBar.show(
        tester.element(find.byType(SizedBox).first),
        message: 'Channel not saved',
        action: 'Edit Channel',
        whileMeant: () => meant,
      );
      await tester.pumpAndSettle();
      await tester.pump(const Duration(seconds: 1));
      expect(find.text('Channel not saved'), findsOneWidget);
      meant = false;
      // Whatever else changes on screen.
      for (var i = 0; i < 2; i++) {
        tester.binding.scheduleFrame();
        await tester.pump();
      }
      expect(find.text('Channel not saved'), findsNothing);
    });
  }

  testWidgets('with a screen reader, an Android notice with an action stays until '
      'its Close is pressed, which leaves what it covered', (tester) async {
    PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.android;
    tester.view.physicalSize = const Size(320, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final dispatcher = tester.platformDispatcher
      ..accessibilityFeaturesTestValue = const FakeAccessibilityFeatures(
        accessibleNavigation: true,
      )
      ..textScaleFactorTestValue = 2;
    addTearDown(dispatcher.clearAllTestValues);
    var sent = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Align(
            alignment: Alignment.bottomCenter,
            child: TextButton(onPressed: () => sent++, child: const Text('Send')),
          ),
        ),
      ),
    );
    final page = tester.element(find.text('Send'));
    AdaptiveSnackBar.show(page, message: 'The answer is ready.', action: 'View');
    await tester.pumpAndSettle();
    await tester.pump(const Duration(minutes: 1));
    check(find.text('The answer is ready.').evaluate()).isNotEmpty();
    check(find.text('Send').hitTestable().evaluate()).isEmpty();
    check(find.text('View').hitTestable().evaluate()).isNotEmpty();

    await tester.tap(find.byTooltip('Close'));
    await tester.pumpAndSettle();
    check(find.text('The answer is ready.').evaluate()).isEmpty();
    await tester.tap(find.text('Send'));
    check(sent).equals(1);
  });

  for (final how in ['means nothing any more', 'is pressed', 'is taken away']) {
    testWidgets('an Android notice that $how, and is taken away in the same '
        'moment, does not take the next one along', (tester) async {
      PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.android;
      // Material takes a notice away at once then.
      tester.platformDispatcher.accessibilityFeaturesTestValue =
          const FakeAccessibilityFeatures(accessibleNavigation: true);
      addTearDown(
        tester.platformDispatcher.clearAccessibilityFeaturesTestValue,
      );
      await tester.pumpWidget(
        const MaterialApp(home: Scaffold(body: SizedBox.expand())),
      );
      final page = tester.element(find.byType(SizedBox).first);
      var meant = true;
      late final ShownNotice first;
      first = AdaptiveSnackBar.show(
        page,
        message: 'The first',
        action: 'Retry',
        whileMeant: () => meant,
        onActionPressed: () => scheduleMicrotask(first.call),
      );
      final next = AdaptiveSnackBar.show(page, message: 'The next', action: 'View');
      await tester.pumpAndSettle();
      expect(find.text('The first'), findsOneWidget);
      switch (how) {
        case 'means nothing any more':
          meant = false;
          tester.binding
            ..addPostFrameCallback((_) => first())
            ..scheduleFrame();
        case 'is pressed':
          await tester.tap(find.text('Retry'));
        default:
          first();
          first();
      }
      await tester.pumpAndSettle();
      expect(find.text('The first'), findsNothing);
      expect(find.text('The next'), findsOneWidget);
      next();
      await tester.pumpAndSettle();
      expect(find.text('The next'), findsNothing);
    });
  }

  for (final action in ['Retry', null]) {
    testWidgets('an Android notice ${action == null ? 'without' : 'with'} a button that '
        'goes by itself ${action == null ? 'moves nothing' : 'leaves what is at the '
                  'bottom of the page free meanwhile'}', (tester) async {
      PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.android;
      await tester.pumpWidget(
        const MaterialApp(
          home: AdaptiveScaffold(
            body: Align(alignment: Alignment.bottomCenter, child: Text('Send')),
          ),
        ),
      );
      final send = find.text('Send');
      final before = tester.getRect(send);
      AdaptiveSnackBar.show(
        tester.element(send),
        message: 'Not shared.',
        action: action,
      );
      await tester.pumpAndSettle();
      final notice = tester.getRect(find.byType(SnackBar));
      if (action == null) {
        check(tester.getRect(send)).equals(before);
      } else {
        check(tester.getRect(send).bottom).isLessOrEqual(notice.top);
      }
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
      expect(find.byType(SnackBar), findsNothing);
      check(tester.getRect(send)).equals(before);
    });
  }

  for (final (who, explores, resizes) in [
    ('a screen reader', true, true),
    ('switches', false, true),
    // As on the chat page, which keeps its message box above the keyboard itself.
    ('a screen reader', true, false),
  ]) {
    testWidgets('with $who, an Android notice that stays leaves what is at the '
        'bottom of the page free, also with the keyboard up'
        '${resizes ? '' : ', on a page that makes room for it itself'}', (
      tester,
    ) async {
      PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.android;
      tester.view.physicalSize = const Size(320, 640);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      tester.platformDispatcher.textScaleFactorTestValue = 2;
      addTearDown(tester.platformDispatcher.clearAllTestValues);
      touchExploration.value = explores;
      addTearDown(() => touchExploration.value = null);
      debugSetNoticeTime((untilClosed: !explores, atLeast: Duration.zero));
      addTearDown(debugSetNoticeTime);
      var sent = 0;
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(
            snackBarTheme: const SnackBarThemeData(
              behavior: SnackBarBehavior.floating,
            ),
          ),
          home: AdaptiveScaffold(
            resizeToAvoidBottomInset: resizes,
            body: Builder(
              builder: (context) => Padding(
                padding: MediaQuery.viewInsetsOf(context),
                child: Align(
                  alignment: Alignment.bottomCenter,
                  child: TextButton(
                    onPressed: () => sent++,
                    child: const Text('Send'),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      final send = find.text('Send');
      final before = tester.getRect(send);
      AdaptiveSnackBar.show(
        tester.element(send),
        message: 'The answer is ready.',
        action: 'View',
      );
      AdaptiveSnackBar.show(
        tester.element(send),
        message: 'Not shared.',
        action: 'Retry',
      );
      await tester.pumpAndSettle();
      await tester.tap(send);
      check(sent).equals(1);
      check(find.text('View').hitTestable().evaluate()).isNotEmpty();
      await tester.tap(find.byTooltip('Close'));
      await tester.pumpAndSettle();
      check(find.text('Retry').hitTestable().evaluate()).isNotEmpty();

      tester.view.viewInsets = const FakeViewPadding(bottom: 200);
      await tester.pumpAndSettle();
      await tester.tap(send);
      check(sent).equals(2);
      final notice = tester.getRect(
        find
            .descendant(
              of: find.byType(SnackBar),
              matching: find.byType(Material),
            )
            .first,
      );
      check(notice.bottom).isLessOrEqual(440);
      // Its margin is all there is between the two.
      final box = tester.getRect(find.widgetWithText(TextButton, 'Send'));
      check(notice.top - box.bottom).isCloseTo(5, 1);
      tester.view.viewInsets = FakeViewPadding.zero;
      await tester.pumpAndSettle();

      await tester.tap(find.byTooltip('Close'));
      await tester.pumpAndSettle();
      check(tester.getRect(send)).equals(before);
    });
  }

  for (final resizes in [true, false]) {
    testWidgets('an Android notice that stands while something is under way '
        'leaves what is at the bottom of the page free, and moves nothing for a '
        'moment${resizes ? '' : ', on a page that makes room for it itself'}', (
      tester,
    ) async {
      PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.android;
      tester.view.physicalSize = const Size(320, 640);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      var sent = 0;
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(
            snackBarTheme: const SnackBarThemeData(
              behavior: SnackBarBehavior.floating,
            ),
          ),
          home: AdaptiveScaffold(
            resizeToAvoidBottomInset: resizes,
            body: Builder(
              builder: (context) => Padding(
                padding: MediaQuery.viewInsetsOf(context),
                child: Align(
                  alignment: Alignment.bottomCenter,
                  child: TextButton(
                    onPressed: () => sent++,
                    child: const Text('Send'),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      final send = find.text('Send');
      final before = tester.getRect(send);
      ShownNotice start() => AdaptiveSnackBar.show(
        tester.element(send),
        message: 'Undoing…',
        duration: const Duration(minutes: 5),
        untilDone: true,
      );
      Future<void> wait(int ms) async {
        for (var i = 0; i < ms; i += 50) {
          await tester.pump(const Duration(milliseconds: 50));
        }
      }

      // Done soon after it came: nothing has moved.
      var done = start();
      await wait(600);
      check(find.text('Undoing…').evaluate()).isNotEmpty();
      done();
      for (var i = 0; i < 40; i++) {
        await wait(50);
        check(tester.getRect(send)).equals(before);
      }

      done = start();
      await wait(2000);
      await tester.tap(send);
      check(sent).equals(1);
      tester.view.viewInsets = const FakeViewPadding(bottom: 200);
      await wait(500);
      await tester.tap(send);
      check(sent).equals(2);
      check(find.text('Undoing…').hitTestable().evaluate()).isNotEmpty();
      tester.view.viewInsets = FakeViewPadding.zero;
      await wait(3000);
      check(find.text('Undoing…').evaluate()).isNotEmpty();
      await tester.tap(send);
      check(sent).equals(3);
      done();
      await wait(1000);
      check(tester.getRect(send)).equals(before);

      // Done just after the room was made: that is not gone again at once.
      done = start();
      await wait(1300);
      check(tester.getRect(send).top).isLessThan(before.top);
      done();
      await wait(650);
      check(find.text('Undoing…').evaluate()).isEmpty();
      check(tester.getRect(send).top).isLessThan(before.top);
      await wait(1000);
      check(tester.getRect(send)).equals(before);

      // The page goes while it keeps that room: nothing is left running.
      start();
      await wait(1300);
      check(tester.getRect(send).top).isLessThan(before.top);
      await tester.pumpWidget(const SizedBox());
    });
  }

  testWidgets('for another app that looks at the window, an Android notice with '
      'an action goes by itself', (tester) async {
    PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.android;
    touchExploration.value = false;
    addTearDown(() => touchExploration.value = null);
    tester.platformDispatcher.accessibilityFeaturesTestValue =
        const FakeAccessibilityFeatures(accessibleNavigation: true);
    addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
    await tester.pumpWidget(
      const MaterialApp(home: Scaffold(body: SizedBox.expand())),
    );
    final page = tester.element(find.byType(SizedBox).first);
    AdaptiveSnackBar.show(page, message: 'The answer is ready.', action: 'View');
    await tester.pumpAndSettle();
    check(find.text('View').evaluate()).isNotEmpty();
    check(find.byTooltip('Close').evaluate()).isEmpty();

    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
    check(find.text('The answer is ready.').evaluate()).isEmpty();
  });

  for (final (whose, time, stays, action) in [
    (
      'for switches, one with an action stays until it is closed',
      (untilClosed: true, atLeast: Duration.zero),
      const Duration(minutes: 1),
      'View',
    ),
    (
      'with ten seconds to take action, one with an action has them',
      (untilClosed: false, atLeast: const Duration(seconds: 10)),
      const Duration(seconds: 9),
      'View',
    ),
    (
      'one without an action keeps its own time',
      (untilClosed: true, atLeast: const Duration(seconds: 10)),
      const Duration(seconds: 3),
      null,
    ),
  ]) {
    testWidgets('Android notices: $whose', (tester) async {
      PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.android;
      touchExploration.value = false;
      addTearDown(() => touchExploration.value = null);
      debugSetNoticeTime(time);
      addTearDown(debugSetNoticeTime);
      await tester.pumpWidget(
        const MaterialApp(home: Scaffold(body: SizedBox.expand())),
      );
      final page = tester.element(find.byType(SizedBox).first);
      AdaptiveSnackBar.show(page, message: 'It is ready.', action: action);
      await tester.pumpAndSettle();
      final closes = time.untilClosed && action != null;
      check(find.byTooltip('Close').evaluate()).length.equals(closes ? 1 : 0);
      await tester.pump(stays);
      await tester.pumpAndSettle();
      check(find.text('It is ready.').evaluate()).isNotEmpty();

      if (closes) await tester.tap(find.byTooltip('Close'));
      await tester.pump(const Duration(seconds: 2));
      await tester.pumpAndSettle();
      check(find.text('It is ready.').evaluate()).isEmpty();
    });
  }

  for (final (platform, sheet) in [
    (TargetPlatform.android, false),
    (TargetPlatform.android, true),
    (TargetPlatform.iOS, false),
  ]) {
    testWidgets('a notice held to three lines says no more than it shows '
        '(${platform.name}${sheet ? ', over a sheet' : ''})', (tester) async {
      PlatformUiCapabilities.debugPlatformOverride = platform;
      tester.view
        ..devicePixelRatio = 1
        ..physicalSize = const Size(320, 568);
      addTearDown(tester.view.reset);
      final semantics = tester.ensureSemantics();
      await tester.pumpWidget(
        const MaterialApp(home: Scaffold(body: SizedBox.expand())),
      );
      final page = tester.element(find.byType(SizedBox).first);
      if (sheet) {
        showModalBottomSheet<void>(
          context: page,
          builder: (_) => const SizedBox(height: 300),
        ).ignore();
        await tester.pumpAndSettle();
      }
      final long =
          'Herons on the shore: ${'they wade slowly at dusk ' * 12}end';
      for (final message in [long, 'Short']) {
        AdaptiveSnackBar.show(
          page,
          message: message,
          action: 'View',
          maxLines: 3,
        );
        await tester.pump();
        await tester.pump(const Duration(seconds: 1));

        final start = message.substring(0, 5);
        final shown = find.textContaining(start);
        final text = tester.widget<Text>(shown).data!;
        final paragraph = tester.renderObject<RenderParagraph>(
          find.descendant(of: shown, matching: find.byType(RichText)),
        );
        check(paragraph.didExceedMaxLines).isFalse();
        check(find.semantics.byLabel(RegExp('^${RegExp.escape(text)}')))
            .has((f) => f.evaluate().length, 'spoken')
            .equals(1);
        if (message == long) {
          check(text).endsWith('…');
          check(text.length).isLessThan(long.length);
          final oneLine = paragraph.getFullHeightForCaret(
            const TextPosition(offset: 0),
          );
          check(paragraph.size.height).isGreaterThan(oneLine * 2);
          check(paragraph.size.height).isLessThan(oneLine * 3.5);
          check(find.semantics.byLabel(RegExp('end')))
              .has((f) => f.evaluate().length, 'the rest')
              .equals(0);
        } else {
          check(text).equals('Short');
        }
        await tester.pump(const Duration(seconds: 5));
        await tester.pumpAndSettle();
      }
      semantics.dispose();
    });
  }

  testWidgets('on Android, a notice that means nothing any more goes alone, '
      'though two scaffolds draw it', (tester) async {
    PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.android;
    await tester.pumpWidget(
      const MaterialApp(
        home: Row(
          children: [
            Expanded(child: Scaffold(body: SizedBox.expand())),
            Expanded(child: Scaffold(body: SizedBox.expand())),
          ],
        ),
      ),
    );
    final page = tester.element(find.byType(Row).first);
    AdaptiveSnackBar.show(page, message: 'Not sent', whileMeant: () => false);
    AdaptiveSnackBar.show(page, message: 'Lost', whileMeant: () => true);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    check(find.text('Lost').evaluate()).length.equals(2);
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
  });

  testWidgets('on Android, a notice that means nothing any more as its turn '
      'comes is not shown, and the next one is', (tester) async {
    PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.android;
    await tester.pumpWidget(
      const MaterialApp(home: Scaffold(body: SizedBox.expand())),
    );
    final page = tester.element(find.byType(SizedBox).first);
    var meant = true;
    AdaptiveSnackBar.show(page, message: 'Copied');
    AdaptiveSnackBar.show(page, message: 'Not sent', whileMeant: () => meant);
    AdaptiveSnackBar.show(page, message: 'Lost', whileMeant: () => true);
    await tester.pump();
    meant = false;
    var seen = 0.0;
    for (var frame = 0; frame < 70; frame++) {
      await tester.pump(const Duration(milliseconds: 100));
      if (find.text('Lost').evaluate().isNotEmpty) break;
      if (find.byType(SnackBar).evaluate().isNotEmpty &&
          find.text('Not sent').evaluate().isNotEmpty) {
        final box = tester.getRect(find.byType(SnackBar));
        seen = box.height > seen ? box.height : seen;
      }
    }
    check(find.text('Lost').evaluate()).isNotEmpty();
    check(seen).equals(0);
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
  });

  for (final platform in [TargetPlatform.android, TargetPlatform.iOS]) {
    testWidgets('on ${platform.name}, a notice is there from its turn in the '
        'queue until it has gone, by itself or taken away', (tester) async {
      PlatformUiCapabilities.debugPlatformOverride = platform;
      PlatformUiCapabilities.debugIOSMajorVersionOverride = 18;
      PlatformUiCapabilities.debugNativeIOS26Override = false;
      await tester.pumpWidget(
        const MaterialApp(home: Scaffold(body: SizedBox.expand())),
      );
      final page = tester.element(find.byType(SizedBox).first);
      final [first, second, third] = [
        for (final message in ['Lost', 'Not sent', 'Copied'])
          AdaptiveSnackBar.show(page, message: message, whileMeant: () => true),
      ];
      List<bool> there() => [first.isThere, second.isThere, third.isThere];
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      check(there()).deepEquals([true, true, true]);
      for (var i = 0; i < 60 && first.isThere; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      check(there()).deepEquals([false, true, true]);
      await tester.pump(const Duration(seconds: 1));
      check(find.text('Not sent').evaluate()).isNotEmpty();
      second();
      for (var i = 0; i < 20 && second.isThere; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      check(there()).deepEquals([false, false, true]);
      await tester.pump(const Duration(seconds: 1));
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
      check(there()).deepEquals([false, false, false]);
    });
  }

  group('on the iPhone, a notice not to be missed', () {
    final cover = NativeSheetCover.instance;
    late BuildContext page;

    Future<void> open(WidgetTester tester) async {
      PlatformUiCapabilities.debugIOSMajorVersionOverride = 18;
      PlatformUiCapabilities.debugNativeIOS26Override = false;
      addTearDown(() => cover.settings = false);
      await tester.pumpWidget(
        const MaterialApp(home: Scaffold(body: SizedBox.expand())),
      );
      page = tester.element(find.byType(SizedBox).first);
    }

    VoidCallback say(String message, {bool Function()? whileMeant}) =>
        AdaptiveSnackBar.show(
          page,
          message: message,
          whileMeant: whileMeant ?? () => true,
        );
    List<String> shown(WidgetTester tester) => [
      for (final text in ['Lost', 'Not sent', 'Gone', 'Copied'])
        if (find.text(text).evaluate().isNotEmpty) text,
    ];

    testWidgets('waits for the sheet, and each for its turn, but for one that '
        'means nothing any more', (tester) async {
      await open(tester);
      var opened = false;
      cover.settings = true;
      say('Lost');
      say('Not sent', whileMeant: () => !opened);
      final gone = say('Gone');
      say('Copied');
      await tester.pump(const Duration(seconds: 5));
      check(shown(tester)).isEmpty();

      opened = true;
      gone();
      cover.settings = false;
      await tester.pump();
      check(shown(tester)).deepEquals(['Lost']);
      await tester.pump(const Duration(seconds: 4));
      await tester.pump();
      check(shown(tester)).deepEquals(['Copied']);
      await tester.pump(const Duration(seconds: 4));
      await tester.pump();
      check(shown(tester)).isEmpty();
    });

    testWidgets('shows again after a sheet that covered it', (tester) async {
      await open(tester);
      say('Lost');
      await tester.pump(const Duration(seconds: 1));
      check(shown(tester)).deepEquals(['Lost']);
      cover.settings = true;
      await tester.pump(const Duration(seconds: 5));
      check(shown(tester)).isEmpty();
      cover.settings = false;
      await tester.pump();
      check(shown(tester)).deepEquals(['Lost']);
      await tester.pump(const Duration(seconds: 4));
      await tester.pump();
      check(shown(tester)).isEmpty();
    });

    testWidgets('once it is over, or its page gone, holds nothing back', (
      tester,
    ) async {
      for (final page in ['over', 'gone', 'taken away']) {
        await open(tester);
        final takeAway = say('Lost');
        await tester.pump();
        check(shown(tester)).deepEquals(['Lost']);
        switch (page) {
          case 'over':
            await tester.pump(const Duration(seconds: 4));
          case 'gone':
            await tester.pumpWidget(const SizedBox());
          case _:
            takeAway();
        }
        await tester.pump();
        // Nobody waits for the sheet to have left: no time is counted.
        await cover.over(() async {});
        check(because: page, cover.value).isFalse();
      }
    });

    testWidgets('is not taken away by another that may be', (tester) async {
      await open(tester);
      say('Lost');
      AdaptiveSnackBar.show(page, message: 'Copied');
      await tester.pump();
      check(shown(tester)).deepEquals(['Lost']);
      await tester.pump(const Duration(seconds: 4));
      await tester.pump();
      check(shown(tester)).deepEquals(['Copied']);
      await tester.pump(const Duration(seconds: 4));
      await tester.pump();
      check(shown(tester)).isEmpty();
    });

    testWidgets('one that may be missed does not wait for the sheet', (
      tester,
    ) async {
      await open(tester);
      cover.settings = true;
      AdaptiveSnackBar.show(page, message: 'Copied');
      await tester.pump();
      await tester.pump(const Duration(seconds: 5));
      await tester.pump();
      cover.settings = false;
      await tester.pump();
      check(shown(tester)).isEmpty();
    });
  });

  group('on Android, over what lies on the page,', () {
    late BuildContext page;
    BuildContext? popup;

    Future<void> open(WidgetTester tester, {bool dialog = false}) async {
      PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.android;
      popup = null;
      await tester.pumpWidget(
        const MaterialApp(home: Scaffold(body: SizedBox.expand())),
      );
      page = tester.element(find.byType(SizedBox).first);
      Widget build(BuildContext context) {
        popup = context;
        return Material(
          child: SizedBox(
            height: 500,
            width: double.infinity,
            child: TextButton(onPressed: () {}, child: const Text('Copy')),
          ),
        );
      }

      dialog
          ? showDialog<void>(context: page, builder: build).ignore()
          : showModalBottomSheet<void>(
              context: page,
              isScrollControlled: true,
              builder: build,
            ).ignore();
      await tester.pumpAndSettle();
    }

    final seen = find.text('Not shared').hitTestable();

    for (final dialog in [false, true]) {
      for (final (asked, context) in [
        ('it', () => popup!),
        ('the page', () => page),
        ('the navigator', () => Navigator.of(page).context),
      ]) {
        testWidgets('a notice of $asked is seen above a '
            '${dialog ? 'dialog' : 'sheet'}, once, and leaves', (tester) async {
          await open(tester, dialog: dialog);
          AdaptiveSnackBar.show(context(), message: 'Not shared');
          await tester.pumpAndSettle();

          check(seen.evaluate()).length.equals(1);
          check(find.text('Not shared').evaluate()).length.equals(1);
          await tester.pump(const Duration(seconds: 5));
          await tester.pumpAndSettle();
          check(find.text('Not shared').evaluate()).isEmpty();
        });
      }
    }

    testWidgets('the sheet can still be used, and closed under the '
        'notice', (tester) async {
      await open(tester);
      AdaptiveSnackBar.show(popup!, message: 'Not shared');
      await tester.pumpAndSettle();
      check(find.text('Copy').hitTestable().evaluate()).isNotEmpty();

      Navigator.of(popup!).pop();
      await tester.pumpAndSettle();
      check(seen.evaluate()).isNotEmpty();
      await tester.drag(seen, const Offset(0, 200));
      await tester.pumpAndSettle();
      check(find.text('Not shared').evaluate()).isEmpty();
      await tester.pump(const Duration(seconds: 5));
    });

    testWidgets('its action runs once and takes it away', (tester) async {
      await open(tester);
      var tried = 0;
      AdaptiveSnackBar.show(
        popup!,
        message: 'Not shared',
        action: 'Retry',
        onActionPressed: () => tried++,
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Retry'));
      await tester.pumpAndSettle();
      check(tried).equals(1);
      check(find.text('Not shared').evaluate()).isEmpty();
      await tester.pump(const Duration(seconds: 5));
    });

    testWidgets('a newer one waits its turn, and what each gave takes away '
        'its own only', (tester) async {
      await open(tester);
      final first = AdaptiveSnackBar.show(popup!, message: 'Not shared');
      final second = AdaptiveSnackBar.show(popup!, message: 'Shared');
      final third = AdaptiveSnackBar.show(popup!, message: 'Copied');
      await tester.pumpAndSettle();
      check(seen.evaluate()).isNotEmpty();
      check(find.text('Shared').evaluate()).isEmpty();
      second();
      first();
      await tester.pumpAndSettle();
      check(find.text('Shared').evaluate()).isEmpty();
      check(find.text('Copied').hitTestable().evaluate()).isNotEmpty();
      first();
      await tester.pumpAndSettle();
      check(find.text('Copied').hitTestable().evaluate()).isNotEmpty();
      third();
      await tester.pumpAndSettle();
      check(find.text('Copied').evaluate()).isEmpty();
      await tester.pump(const Duration(seconds: 5));
    });

    testWidgets('one its action shows is not taken away with it', (
      tester,
    ) async {
      await open(tester);
      AdaptiveSnackBar.show(
        popup!,
        message: 'Not shared',
        action: 'Retry',
        onActionPressed: () => AdaptiveSnackBar.show(popup!, message: 'Again'),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Retry'));
      await tester.pumpAndSettle();
      check(find.text('Not shared').evaluate()).isEmpty();
      check(find.text('Again').hitTestable().evaluate()).isNotEmpty();
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
    });

    testWidgets('never two at a time: the page\'s goes for one over a sheet, '
        'and one of the page waits for that', (tester) async {
      await open(tester);
      Navigator.of(popup!).pop();
      await tester.pumpAndSettle();
      AdaptiveSnackBar.show(page, message: 'Saved');
      await tester.pumpAndSettle();
      showModalBottomSheet<void>(
        context: page,
        builder: (_) => const SizedBox(height: 300),
      ).ignore();
      await tester.pumpAndSettle();
      AdaptiveSnackBar.show(page, message: 'Not shared');
      await tester.pumpAndSettle();
      Navigator.of(page).pop();
      AdaptiveSnackBar.show(page, message: 'Copied');
      await tester.pumpAndSettle();
      check(seen.evaluate()).isNotEmpty();
      check(find.text('Saved').evaluate()).isEmpty();
      check(find.text('Copied').evaluate()).isEmpty();

      await tester.pump(const Duration(seconds: 4));
      await tester.pumpAndSettle();
      check(find.text('Not shared').evaluate()).isEmpty();
      check(find.text('Copied').hitTestable().evaluate()).isNotEmpty();
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
    });

    testWidgets('one with an action that waits comes also once its sheet has '
        'closed, and so does the next', (tester) async {
      await open(tester);
      AdaptiveSnackBar.show(popup!, message: 'Shared');
      AdaptiveSnackBar.show(popup!, message: 'Not shared', action: 'Retry');
      await tester.pumpAndSettle();
      Navigator.of(popup!).pop();
      await tester.pumpAndSettle();
      await tester.pump(const Duration(seconds: 4));
      await tester.pumpAndSettle();
      check(seen.evaluate()).isNotEmpty();
      AdaptiveSnackBar.show(page, message: 'Copied');
      await tester.pump(const Duration(seconds: 4));
      await tester.pumpAndSettle();
      check(find.text('Not shared').evaluate()).isEmpty();
      check(find.text('Copied').hitTestable().evaluate()).isNotEmpty();
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
    });

    testWidgets('one of the page still to come goes before one over the sheet, '
        'and is never beside it', (tester) async {
      await open(tester);
      Navigator.of(popup!).pop();
      await tester.pumpAndSettle();
      AdaptiveSnackBar.show(page, message: 'Saved');
      AdaptiveSnackBar.show(page, message: 'Copied');
      final taken = AdaptiveSnackBar.show(page, message: 'Moved');
      await tester.pumpAndSettle();
      showModalBottomSheet<void>(
        context: page,
        builder: (_) => const SizedBox(height: 300),
      ).ignore();
      await tester.pumpAndSettle();
      AdaptiveSnackBar.show(page, message: 'Not shared');
      taken();
      List<String> shown() => [
        for (final text in ['Saved', 'Copied', 'Moved', 'Not shared'])
          if (find.text(text).evaluate().isNotEmpty) text,
      ];
      await tester.pumpAndSettle();
      check(shown()).deepEquals(['Copied']);
      check(find.text('Copied').hitTestable().evaluate()).isNotEmpty();
      Navigator.of(page).pop();
      await tester.pumpAndSettle();
      check(shown()).deepEquals(['Copied']);
      await tester.pump(const Duration(seconds: 4));
      await tester.pumpAndSettle();
      check(shown()).deepEquals(['Not shared']);
      await tester.pump(const Duration(seconds: 4));
      await tester.pumpAndSettle();
      check(shown()).isEmpty();
    });

    for (final (whose, asked, pressed) in [
      for (final pressed in [false, true]) ...[
        ('the sheet\'s', () => popup!, pressed),
        ('the page\'s', () => page, pressed),
      ],
    ]) {
      testWidgets('with a screen reader, $whose with an action goes when '
          '${pressed ? 'its Close is pressed' : 'TalkBack dismisses it'}, and '
          'the next comes', (tester) async {
        tester.platformDispatcher.accessibilityFeaturesTestValue =
            const FakeAccessibilityFeatures(accessibleNavigation: true);
        addTearDown(
          tester.platformDispatcher.clearAccessibilityFeaturesTestValue,
        );
        final semantics = tester.ensureSemantics();
        await open(tester);
        AdaptiveSnackBar.show(asked(), message: 'Not shared', action: 'Retry');
        AdaptiveSnackBar.show(page, message: 'Copied');
        await tester.pumpAndSettle();
        await tester.pump(const Duration(seconds: 30));
        check(seen.evaluate()).isNotEmpty();

        if (pressed) {
          final close = find.byTooltip('Close').hitTestable();
          expect(
            tester.getSemantics(close),
            isSemantics(tooltip: 'Close', isButton: true, hasTapAction: true),
          );
          await tester.tap(close);
        } else {
          tester.semantics.performAction(
            find.semantics.byAction(SemanticsAction.dismiss).last,
            SemanticsAction.dismiss,
          );
        }
        await tester.pumpAndSettle();
        check(find.text('Not shared').evaluate()).isEmpty();
        check(find.text('Copied').hitTestable().evaluate()).isNotEmpty();
        // It goes by itself.
        check(find.byTooltip('Close').evaluate()).isEmpty();
        await tester.pump(const Duration(seconds: 5));
        await tester.pumpAndSettle();
        check(find.text('Copied').evaluate()).isEmpty();
        semantics.dispose();
      });
    }

    testWidgets(
      'the page\'s with an action comes again after one over a sheet, '
      'and one without does not',
      (tester) async {
        for (final action in ['Undo', null]) {
          await open(tester);
          Navigator.of(popup!).pop();
          await tester.pumpAndSettle();
          var undone = 0;
          AdaptiveSnackBar.show(
            page,
            message: 'Removed',
            action: action,
            onActionPressed: () => undone++,
          );
          await tester.pumpAndSettle();
          showModalBottomSheet<void>(
            context: page,
            builder: (_) => const SizedBox(height: 300),
          ).ignore();
          await tester.pumpAndSettle();
          AdaptiveSnackBar.show(page, message: 'Not shared');
          await tester.pumpAndSettle();
          check(seen.evaluate()).isNotEmpty();
          check(find.text('Removed').evaluate()).isEmpty();

          await tester.pump(const Duration(seconds: 4));
          await tester.pumpAndSettle();
          check(find.text('Not shared').evaluate()).isEmpty();
          check(find.text('Removed').evaluate()).length
              .equals(action == null ? 0 : 1);
          if (action != null) await tester.tap(find.text(action));
          await tester.pumpAndSettle();
          check(undone).equals(action == null ? 0 : 1);
          Navigator.of(page).pop();
          await tester.pump(const Duration(seconds: 5));
          await tester.pumpAndSettle();
        }
      },
    );

    testWidgets(
      'one of the page that came over a sheet and went takes no later '
      'one along',
      (tester) async {
        await open(tester);
        Navigator.of(popup!).pop();
        await tester.pumpAndSettle();
        AdaptiveSnackBar.show(page, message: 'Saved');
        final waited = AdaptiveSnackBar.show(page, message: 'Shared');
        await tester.pumpAndSettle();
        showModalBottomSheet<void>(
          context: page,
          builder: (_) => const SizedBox(height: 300),
        ).ignore();
        await tester.pumpAndSettle();
        AdaptiveSnackBar.show(page, message: 'Not shared');
        await tester.pumpAndSettle();
        check(find.text('Shared').hitTestable().evaluate()).isNotEmpty();
        await tester.pump(const Duration(seconds: 4));
        await tester.pumpAndSettle();
        await tester.pump(const Duration(seconds: 4));
        await tester.pumpAndSettle();
        Navigator.of(page).pop();
        await tester.pumpAndSettle();
        check(waited.isThere).isFalse();

        AdaptiveSnackBar.show(page, message: 'Copied');
        await tester.pumpAndSettle();
        waited();
        await tester.pumpAndSettle();
        check(find.text('Copied').hitTestable().evaluate()).isNotEmpty();
        await tester.pump(const Duration(seconds: 5));
        await tester.pumpAndSettle();
      },
    );

    testWidgets('one said as the sheet closes is the page\'s', (tester) async {
      await open(tester);
      Navigator.of(popup!).pop();
      AdaptiveSnackBar.show(page, message: 'Not shared');
      await tester.pumpAndSettle();
      check(
        find
            .descendant(
              of: find.byType(Scaffold),
              matching: find.text('Not shared'),
            )
            .evaluate(),
      ).length.equals(1);
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
    });
  });

  for (final platform in [TargetPlatform.android, TargetPlatform.iOS]) {
    testWidgets('clear takes away the notice shown and one behind it '
        '(${platform.name})', (tester) async {
      PlatformUiCapabilities.debugPlatformOverride = platform;
      await tester.pumpWidget(
        const MaterialApp(home: Scaffold(body: SizedBox.expand())),
      );
      final context = tester.element(find.byType(SizedBox).first);
      AdaptiveSnackBar.show(context, message: 'About the herons');
      AdaptiveSnackBar.show(context, message: 'About the egrets');
      await tester.pump(const Duration(seconds: 1));
      check(find.textContaining('About the').evaluate()).isNotEmpty();

      AdaptiveSnackBar.clear(context);
      await tester.pumpAndSettle();
      check(find.textContaining('About the').evaluate()).isEmpty();
      await tester.pump(const Duration(seconds: 5));
    });
  }
}
