import 'package:checks/checks.dart';
import 'package:conduit/shared/theme/theme_extensions.dart';
import 'package:conduit/shared/widgets/adaptive_toolbar_components.dart';
import 'package:conduit/shared/widgets/conduit_components.dart';
import 'package:conduit/shared/widgets/legacy_design_compatibility.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:conduit/shared/widgets/sidebar_ios26_scaffold.dart';
import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/foundation.dart'
    show debugDefaultTargetPlatformOverride;
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../../support/native_platform_views.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  tearDown(() {
    PlatformUiCapabilities.resetDebugOverrides();
    debugDefaultTargetPlatformOverride = null;
  });

  group('PlatformUiCapabilities', () {
    test('detects and caches the iOS app running on Mac', () async {
      PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.iOS;
      const channel = MethodChannel(
        'app.cogwheel.conduit/platform_environment',
      );
      var calls = 0;
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'displayCornerRadius') return null;
        expect(call.method, 'isIOSAppOnMac');
        calls++;
        return true;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

      await PlatformUiCapabilities.initialize();
      await PlatformUiCapabilities.initialize();

      check(PlatformUiCapabilities.isIOSAppOnMac).isTrue();
      check(PlatformInfo.isIOSAppOnMac).isTrue();
      check(calls).equals(1);
    });

    test('falls back when the native Mac capability is unavailable', () async {
      PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.iOS;

      await PlatformUiCapabilities.initialize();

      check(PlatformUiCapabilities.isIOSAppOnMac).isFalse();
    });

    test('debug reset clears the cached Mac capability', () async {
      PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.iOS;
      const channel = MethodChannel(
        'app.cogwheel.conduit/platform_environment',
      );
      var calls = 0;
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'displayCornerRadius') return null;
        expect(call.method, 'isIOSAppOnMac');
        return calls++ == 0;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

      await PlatformUiCapabilities.initialize();
      check(PlatformUiCapabilities.isIOSAppOnMac).isTrue();

      PlatformUiCapabilities.resetDebugOverrides();
      PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.iOS;
      await PlatformUiCapabilities.initialize();

      check(PlatformUiCapabilities.isIOSAppOnMac).isFalse();
      check(calls).equals(2);
    });

    test('knows which Android tells TalkBack a field\'s name', () async {
      const channel = MethodChannel(
        'app.cogwheel.conduit/platform_environment',
      );
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      for (final (platform, sdkInt, names) in [
        (TargetPlatform.android, 24, false),
        (TargetPlatform.android, 27, false),
        (TargetPlatform.android, 28, true),
        // Not said: as on most devices.
        (TargetPlatform.android, null, true),
        (TargetPlatform.iOS, 24, true),
      ]) {
        PlatformUiCapabilities.resetDebugOverrides();
        PlatformUiCapabilities.debugPlatformOverride = platform;
        messenger.setMockMethodCallHandler(
          channel,
          (call) async => call.method == 'sdkInt' ? sdkInt : null,
        );
        await PlatformUiCapabilities.initialize();
        expect(
          PlatformUiCapabilities.namesTextFields,
          names,
          reason: '$platform, $sdkInt',
        );
      }
    });

    for (final platform in [TargetPlatform.iOS, TargetPlatform.android]) {
      test('reads the screen corner radius on ${platform.name}', () async {
        PlatformUiCapabilities.debugPlatformOverride = platform;
        const channel = MethodChannel(
          'app.cogwheel.conduit/platform_environment',
        );
        final messenger =
            TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
        Object? reply = 55.0;
        messenger.setMockMethodCallHandler(channel, (call) async {
          if (call.method == 'isIOSAppOnMac') return false;
          if (call.method == 'sdkInt') return 34;
          expect(call.method, 'displayCornerRadius');
          return reply;
        });
        addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

        await PlatformUiCapabilities.initialize();
        check(PlatformUiCapabilities.displayCornerRadius).equals(55.0);

        // A radius the system does not report leaves callers their own.
        for (final unknown in [null, -1.0, double.nan]) {
          PlatformUiCapabilities.resetDebugOverrides();
          PlatformUiCapabilities.debugPlatformOverride = platform;
          reply = unknown;
          await PlatformUiCapabilities.initialize();
          check(PlatformUiCapabilities.displayCornerRadius).isNull();
        }
      });
    }

    test('never reports an iOS app on Mac for another platform', () {
      PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.android;
      PlatformUiCapabilities.debugIOSAppOnMacOverride = true;

      check(PlatformUiCapabilities.isIOSAppOnMac).isFalse();
    });

    test('selects Flutter Material on Android regardless of iOS override', () {
      PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.android;
      PlatformUiCapabilities.debugIOSMajorVersionOverride = 26;
      PlatformUiCapabilities.debugNativeIOS26Override = true;

      check(PlatformUiCapabilities.isAndroid).isTrue();
      check(PlatformUiCapabilities.usesNativeIOS26).isFalse();
    });

    test('selects Flutter Cupertino before iOS 26', () {
      PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.iOS;
      PlatformUiCapabilities.debugIOSMajorVersionOverride = 25;
      PlatformUiCapabilities.debugNativeIOS26Override = true;

      check(PlatformUiCapabilities.isIOS).isTrue();
      check(PlatformUiCapabilities.usesNativeIOS26).isFalse();
    });

    test('version detection failure cannot be forced into native controls', () {
      PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.iOS;
      PlatformUiCapabilities.debugIOSMajorVersionOverride = 0;
      PlatformUiCapabilities.debugNativeIOS26Override = true;

      check(PlatformUiCapabilities.usesNativeIOS26).isFalse();
    });

    test('selects native package controls on iOS 26', () {
      PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.iOS;
      PlatformUiCapabilities.debugIOSMajorVersionOverride = 26;
      PlatformUiCapabilities.debugNativeIOS26Override = true;

      check(PlatformUiCapabilities.usesNativeIOS26).isTrue();
    });

    test('parses supported iOS version formats conservatively', () {
      check(
        PlatformUiCapabilities.parseIOSMajorVersion(
          'Version 26.1 (Build 23B74)',
        ),
      ).equals(26);
      check(PlatformUiCapabilities.parseIOSMajorVersion('25.4')).equals(25);
      check(
        PlatformUiCapabilities.parseIOSMajorVersion(
          'Darwin Kernel Version 26.0.0',
        ),
      ).isNull();
      check(PlatformUiCapabilities.parseIOSMajorVersion('unknown')).isNull();
    });
  });

  test('adaptive navigation rejects empty and out-of-range configurations', () {
    check(
      () => AdaptiveBottomNavigationBar(
        items: const [],
        selectedIndex: 0,
        onTap: (_) {},
      ),
    ).throws<ArgumentError>();
    check(
      () => AdaptiveBottomNavigationBar(
        items: const [
          AdaptiveNavigationDestination(
            icon: AdaptiveNavigationIcon.symbol('bubble.left'),
            label: 'Chats',
          ),
        ],
        selectedIndex: 1,
        onTap: (_) {},
      ),
    ).throws<RangeError>();
  });

  testWidgets('application root follows the Flutter platform family', (
    tester,
  ) async {
    final router = GoRouter(
      routes: [GoRoute(path: '/', builder: (_, _) => const SizedBox.shrink())],
    );
    addTearDown(router.dispose);

    PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.android;
    await tester.pumpWidget(AdaptiveApp.router(routerConfig: router));
    expect(find.byType(MaterialApp), findsOneWidget);
    expect(find.byType(CupertinoApp), findsNothing);

    PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.iOS;
    PlatformUiCapabilities.debugIOSMajorVersionOverride = 25;
    await tester.pumpWidget(AdaptiveApp.router(routerConfig: router));
    expect(find.byType(CupertinoApp), findsOneWidget);
    expect(find.byType(MaterialApp), findsNothing);
  });

  testWidgets('switch adapter uses the system control on iOS 26', (
    tester,
  ) async {
    stubNativePlatformViews();
    Widget host({Brightness brightness = Brightness.light}) => CupertinoApp(
      theme: CupertinoThemeData(brightness: brightness),
      home: LegacyDesignCompatibility(
        child: CupertinoPageScaffold(
          child: Material(
            type: MaterialType.transparency,
            child: AdaptiveSwitch(value: true, onChanged: (_) {}),
          ),
        ),
      ),
    );

    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.iOS;
    PlatformUiCapabilities.debugIOSMajorVersionOverride = 25;
    await tester.pumpWidget(host());
    expect(find.byType(CupertinoSwitch), findsOneWidget);
    expect(find.byType(CNSwitch), findsNothing);

    PlatformUiCapabilities.debugIOSMajorVersionOverride = 26;
    PlatformUiCapabilities.debugNativeIOS26Override = true;
    await tester.pumpWidget(host(brightness: Brightness.dark));
    expect(find.byType(CNSwitch), findsOneWidget);
    expect(find.byType(CupertinoSwitch), findsNothing);
    final toggle = tester.widget<CNSwitch>(find.byType(CNSwitch));
    expect(toggle.color, CupertinoColors.activeGreen);
    expect(toggle.height, greaterThanOrEqualTo(44));
    debugDefaultTargetPlatformOverride = null;
  });

  for (final platform in [TargetPlatform.android, TargetPlatform.iOS]) {
    testWidgets('a named toolbar icon button is one node, which tells its '
        'keyboard focus, on ${platform.name}', (tester) async {
      // Disposed in finally: flutter_test checks for live handles before
      // tear-downs run.
      final semantics = tester.ensureSemantics();
      PlatformUiCapabilities.debugPlatformOverride = platform;
      try {
        var taps = 0;
        Future<void> pump({required bool enabled}) => tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: ConduitAdaptiveAppBarIconButton(
                icon: Icons.menu,
                iosSymbol: 'line.3.horizontal',
                semanticLabel: 'Sidebar',
                onPressed: enabled ? () => taps++ : null,
              ),
            ),
          ),
        );
        final button = find.semantics.byLabel('Sidebar');

        await pump(enabled: true);
        expect(
          button,
          isSemantics(
            label: 'Sidebar',
            isButton: true,
            isEnabled: true,
            isFocusable: true,
            isFocused: false,
            hasTapAction: true,
          ),
        );
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.pump();
        expect(button, isSemantics(isFocused: true));
        tester.semantics.tap(button);
        expect(taps, 1);

        await pump(enabled: false);
        expect(
          button,
          isSemantics(isButton: true, isEnabled: false, hasTapAction: false),
        );
      } finally {
        semantics.dispose();
      }
    });
  }

  for (final platform in [TargetPlatform.android, TargetPlatform.iOS]) {
    testWidgets('a chosen list row says so on ${platform.name}', (
      tester,
    ) async {
      PlatformUiCapabilities.debugPlatformOverride = platform;
      final semantics = tester.ensureSemantics();
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Column(
              children: [
                for (final name in ['Tides', 'Harbor'])
                  AdaptiveListTile(
                    title: Text(name),
                    selected: name == 'Tides',
                    onTap: () {},
                  ),
              ],
            ),
          ),
        ),
      );

      for (final name in ['Tides', 'Harbor']) {
        expect(
          find.semantics.byLabel(name),
          isSemantics(isSelected: name == 'Tides', hasTapAction: true),
        );
      }
      semantics.dispose();
    });
  }

  testWidgets('a floating bar button with a name of its own is one node, which '
      'tells its keyboard focus', (tester) async {
    var taps = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: FloatingAppBarButton(
            semanticLabel: 'Choose model, Heron',
            onTap: () => taps++,
            child: const Text('Heron'),
          ),
        ),
      ),
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    final button = find.semantics.byLabel('Choose model, Heron');
    expect(
      button,
      isSemantics(
        label: 'Choose model, Heron',
        isButton: true,
        isEnabled: true,
        isFocusable: true,
        isFocused: true,
        hasTapAction: true,
      ),
    );
    expect(find.semantics.byLabel('Heron'), findsNothing);
    tester.semantics.tap(button);
    expect(taps, 1);
  });

  testWidgets('iOS switch is one labelled, toggleable control', (tester) async {
    // Disposed in finally: flutter_test checks for live handles before
    // tear-downs run.
    final semantics = tester.ensureSemantics();
    try {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.iOS;
      var value = false;
      await tester.pumpWidget(
        CupertinoApp(
          home: LegacyDesignCompatibility(
            child: CupertinoPageScaffold(
              child: Material(
                type: MaterialType.transparency,
                child: StatefulBuilder(
                  builder: (context, setState) => AdaptiveSwitch(
                    value: value,
                    onChanged: (next) => setState(() => value = next),
                    semanticLabel: 'On-device fallback',
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      expect(find.byType(CupertinoSwitch), findsOneWidget);

      // The label must sit on the same node as the toggle state and action;
      // a label beside an unlabelled "0"/"1" switch would fail here.
      expect(
        tester.getSemantics(find.byType(CupertinoSwitch)),
        isSemantics(
          label: 'On-device fallback',
          hasToggledState: true,
          isToggled: false,
          hasTapAction: true,
        ),
      );
      tester.semantics.tap(find.semantics.byLabel('On-device fallback'));
      await tester.pump();
      expect(value, isTrue);
    } finally {
      debugDefaultTargetPlatformOverride = null;
      semantics.dispose();
    }
  });

  testWidgets('primary control adapters stay Flutter before iOS 26', (
    tester,
  ) async {
    stubNativePlatformViews();
    Widget host() => MaterialApp(
      home: LegacyDesignCompatibility(
        child: Scaffold(
          body: Column(
            children: [
              AdaptiveButton(onPressed: () {}, label: 'Continue'),
              AdaptiveSlider(value: 0.5, onChanged: (_) {}),
              AdaptiveSegmentedControl(
                labels: const ['One', 'Two'],
                selectedIndex: 0,
                onValueChanged: (_) {},
              ),
            ],
          ),
        ),
      ),
    );

    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.iOS;
    PlatformUiCapabilities.debugIOSMajorVersionOverride = 25;
    PlatformUiCapabilities.debugNativeIOS26Override = true;
    await tester.pumpWidget(host());
    expect(find.byType(CupertinoButton), findsOneWidget);
    expect(find.byType(CupertinoSlider), findsOneWidget);
    expect(find.byType(CupertinoSlidingSegmentedControl<int>), findsOneWidget);
    expect(find.byType(CNButton), findsNothing);
    expect(find.byType(CNSlider), findsNothing);
    expect(find.byType(CNSegmentedControl), findsNothing);

    PlatformUiCapabilities.debugIOSMajorVersionOverride = 26;
    await tester.pumpWidget(host());
    expect(find.byType(CNButton), findsOneWidget);
    expect(find.byType(CNSlider), findsOneWidget);
    expect(find.byType(CNSegmentedControl), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 500));
    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets('Conduit buttons keep geometry and typography across states', (
    tester,
  ) async {
    PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.iOS;
    PlatformUiCapabilities.debugIOSMajorVersionOverride = 26;
    PlatformUiCapabilities.debugNativeIOS26Override = true;

    Widget host({required VoidCallback? onPressed, bool isLoading = false}) =>
        ProviderScope(
          child: MaterialApp(
            home: LegacyDesignCompatibility(
              child: Scaffold(
                body: Center(
                  child: ConduitButton(
                    text: 'Connect',
                    onPressed: onPressed,
                    isLoading: isLoading,
                  ),
                ),
              ),
            ),
          ),
        );

    await tester.pumpWidget(host(onPressed: () {}));
    await tester.pump(const Duration(milliseconds: 500));
    final enabled = tester.widget<CNButton>(find.byType(CNButton));
    expect(enabled.config.minHeight, TouchTarget.comfortable);
    expect(enabled.config.borderRadius, TouchTarget.comfortable / 2);
    expect(enabled.config.labelFontWeight, FontWeight.w600);
    expect(find.bySemanticsLabel('Connect'), findsOneWidget);

    await tester.pumpWidget(host(onPressed: null));
    await tester.pump(const Duration(milliseconds: 500));
    final disabled = tester.widget<CNButton>(find.byType(CNButton));
    expect(disabled.config.minHeight, enabled.config.minHeight);
    expect(disabled.config.borderRadius, enabled.config.borderRadius);
    expect(disabled.config.labelFontWeight, enabled.config.labelFontWeight);
    expect(disabled.tint, isNot(enabled.tint));
    expect(disabled.config.labelColor, isNot(enabled.config.labelColor));
    expect(find.bySemanticsLabel('Connect'), findsOneWidget);

    await tester.pumpWidget(host(onPressed: () {}, isLoading: true));
    await tester.pump(const Duration(milliseconds: 500));
    final loading = tester.widget<CNButton>(find.byType(CNButton));
    expect(loading.config.minHeight, enabled.config.minHeight);
    expect(loading.config.borderRadius, enabled.config.borderRadius);
    expect(loading.config.labelFontWeight, enabled.config.labelFontWeight);
    expect(loading.label, 'Connect…');
    expect(find.bySemanticsLabel('Loading: Connect'), findsOneWidget);
  });

  testWidgets('compact variants are smaller than regular variants', (
    tester,
  ) async {
    PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.android;
    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          home: LegacyDesignCompatibility(
            child: Scaffold(
              body: Column(
                children: [
                  ConduitButton(
                    key: const Key('compact-text'),
                    text: 'Compact',
                    isCompact: true,
                    onPressed: () {},
                  ),
                  ConduitButton(
                    key: const Key('regular-text'),
                    text: 'Regular',
                    onPressed: () {},
                  ),
                  ConduitIconButton(
                    key: const Key('compact-icon'),
                    icon: Icons.add,
                    isCompact: true,
                    onPressed: () {},
                  ),
                  ConduitIconButton(
                    key: const Key('regular-icon'),
                    icon: Icons.add,
                    onPressed: () {},
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );

    expect(tester.getSize(find.byKey(const Key('compact-text'))).height, 44);
    expect(tester.getSize(find.byKey(const Key('regular-text'))).height, 48);
    expect(
      tester.getSize(find.byKey(const Key('compact-icon'))),
      const Size(44, 44),
    );
    expect(
      tester.getSize(find.byKey(const Key('regular-icon'))),
      const Size(48, 48),
    );
  });

  testWidgets('glass backdrop constructs a native surface only on iOS 26', (
    tester,
  ) async {
    Widget host() => MaterialApp(
      home: Scaffold(
        body: SizedBox(
          width: 320,
          height: 56,
          child: AdaptiveGlassBackdrop(borderRadius: BorderRadius.circular(24)),
        ),
      ),
    );

    PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.android;
    PlatformUiCapabilities.debugIOSMajorVersionOverride = 26;
    PlatformUiCapabilities.debugNativeIOS26Override = true;
    await tester.pumpWidget(host());
    expect(find.byType(LiquidGlassContainer), findsNothing);

    PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.iOS;
    PlatformUiCapabilities.debugIOSMajorVersionOverride = 25;
    await tester.pumpWidget(host());
    expect(find.byType(LiquidGlassContainer), findsNothing);

    PlatformUiCapabilities.debugIOSMajorVersionOverride = 26;
    await tester.pumpWidget(host());
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.byType(CNButton), findsNothing);
    final nativeBackdrop = tester.widget<LiquidGlassContainer>(
      find.byType(LiquidGlassContainer),
    );
    expect(nativeBackdrop.config.effect, CNGlassEffect.regular);
    expect(nativeBackdrop.config.shape, CNGlassEffectShape.rect);
    expect(nativeBackdrop.config.cornerRadius, 24);
    expect(nativeBackdrop.config.interactive, isFalse);
  });

  testWidgets('iOS 26 sidebar toolbar actions use standard touch targets', (
    tester,
  ) async {
    PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.iOS;
    PlatformUiCapabilities.debugIOSMajorVersionOverride = 26;
    PlatformUiCapabilities.debugNativeIOS26Override = true;

    await tester.pumpWidget(
      CupertinoApp(
        home: SidebarIos26Scaffold(
          body: const SizedBox.expand(),
          actions: [
            AdaptiveAppBarAction(
              iosSymbol: 'magnifyingglass',
              icon: CupertinoIcons.search,
              onPressed: () {},
            ),
            AdaptiveAppBarAction(
              iosSymbol: 'square.and.pencil',
              icon: CupertinoIcons.create,
              onPressed: () {},
            ),
          ],
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 500));

    final buttons = tester.widgetList<CNButton>(find.byType(CNButton)).toList();
    expect(buttons, hasLength(2));
    for (final button in buttons) {
      expect(button.config.minHeight, 44);
      expect(button.config.width, 44);
    }
  });

  testWidgets('iOS 26 sidebar header uses the shared navigation bar', (
    tester,
  ) async {
    PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.iOS;
    PlatformUiCapabilities.debugIOSMajorVersionOverride = 26;
    PlatformUiCapabilities.debugNativeIOS26Override = true;

    await tester.pumpWidget(
      const CupertinoApp(
        home: SidebarIos26Scaffold(
          body: SizedBox.expand(),
          leading: SizedBox.square(dimension: 44),
        ),
      ),
    );

    final scaffold = tester.widget<CupertinoPageScaffold>(
      find.byType(CupertinoPageScaffold),
    );
    expect(
      scaffold.navigationBar,
      isA<ConduitAdaptiveCupertinoNavigationBar>(),
    );
  });

  testWidgets('iOS 26 sidebar tab bar uses the native icon extent', (
    tester,
  ) async {
    PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.iOS;
    PlatformUiCapabilities.debugIOSMajorVersionOverride = 26;
    PlatformUiCapabilities.debugNativeIOS26Override = true;
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;

    await tester.pumpWidget(
      CupertinoApp(
        home: LegacyDesignCompatibility(
          child: SidebarIos26Scaffold(
            body: const SizedBox.expand(),
            bottomNavigationBar: AdaptiveBottomNavigationBar(
              items: const [
                AdaptiveNavigationDestination(
                  icon: AdaptiveNavigationIcon.symbol('bubble.left'),
                  label: 'Chats',
                ),
                AdaptiveNavigationDestination(
                  icon: AdaptiveNavigationIcon.symbol('doc.text'),
                  label: 'Notes',
                ),
              ],
              selectedIndex: 0,
              onTap: (_) {},
            ),
          ),
        ),
      ),
    );

    final tabBar = tester.widget<CNTabBar>(find.byType(CNTabBar));
    expect(tabBar.iconSize, isNull);
    expect(tabBar.shrinkCentered, isTrue);
    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets('iOS 26 tablet tab bar can fill its sidebar pane', (
    tester,
  ) async {
    PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.iOS;
    PlatformUiCapabilities.debugIOSMajorVersionOverride = 26;
    PlatformUiCapabilities.debugNativeIOS26Override = true;

    await tester.pumpWidget(
      CupertinoApp(
        home: SidebarIos26Scaffold(
          body: const SizedBox.expand(),
          bottomNavigationBar: AdaptiveBottomNavigationBar(
            items: const [
              AdaptiveNavigationDestination(
                icon: AdaptiveNavigationIcon.symbol('bubble.left'),
                label: 'Chats',
              ),
              AdaptiveNavigationDestination(
                icon: AdaptiveNavigationIcon.symbol('doc.text'),
                label: 'Notes',
              ),
            ],
            selectedIndex: 0,
            onTap: (_) {},
            renderer: AdaptiveBottomNavigationRenderer.fullWidth,
          ),
        ),
      ),
    );

    expect(find.byType(CNTabBar), findsNothing);
    expect(find.byType(CupertinoTabBar), findsOneWidget);
    expect(
      tester.getSize(find.byType(CupertinoTabBar)).width,
      tester.getSize(find.byType(CupertinoPageScaffold)).width,
    );
  });

  testWidgets('iOS 26 toolbar actions share one glass capsule', (tester) async {
    PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.iOS;
    PlatformUiCapabilities.debugIOSMajorVersionOverride = 26;
    PlatformUiCapabilities.debugNativeIOS26Override = true;
    var selectionCount = 0;

    await tester.pumpWidget(
      CupertinoApp(
        home: CupertinoPageScaffold(
          child: ConduitNativeToolbarActionGroup(
            actions: [
              ConduitNativeToolbarAction(
                iosSymbol: 'square.and.pencil',
                accessibilityLabel: 'New chat',
                onPressed: () {},
              ),
              ConduitNativeToolbarAction(
                iosSymbol: 'ellipsis',
                accessibilityLabel: 'More',
                menuItems: [
                  ConduitNativeToolbarMenuItem(
                    label: 'Edit',
                    iosSymbol: 'pencil',
                    onSelected: () => selectionCount += 1,
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );

    // Adjacent actions share one glass capsule of plain glyphs, as an iOS 26
    // bar groups them, never the package's merged CNGlassButtonGroup, which
    // pinches into a "dumbbell" on devices.
    expect(find.byType(ConduitToolbarActionCluster), findsOneWidget);
    expect(find.byType(CNGlassButtonGroup), findsNothing);
    final button = tester.widget<CNButton>(find.byType(CNButton));
    expect(button.icon?.size, kConduitNativeSingleActionSymbolExtent);
    expect(button.config.style, CNButtonStyle.plain);
    final popup = tester.widget<CNPopupMenuButton>(
      find.byType(CNPopupMenuButton),
    );
    expect(popup.items, hasLength(1));
    popup.onSelected!(0);
    expect(selectionCount, 1);
    expect(
      tester.getSize(find.byType(ConduitToolbarActionCluster)).width,
      2 * kConduitToolbarClusterSlotExtent,
    );
    // Let the native controls' own timers run out before teardown.
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 2));
  });

  testWidgets('a single iOS 26 toolbar action stays circular', (tester) async {
    PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.iOS;
    PlatformUiCapabilities.debugIOSMajorVersionOverride = 26;
    PlatformUiCapabilities.debugNativeIOS26Override = true;

    await tester.pumpWidget(
      CupertinoApp(
        home: CupertinoPageScaffold(
          child: ConduitNativeToolbarActionGroup(
            actions: [
              ConduitNativeToolbarAction(
                iosSymbol: 'eye',
                accessibilityLabel: 'Temporary chat',
                onPressed: () {},
              ),
            ],
          ),
        ),
      ),
    );

    expect(find.byType(CNGlassButtonGroup), findsNothing);
    final button = tester.widget<CNButton>(find.byType(CNButton));
    expect(button.config.width, TouchTarget.minimum);
    expect(button.config.minHeight, TouchTarget.minimum);
    expect(button.config.padding, EdgeInsets.zero);
    expect(button.config.borderRadius, TouchTarget.minimum / 2);
    expect(button.icon?.size, kConduitNativeSingleActionSymbolExtent);
  });

  testWidgets('Flutter-owned iOS 26 toolbar titles use native glass', (
    tester,
  ) async {
    PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.iOS;
    PlatformUiCapabilities.debugIOSMajorVersionOverride = 26;
    PlatformUiCapabilities.debugNativeIOS26Override = true;

    await tester.pumpWidget(
      CupertinoApp(
        home: CupertinoPageScaffold(
          child: Center(
            child: buildConduitAdaptiveToolbarPillSurface(
              width: 160,
              child: const Text('Channel title'),
            ),
          ),
        ),
      ),
    );

    expect(find.byType(AdaptiveGlassBackdrop), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 500));
  });

  testWidgets(
    'destructive iOS 26 toolbar menus keep their own native control',
    (tester) async {
      PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.iOS;
      PlatformUiCapabilities.debugIOSMajorVersionOverride = 26;
      PlatformUiCapabilities.debugNativeIOS26Override = true;

      var deleteCount = 0;

      await tester.pumpWidget(
        CupertinoApp(
          home: CupertinoPageScaffold(
            child: ConduitNativeToolbarActionGroup(
              actions: [
                ConduitNativeToolbarAction(
                  iosSymbol: 'person.2',
                  accessibilityLabel: 'Members',
                  onPressed: () {},
                ),
                ConduitNativeToolbarAction(
                  iosSymbol: 'ellipsis',
                  accessibilityLabel: 'More',
                  menuItems: [
                    ConduitNativeToolbarMenuItem(
                      label: 'Delete',
                      iosSymbol: 'trash',
                      isDestructive: true,
                      onSelected: () => deleteCount += 1,
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      );

      expect(find.byType(CNGlassButtonGroup), findsNothing);
      expect(find.byType(CNButton), findsOneWidget);
      final popup = tester.widget<CNPopupMenuButton>(
        find.byType(CNPopupMenuButton),
      );
      expect(popup.items, hasLength(1));
      popup.onSelected!(0);
      expect(deleteCount, 1);
      await tester.pump(const Duration(milliseconds: 500));
    },
  );

  testWidgets('SF-symbol segments have valid Flutter fallbacks', (
    tester,
  ) async {
    Widget host() => MaterialApp(
      home: Scaffold(
        body: AdaptiveSegmentedControl(
          labels: const ['Chat', 'Document'],
          sfSymbols: const ['bubble.left', 'doc.text'],
          selectedIndex: 0,
          onValueChanged: (_) {},
        ),
      ),
    );

    PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.android;
    await tester.pumpWidget(host());
    expect(find.byType(SegmentedButton<int>), findsOneWidget);
    expect(find.byIcon(CupertinoIcons.chat_bubble), findsOneWidget);
    expect(find.byIcon(CupertinoIcons.doc_text), findsOneWidget);
    expect(find.text('bubble.left'), findsNothing);

    PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.iOS;
    PlatformUiCapabilities.debugIOSMajorVersionOverride = 25;
    await tester.pumpWidget(host());
    expect(find.byType(CupertinoSlidingSegmentedControl<int>), findsOneWidget);
    expect(find.byIcon(CupertinoIcons.chat_bubble), findsOneWidget);
    expect(find.byIcon(CupertinoIcons.doc_text), findsOneWidget);
    expect(find.text('bubble.left'), findsNothing);

    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: AdaptiveSegmentedControl(
            labels: ['Chat', 'Document'],
            sfSymbols: [],
            selectedIndex: 0,
            onValueChanged: _discardIndex,
          ),
        ),
      ),
    );
    expect(find.text('Chat'), findsOneWidget);
    expect(find.text('Document'), findsOneWidget);

    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: AdaptiveSegmentedControl(
            labels: ['Chat', 'Document'],
            sfSymbols: ['bubble.left'],
            selectedIndex: 0,
            onValueChanged: _discardIndex,
          ),
        ),
      ),
    );
    expect(find.byIcon(CupertinoIcons.chat_bubble), findsOneWidget);
    expect(find.text('Document'), findsOneWidget);
  });

  testWidgets('Material segments leave their full width for labels', (
    tester,
  ) async {
    PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.android;

    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: SizedBox(
            width: 320,
            child: AdaptiveSegmentedControl(
              labels: ['Legacy', 'Native', 'Dashboard'],
              selectedIndex: 2,
              onValueChanged: _discardIndex,
            ),
          ),
        ),
      ),
    );

    final control = tester.widget<SegmentedButton<int>>(
      find.byType(SegmentedButton<int>),
    );
    expect(control.showSelectedIcon, isFalse);
    expect(control.style?.textStyle?.resolve(const {})?.fontSize, 14);
    expect(find.byIcon(Icons.check), findsNothing);
  });

  testWidgets('Cupertino fields retain decoration prefix and suffix widgets', (
    tester,
  ) async {
    PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.iOS;
    PlatformUiCapabilities.debugIOSMajorVersionOverride = 25;
    const prefixKey = ValueKey<String>('cupertino-prefix');
    const suffixKey = ValueKey<String>('cupertino-suffix');

    await tester.pumpWidget(
      const CupertinoApp(
        home: CupertinoPageScaffold(
          child: AdaptiveTextField(
            decoration: InputDecoration(
              prefix: SizedBox(key: prefixKey),
              suffix: SizedBox(key: suffixKey),
            ),
          ),
        ),
      ),
    );

    expect(find.byKey(prefixKey), findsOneWidget);
    expect(find.byKey(suffixKey), findsOneWidget);
  });

  testWidgets('controlled Cupertino form fields track controller changes', (
    tester,
  ) async {
    PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.iOS;
    PlatformUiCapabilities.debugIOSMajorVersionOverride = 25;
    final controller = TextEditingController(text: 'initial');
    addTearDown(controller.dispose);
    final formKey = GlobalKey<FormState>();
    String? saved;
    late StateSetter setHostState;
    var controlled = true;

    await tester.pumpWidget(
      CupertinoApp(
        home: CupertinoPageScaffold(
          child: StatefulBuilder(
            builder: (context, setState) {
              setHostState = setState;
              return Form(
                key: formKey,
                child: AdaptiveTextFormField(
                  controller: controlled ? controller : null,
                  onSaved: (value) => saved = value,
                ),
              );
            },
          ),
        ),
      ),
    );

    formKey.currentState!.save();
    expect(saved, 'initial');

    controller.text = 'updated externally';
    await tester.pump();
    formKey.currentState!.save();
    expect(saved, 'updated externally');

    formKey.currentState!.reset();
    await tester.pump();
    expect(controller.text, 'initial');
    formKey.currentState!.save();
    expect(saved, 'initial');

    controller.text = 'handoff value';
    await tester.pump();
    setHostState(() => controlled = false);
    await tester.pump();
    final field = tester.widget<CupertinoTextField>(
      find.byType(CupertinoTextField),
    );
    expect(field.controller?.text, 'handoff value');
    formKey.currentState!.save();
    expect(saved, 'handoff value');
  });

  testWidgets('Material text fields retain adaptive decoration inputs', (
    tester,
  ) async {
    PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.android;
    const prefixKey = ValueKey<String>('material-prefix');
    const suffixKey = ValueKey<String>('material-suffix');

    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: AdaptiveTextField(
            placeholder: 'Search',
            prefixIcon: Icon(Icons.search, key: prefixKey),
            suffixIcon: Icon(Icons.close, key: suffixKey),
            padding: EdgeInsets.all(19),
          ),
        ),
      ),
    );

    final field = tester.widget<TextField>(find.byType(TextField));
    expect(field.decoration?.hintText, 'Search');
    expect(field.decoration?.prefixIcon?.key, prefixKey);
    expect(field.decoration?.suffixIcon?.key, suffixKey);
    expect(field.decoration?.contentPadding, const EdgeInsets.all(19));
  });

  testWidgets('button fallbacks preserve symbols and readable foregrounds', (
    tester,
  ) async {
    PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.iOS;
    PlatformUiCapabilities.debugIOSMajorVersionOverride = 25;
    await tester.pumpWidget(
      CupertinoApp(
        home: CupertinoPageScaffold(
          child: AdaptiveButton.sfSymbol(
            onPressed: () {},
            sfSymbol: const SFSymbol('magnifyingglass'),
          ),
        ),
      ),
    );
    expect(find.byIcon(CupertinoIcons.search), findsOneWidget);
    expect(find.byIcon(CupertinoIcons.circle_fill), findsNothing);

    PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.android;
    const background = Color(0xff0066cc);
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(
          colorScheme: ColorScheme.fromSeed(seedColor: background),
        ),
        home: Scaffold(
          body: AdaptiveButton(
            onPressed: () {},
            label: 'Continue',
            color: background,
          ),
        ),
      ),
    );
    final label = tester.widget<Text>(find.text('Continue'));
    final foreground = label.style?.color;
    expect(foreground, isNotNull);
    final lighter =
        foreground!.computeLuminance() > background.computeLuminance()
        ? foreground.computeLuminance()
        : background.computeLuminance();
    final darker = foreground.computeLuminance() > background.computeLuminance()
        ? background.computeLuminance()
        : foreground.computeLuminance();
    expect((lighter + 0.05) / (darker + 0.05), greaterThanOrEqualTo(4.5));
  });
}

void _discardIndex(int _) {}
