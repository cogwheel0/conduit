import 'dart:async';
import 'dart:io' show Platform;

import 'package:conduit/features/auth/widgets/auth_grouped_form.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/widgets/adaptive_toolbar_components.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:cupertino_native_better/cupertino_native_better.dart'
    show PlatformVersion;
import 'package:flutter/rendering.dart' show RenderUiKitView;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// A native button as the platform has it: what it was made from, changed by
/// what it was sent since.
class _NativeButton {
  _NativeButton(this.id, this.look);

  final int id;
  final Map<Object?, Object?> look;
}

void main() {
  late List<_NativeButton> made;
  // Made inside the test, on its clock.
  Completer<void>? held;

  setUp(() {
    made = [];
    held = null;
    PlatformVersion.debugOverrideVersions(iosVersion: 27);
    PlatformVersion.debugForceFallbacks = false;
    PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.iOS;
    PlatformUiCapabilities.debugIOSMajorVersionOverride = 27;
    PlatformUiCapabilities.debugNativeIOS26Override = true;
    final messenger = TestWidgetsFlutterBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform_views, (
      call,
    ) async {
      if (call.method != 'create') return null;
      final arguments = call.arguments as Map;
      final params = arguments['params'] as Uint8List;
      final button = _NativeButton(
        arguments['id'] as int,
        const StandardMessageCodec().decodeMessage(ByteData.sublistView(params))
            as Map<Object?, Object?>,
      );
      made.add(button);
      messenger.setMockMethodCallHandler(
        MethodChannel('${arguments['viewType']}_${button.id}'),
        (change) async {
          switch (change.method) {
            case 'setEnabled' || 'setStyle' || 'setItems':
              button.look.addAll(change.arguments as Map);
            case 'setButtonTitle':
              button.look['buttonTitle'] = (change.arguments as Map)['title'];
            case 'setSelectedIndex':
              button.look['selectedIndex'] = (change.arguments as Map)['index'];
          }
          return null;
        },
      );
      await (held ??= Completer<void>()).future;
      return null;
    });
  });
  tearDown(() {
    PlatformVersion.reset();
    PlatformVersion.debugForceFallbacks = true;
    PlatformUiCapabilities.resetDebugOverrides();
  });

  Future<void> pump(WidgetTester tester, Widget button) => tester.pumpWidget(
    MaterialApp(
      localizationsDelegates: conduitLocalizationsDelegates,
      home: Scaffold(body: Center(child: button)),
    ),
  );

  /// What the view on screen has for [key].
  Object? shown(WidgetTester tester, String key) {
    final view = tester.allRenderObjects.whereType<RenderUiKitView>().single;
    return made
        .singleWhere((button) => button.id == view.viewController.id)
        .look[key];
  }

  /// Until the platform's answers have all been taken: they ask for no frame.
  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 5; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  final variant = TargetPlatformVariant.only(TargetPlatform.iOS);

  // The package builds its native views on a Mac only, so the ones below run
  // there; this holds the same rule on every host.
  testWidgets('a native view whose look changes is made anew only while the '
      'platform still makes it', (tester) async {
    Future<void> show(String look, {String other = ''}) => pump(
      tester,
      NativeViewHost(
        look: look,
        child: UiKitView(
          viewType: 'Plain',
          creationParams: {'look': look, 'other': other},
          creationParamsCodec: const StandardMessageCodec(),
        ),
      ),
    );

    await show('off');
    await show('off', other: 'handler');
    expect(made, hasLength(1));
    await show('on');
    held!.complete();
    await settle(tester);
    expect(shown(tester, 'look'), 'on');
    expect(made, hasLength(2));

    await show('off');
    await settle(tester);
    expect(made, hasLength(2));
  }, variant: variant);

  AuthPrimaryButton connect({required bool ready, bool busy = false}) =>
      AuthPrimaryButton(
        label: 'Connect',
        busyLabel: 'Connecting',
        busy: busy,
        onPressed: ready ? () {} : null,
      );

  testWidgets(
    'a button that changes while the platform still makes it '
    'shows the change',
    (tester) async {
      await pump(tester, connect(ready: false));
      expect(made.single.look['enabled'], isFalse);
      expect(made.single.look['buttonStyle'], 'glass');

      await pump(tester, connect(ready: true));
      held!.complete();
      await settle(tester);
      expect(shown(tester, 'enabled'), isTrue);
      expect(shown(tester, 'buttonStyle'), 'prominentGlass');

      // Made: from here on it is told, and stays the same button.
      final count = made.length;
      await pump(tester, connect(ready: true, busy: true));
      await settle(tester);
      expect(shown(tester, 'buttonTitle'), 'Connecting…');
      await pump(tester, connect(ready: false));
      await settle(tester);
      expect(shown(tester, 'enabled'), isFalse);
      expect(shown(tester, 'buttonStyle'), 'glass');
      expect(made, hasLength(count));
    },
    variant: variant,
    skip: !Platform.isMacOS,
  );

  testWidgets(
    'a new handler alone does not make the button anew',
    (tester) async {
      await pump(tester, connect(ready: true));
      await pump(tester, connect(ready: true));
      held!.complete();
      await settle(tester);
      expect(made, hasLength(1));
    },
    variant: variant,
    skip: !Platform.isMacOS,
  );

  testWidgets(
    'so does a toolbar button',
    (tester) async {
      Widget button({required bool enabled}) => ConduitAdaptiveAppBarIconButton(
        icon: Icons.auto_awesome_outlined,
        iosSymbol: 'sparkles',
        semanticLabel: 'Add from Catalog',
        onPressed: enabled ? () {} : null,
      );
      await pump(tester, button(enabled: false));
      await pump(tester, button(enabled: true));
      held!.complete();
      await settle(tester);
      expect(shown(tester, 'enabled'), isTrue);
    },
    variant: variant,
    skip: !Platform.isMacOS,
  );

  testWidgets(
    'a segment chosen while the platform still makes the control is the one '
    'it shows',
    (tester) async {
      Widget segments(List<String> labels, int selected) =>
          AdaptiveSegmentedControl(
            labels: labels,
            selectedIndex: selected,
            onValueChanged: (_) {},
          );
      await pump(tester, segments(['Password', 'Token'], 0));
      await pump(tester, segments(['Password', 'Token'], 0));
      expect(made, hasLength(1));
      await pump(tester, segments(['Password', 'Token', 'SSO'], 2));
      held!.complete();
      await settle(tester);
      expect(shown(tester, 'labels'), ['Password', 'Token', 'SSO']);
      expect(shown(tester, 'selectedIndex'), 2);

      final count = made.length;
      await pump(tester, segments(['Password', 'Token', 'SSO'], 1));
      await settle(tester);
      expect(shown(tester, 'selectedIndex'), 1);
      expect(made, hasLength(count));
    },
    variant: variant,
    skip: !Platform.isMacOS,
  );

  testWidgets(
    'a menu row that becomes available while the platform still makes the '
    'button can be chosen',
    (tester) async {
      Widget menu({required bool ready}) =>
          AdaptivePopupMenuButton.icon<String>(
            icon: 'ellipsis',
            semanticLabel: 'More',
            items: [
              AdaptivePopupMenuSection<String>(
                items: [
                  AdaptivePopupMenuItem<String>(
                    label: 'Regenerate',
                    icon: 'arrow.clockwise',
                    value: 'regenerate',
                    enabled: ready,
                  ),
                ],
              ),
            ],
            onSelected: (_, _) {},
          );
      Object? available() =>
          (((shown(tester, 'submenus')! as List).single as Map)['enabled']
                  as List)
              .single;

      await pump(tester, menu(ready: false));
      await pump(tester, menu(ready: false));
      expect(made, hasLength(1));
      await pump(tester, menu(ready: true));
      held!.complete();
      await settle(tester);
      expect(available(), isTrue);

      final count = made.length;
      await pump(tester, menu(ready: false));
      await settle(tester);
      expect(available(), isFalse);
      expect(made, hasLength(count));
    },
    variant: variant,
    skip: !Platform.isMacOS,
  );
}
