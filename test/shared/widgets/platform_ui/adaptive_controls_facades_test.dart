import 'dart:io';

import 'package:conduit/shared/widgets/closes_for_chat.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:cupertino_native_better/cupertino_native_better.dart'
    show PlatformVersion;
import 'package:cupertino_ui/cupertino_ui.dart' show CupertinoActivityIndicator;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  tearDown(PlatformUiCapabilities.resetDebugOverrides);

  for (final platform in [TargetPlatform.android, TargetPlatform.iOS]) {
    testWidgets('a menu closes when a chat has to be seen, on ${platform.name}', (
      tester,
    ) async {
      PlatformUiCapabilities.debugPlatformOverride = platform;
      PlatformUiCapabilities.debugIOSMajorVersionOverride = 18;
      PlatformUiCapabilities.debugNativeIOS26Override = false;
      final chosen = <int>[];
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: AdaptivePopupMenuButton.text<int>(
              label: 'Speed',
              items: const [
                AdaptivePopupMenuItem<int>(label: 'Slow', value: 1),
                AdaptivePopupMenuItem<int>(label: 'Fast', value: 2),
              ],
              onSelected: (_, item) => chosen.add(item.value!),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Speed'));
      await tester.pumpAndSettle();
      final menu = ModalRoute.of(tester.element(find.text('Fast')))!;
      expect(menu.settings, isA<ClosesForChat>());
      menu.navigator!.pop();
      await tester.pumpAndSettle();
      expect(chosen, isEmpty);
    });
  }

  testWidgets('covered routes hide native buttons beneath dialogs', (
    tester,
  ) async {
    PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.iOS;
    PlatformUiCapabilities.debugIOSMajorVersionOverride = 26;
    PlatformUiCapabilities.debugNativeIOS26Override = true;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: AdaptiveButton(label: 'Take control', onPressed: () {}),
        ),
      ),
    );
    expect(find.byType(CNButton), findsOneWidget);
    final context = tester.element(find.byType(AdaptiveButton));
    final dialog = showDialog<void>(
      context: context,
      builder: (_) => const AlertDialog(content: Text('Input')),
    );
    await tester.pumpAndSettle();
    expect(find.byType(CNButton), findsNothing);
    expect(find.byType(CNButton, skipOffstage: false), findsOneWidget);
    Navigator.of(context).pop();
    await tester.pumpAndSettle();
    await dialog;
    expect(find.byType(CNButton), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 1));
  });

  testWidgets('a native glass button already on screen takes its new name', (
    tester,
  ) async {
    PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.iOS;
    PlatformUiCapabilities.debugIOSMajorVersionOverride = 26;
    PlatformUiCapabilities.debugNativeIOS26Override = true;
    final messenger = tester.binding.defaultBinaryMessenger;
    var made = 0;
    String? name;
    addTearDown(
      () => messenger.setMockMethodCallHandler(
        SystemChannels.platform_views,
        null,
      ),
    );
    messenger.setMockMethodCallHandler(SystemChannels.platform_views, (
      call,
    ) async {
      if (call.method != 'create') return null;
      made++;
      final arguments = call.arguments as Map;
      name =
          (const StandardMessageCodec().decodeMessage(
                ByteData.sublistView(arguments['params'] as Uint8List),
              ) as Map)['semanticLabel']
              as String?;
      final button = MethodChannel('CupertinoNativeButton_${arguments['id']}');
      addTearDown(() => messenger.setMockMethodCallHandler(button, null));
      messenger.setMockMethodCallHandler(button, (call) async {
        if (call.method == 'setSemanticLabel') {
          name = (call.arguments as Map)['label'] as String?;
        }
        return null;
      });
      return null;
    });

    for (final label in ['Scroll to Bottom', 'Nach unten scrollen', null]) {
      await tester.pumpWidget(
        MaterialApp(
          home: Center(
            child: NativeGlassIconButton(
              onPressed: () {},
              symbol: const SFSymbol('chevron.down'),
              dimension: 44,
              semanticLabel: label,
            ),
          ),
        ),
      );
      await tester.pump();
      expect(name, label);
    }
    expect(made, 1);
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  // The native button holds a title sent with a width until it has that
  // width, or 0.3 s; a later title sent without one is shown at once.
  testWidgets(
    'a native button as wide as its parent shows its last label after a quick '
    'busy state',
    (tester) async {
      PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.iOS;
      PlatformUiCapabilities.debugIOSMajorVersionOverride = 26;
      PlatformUiCapabilities.debugNativeIOS26Override = true;
      // The suite's own setting is the package's fallbacks.
      PlatformVersion.debugForceFallbacks = false;
      addTearDown(() => PlatformVersion.debugForceFallbacks = true);
      String? shown;
      final titles = <String>[];
      final messenger = tester.binding.defaultBinaryMessenger;
      Map<String, double> sizeOf(String? title) => {
        'width': 10.0 * (title?.length ?? 0),
        'height': 40,
      };
      Future<Object?> native(MethodCall call) async {
        final arguments = call.arguments;
        switch (call.method) {
          case 'getIntrinsicSize':
            return sizeOf(shown);
          case 'measureTitle':
            return sizeOf((arguments as Map)['title'] as String);
          case 'setButtonTitle':
            final title = (arguments as Map)['title'] as String;
            final width = arguments['atWidth'] as double?;
            if (width != null && width != 300) {
              await Future<void>.delayed(const Duration(milliseconds: 300));
            }
            titles.add(shown = title);
        }
        return null;
      }

      addTearDown(
        () => messenger.setMockMethodCallHandler(
          SystemChannels.platform_views,
          null,
        ),
      );
      messenger.setMockMethodCallHandler(SystemChannels.platform_views, (
        call,
      ) async {
        if (call.method == 'create') {
          final button = MethodChannel(
            'CupertinoNativeButton_${(call.arguments as Map)['id']}',
          );
          addTearDown(() => messenger.setMockMethodCallHandler(button, null));
          messenger.setMockMethodCallHandler(button, native);
        }
        return null;
      });

      Future<void> show(String label) async {
        await tester.pumpWidget(
          MaterialApp(
            home: Center(
              child: SizedBox(
                width: 300,
                child: AdaptiveButton(
                  label: label,
                  onPressed: () {},
                  padding: const EdgeInsets.all(8),
                  minSize: const Size(300, 50),
                ),
              ),
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 50));
      }

      shown = 'Connect';
      await show('Connect');
      await show('Connecting…');
      await show('Connect');
      await tester.pump(const Duration(seconds: 1));

      expect(titles, contains('Connecting…'));
      expect(shown, 'Connect');
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 1));
    },
    variant: TargetPlatformVariant.only(TargetPlatform.iOS),
    // The package shows its native button only on an Apple host.
    skip: !Platform.isMacOS,
  );

  testWidgets('a native button is sized to its label only where its parent '
      'leaves the width open', (tester) async {
    PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.iOS;
    PlatformUiCapabilities.debugIOSMajorVersionOverride = 26;
    PlatformUiCapabilities.debugNativeIOS26Override = true;
    for (final width in [300.0, null]) {
      await tester.pumpWidget(
        MaterialApp(
          home: Center(
            child: SizedBox(
              width: width,
              child: AdaptiveButton(label: 'Connect', onPressed: () {}),
            ),
          ),
        ),
      );
      expect(
        tester.widget<CNButton>(find.byType(CNButton)).config.shrinkWrap,
        width == null,
      );
    }
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 1));
  });

  for (final brightness in Brightness.values) {
    testWidgets(
      'Android filled controls retain readable labels in $brightness',
      (tester) async {
        PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.android;
        final colors = ColorScheme.fromSeed(
          seedColor: Colors.blue,
          brightness: brightness,
        );
        await tester.pumpWidget(
          MaterialApp(
            theme: ThemeData(colorScheme: colors),
            home: Scaffold(
              body: AdaptiveButton(
                onPressed: () {},
                label: 'Take control',
                sfSymbol: const SFSymbol('hand.tap'),
              ),
            ),
          ),
        );
        final button = tester.widget<ElevatedButton>(
          find.byType(ElevatedButton),
        );
        expect(button.style!.backgroundColor!.resolve({}), colors.primary);
        expect(
          tester.widget<Text>(find.text('Take control')).style!.color,
          colors.onPrimary,
        );
        expect(find.byIcon(Icons.touch_app_outlined), findsOneWidget);
      },
    );
  }

  testWidgets('a chip needs no Material around it', (tester) async {
    var selected = false;
    await tester.pumpWidget(
      MaterialApp(
        home: Center(
          child: AdaptiveChip.choice(
            label: const Text('Mine'),
            selected: selected,
            onSelected: (value) => selected = value,
          ),
        ),
      ),
    );
    await tester.tap(find.text('Mine'));
    expect(selected, isTrue);
  });

  testWidgets(
    'Android chips keep selection, disabled state and separate deletion',
    (tester) async {
      final semantics = tester.ensureSemantics();
      try {
        PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.android;
        var selected = false;
        var changes = 0;
        var deletes = 0;
        var enabled = true;
        late StateSetter update;
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: StatefulBuilder(
                builder: (context, setState) {
                  update = setState;
                  return AdaptiveChip.input(
                    label: const Text('Tag'),
                    semanticLabel: 'Tag action',
                    selected: selected,
                    enabled: enabled,
                    onSelected: (value) => setState(() {
                      selected = value;
                      changes++;
                    }),
                    onDeleted: () => deletes++,
                  );
                },
              ),
            ),
          ),
        );
        await tester.tap(find.text('Tag'));
        await tester.pumpAndSettle();
        expect(selected, isTrue);
        expect(changes, 1);
        expect(
          tester.getSemantics(find.bySemanticsLabel('Tag action')),
          isSemantics(
            label: 'Tag action',
            isButton: true,
            isSelected: true,
            hasTapAction: true,
          ),
        );
        await tester.tap(
          find.byWidgetPredicate(
            (widget) => widget is Tooltip && widget.message == 'Delete',
          ),
        );
        expect(deletes, 1);
        expect(changes, 1);
        update(() => enabled = false);
        await tester.pumpAndSettle();
        await tester.tap(find.text('Tag'));
        expect(changes, 1);
        expect(
          tester.widget<InputChip>(find.byType(InputChip)).onDeleted,
          isNull,
        );
      } finally {
        semantics.dispose();
      }
    },
  );

  for (final platform in [TargetPlatform.iOS, TargetPlatform.android]) {
    testWidgets('button names retain activation on ${platform.name}', (
      tester,
    ) async {
      PlatformUiCapabilities.debugPlatformOverride = platform;
      PlatformUiCapabilities.debugIOSMajorVersionOverride = 25;
      final semantics = tester.ensureSemantics();
      try {
        var presses = 0;
        var enabled = true;
        late StateSetter update;
        await tester.pumpWidget(
          MaterialApp(
            theme: ThemeData(platform: platform),
            home: Scaffold(
              body: StatefulBuilder(
                builder: (context, setState) {
                  update = setState;
                  return AdaptiveButton(
                    label: 'Visible',
                    semanticLabel: 'Submit',
                    enabled: enabled,
                    onPressed: () => presses++,
                  );
                },
              ),
            ),
          ),
        );
        expect(
          tester.getSemantics(find.bySemanticsLabel('Submit')),
          isSemantics(label: 'Submit', isButton: true, hasTapAction: true),
        );
        await tester.tap(find.text('Visible'));
        await tester.pumpAndSettle();
        expect(presses, 1);
        update(() => enabled = false);
        await tester.pumpAndSettle();
        expect(
          tester.getSemantics(find.bySemanticsLabel('Submit')),
          isSemantics(label: 'Submit', isButton: true),
        );
        await tester.tap(find.text('Visible'));
        await tester.pumpAndSettle();
        expect(presses, 1);
      } finally {
        semantics.dispose();
      }
    });

    testWidgets(
      'segments reject missing or duplicate choices on ${platform.name}',
      (tester) async {
        for (final segments in <List<AdaptiveSegment<int>>>[
          [],
          [const AdaptiveSegment(value: 1, label: Text('Only'))],
          [
            const AdaptiveSegment(value: 1, label: Text('One')),
            const AdaptiveSegment(value: 1, label: Text('Duplicate')),
          ],
        ]) {
          await tester.pumpWidget(
            MaterialApp(
              theme: ThemeData(platform: platform),
              home: Scaffold(
                body: AdaptiveValueSegmentedControl<int>(
                  segments: segments,
                  value: 1,
                  onChanged: (_) {},
                ),
              ),
            ),
          );
          expect(tester.takeException(), isArgumentError);
        }
      },
    );

    testWidgets(
      'typed segments preserve labels and selection rules on ${platform.name}',
      (tester) async {
        final semantics = tester.ensureSemantics();
        try {
          var selected = 1;
          var enabled = true;
          final changes = <int>[];
          late StateSetter update;
          await tester.pumpWidget(
            MaterialApp(
              theme: ThemeData(platform: platform),
              home: Scaffold(
                body: StatefulBuilder(
                  builder: (context, setState) {
                    update = setState;
                    return AdaptiveValueSegmentedControl<int>(
                      value: selected,
                      segments: const [
                        AdaptiveSegment(
                          value: 1,
                          label: Text('One'),
                          icon: Icon(Icons.looks_one),
                          semanticLabel: 'First option',
                        ),
                        AdaptiveSegment(
                          value: 2,
                          label: Text('Two'),
                          semanticLabel: 'Second option',
                        ),
                        AdaptiveSegment(
                          value: 3,
                          label: Text('Disabled'),
                          enabled: false,
                        ),
                      ],
                      onChanged: enabled
                          ? (next) => setState(() {
                              selected = next;
                              changes.add(next);
                            })
                          : null,
                    );
                  },
                ),
              ),
            ),
          );
          expect(find.bySemanticsLabel('First option'), findsOneWidget);
          expect(find.byIcon(Icons.looks_one), findsOneWidget);
          expect(find.bySemanticsLabel('Second option'), findsOneWidget);
          expect(
            tester.getSemantics(find.bySemanticsLabel('Disabled')),
            isSemantics(isButton: true, isEnabled: false),
          );
          await tester.tap(find.text('Two'));
          await tester.pumpAndSettle();
          expect(selected, 2);
          expect(changes, [2]);
          expect(
            tester.getSemantics(find.bySemanticsLabel('Second option')),
            isSemantics(isSelected: true),
          );
          await tester.tap(find.text('Two'));
          await tester.tap(find.text('Disabled'));
          await tester.pumpAndSettle();
          expect(changes, [2]);
          update(() => enabled = false);
          await tester.pumpAndSettle();
          await tester.tap(find.text('One'));
          await tester.pumpAndSettle();
          expect(selected, 2);
          expect(changes, [2]);
        } finally {
          semantics.dispose();
        }
      },
    );
  }

  testWidgets('progress carries a known value and accessibility text', (
    tester,
  ) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: AdaptiveProgressIndicator.linear(
            value: 0.4,
            minHeight: 3,
            semanticLabel: 'Upload',
            semanticValue: '40%',
          ),
        ),
      ),
    );
    final indicator = tester.widget<LinearProgressIndicator>(
      find.byType(LinearProgressIndicator),
    );
    expect(indicator.value, 0.4);
    expect(indicator.semanticsLabel, 'Upload');
    expect(indicator.semanticsValue, '40%');
  });

  for (final platform in [TargetPlatform.iOS, TargetPlatform.android]) {
    testWidgets('activity progress keeps its radius on ${platform.name}', (
      tester,
    ) async {
      PlatformUiCapabilities.debugPlatformOverride = platform;
      const color = Color(0xFF3366CC);
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(platform: platform),
          home: const Scaffold(
            body: Center(
              child: AdaptiveProgressIndicator.activity(
                radius: 8,
                color: color,
              ),
            ),
          ),
        ),
      );
      final spinner = find.byType(CupertinoActivityIndicator);
      final indicator = tester.widget<CupertinoActivityIndicator>(spinner);
      expect(indicator.radius, 8);
      expect(indicator.color, color);
      expect(tester.getSize(spinner), const Size.square(16));
      expect(find.byType(CircularProgressIndicator), findsNothing);
    });
  }
}
