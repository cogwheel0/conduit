import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:conduit/features/navigation/widgets/responsive_drawer_layout.dart';
import 'package:conduit/shared/widgets/horizontal_gesture_ownership.dart';
import 'package:conduit/shared/widgets/sidebar_layout_contract.dart';

const drawerTestMobileSize = Size(390, 844);
const drawerTestTabletSize = Size(1024, 1366);
const drawerTestVibrateChannel = MethodChannel('vibrate');
// Twelve columns of long cells: wider than an 800pt surface even with every
// column squeezed to a readable width, in the test font and in the real one that
// another file of the shard may have loaded, so the table scrolls sideways.
const drawerTestWideMarkdownTable = '''
| Provider | Management experience | Deployment options | Access control | Audit logging | Support | Directory synchronization | Session management | Recovery options | Notification channels | Customization | Documentation |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| Example Identity Provider | Polished administrative interface | Docker Compose, Helm, and Kubernetes | OAuth, OIDC, SAML, and role-based access control | Searchable audit trail with export to object storage | Community forum and commercial support contracts | Scheduled synchronization with several directories | Devices and sessions listed for every person | Recovery codes and administrator assistance | Messages by mail and by webhook | Themes and translated templates for every page | Reference, tutorials, and worked examples |
''';

class DrawerTestRecordedPlatformCall {
  const DrawerTestRecordedPlatformCall(this.method, this.arguments);

  final String method;
  final Object? arguments;

  @override
  String toString() => 'DrawerTestRecordedPlatformCall($method, $arguments)';
}

Future<List<DrawerTestRecordedPlatformCall>> drawerTestRecordPlatformCalls(
  Future<void> Function() action,
) async {
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final calls = <DrawerTestRecordedPlatformCall>[];

  messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
    calls.add(DrawerTestRecordedPlatformCall(call.method, call.arguments));
    return null;
  });
  messenger.setMockMethodCallHandler(drawerTestVibrateChannel, (call) async {
    calls.add(
      DrawerTestRecordedPlatformCall('vibrate:${call.method}', call.arguments),
    );
    return null;
  });

  try {
    await action();
  } finally {
    messenger.setMockMethodCallHandler(SystemChannels.platform, null);
    messenger.setMockMethodCallHandler(drawerTestVibrateChannel, null);
  }

  return calls;
}

Future<void> drawerTestRecordPlatformCallsDuring(
  Future<void> Function(List<DrawerTestRecordedPlatformCall> calls) action,
) async {
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final calls = <DrawerTestRecordedPlatformCall>[];

  messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
    calls.add(DrawerTestRecordedPlatformCall(call.method, call.arguments));
    return null;
  });
  messenger.setMockMethodCallHandler(drawerTestVibrateChannel, (call) async {
    calls.add(
      DrawerTestRecordedPlatformCall('vibrate:${call.method}', call.arguments),
    );
    return null;
  });

  try {
    await action(calls);
  } finally {
    messenger.setMockMethodCallHandler(SystemChannels.platform, null);
    messenger.setMockMethodCallHandler(drawerTestVibrateChannel, null);
  }
}

/// The light taps the sliding sidebar's drawer plays when it settles.
Iterable<DrawerTestRecordedPlatformCall> drawerTestLightSettleHapticCalls(
  List<DrawerTestRecordedPlatformCall> calls,
) => calls.where(
  (call) =>
      call.method == 'HapticFeedback.vibrate' &&
      call.arguments == 'HapticFeedbackType.lightImpact',
);

/// Every haptic the drawer could play, of any strength, so a test expecting
/// silence catches a tap however light.
Iterable<DrawerTestRecordedPlatformCall> drawerTestSettleHapticCalls(
  List<DrawerTestRecordedPlatformCall> calls,
) => calls.where(
  (call) =>
      call.method == 'HapticFeedback.vibrate' ||
      call.method.startsWith('vibrate:'),
);

Widget drawerTestBuildHarness({
  required Size size,
  GlobalKey<ResponsiveDrawerLayoutState>? layoutKey,
  Widget? child,
  Widget? drawer,
  double edgeFraction = 0.5,
  VoidCallback? onOpenStart,
  bool settleHaptics = false,
  bool tabletDismissible = true,
  bool tabletInitiallyDocked = true,
  double tabletDrawerWidth = 320,
  bool tabletResizable = false,
  ValueChanged<double>? onTabletDrawerWidthChanged,
  TextDirection textDirection = TextDirection.ltr,
  double? layoutWidth,
  ExternalDrawer? externalDrawer,
  MediaQueryData? mediaQuery,
}) {
  final content = Directionality(
    textDirection: textDirection,
    child: MediaQuery(
      data: mediaQuery ?? MediaQueryData(size: size),
      child: ResponsiveDrawerLayout(
        key: layoutKey,
        edgeFraction: edgeFraction,
        onOpenStart: onOpenStart,
        settleHaptics: settleHaptics,
        externalDrawer: externalDrawer,
        tabletDismissible: tabletDismissible,
        tabletInitiallyDocked: tabletInitiallyDocked,
        tabletDrawerWidth: tabletDrawerWidth,
        tabletResizable: tabletResizable,
        onTabletDrawerWidthChanged: onTabletDrawerWidthChanged,
        tabletResizeSemanticsLabel: 'Resize sidebar',
        tabletResizeSemanticsHint: 'Double tap to reset',
        tabletResizeSemanticsValueBuilder: (width) => '${width.round()} points',
        drawer:
            drawer ??
            const ColoredBox(
              key: ValueKey('drawer'),
              color: Colors.blue,
              child: SizedBox.expand(),
            ),
        child:
            child ??
            const ColoredBox(
              key: ValueKey('content'),
              color: Colors.orange,
              child: SizedBox.expand(),
            ),
      ),
    ),
  );
  return MaterialApp(
    home: Align(
      alignment: Alignment.topLeft,
      child: SizedBox(width: layoutWidth, child: content),
    ),
  );
}

/// A drawer drawn outside Flutter, recording what the layout asks of it.
class DrawerTestExternalDrawer implements ExternalDrawer {
  final List<String> calls = [];
  final List<double> offsets = [];
  double? endVelocity;
  bool shown = false;

  @override
  bool get isOpen => shown;

  @override
  void open(TextDirection direction) {
    calls.add('open');
    shown = true;
  }

  @override
  void close() {
    calls.add('close');
    shown = false;
  }

  /// Closing takes until this completes.
  Completer<void>? leaving;

  @override
  Future<void> closeAndWait() async {
    if (!shown) return;
    calls.add('close');
    await leaving?.future;
    shown = false;
  }

  @override
  void dragStarted(TextDirection direction) {
    calls.add('start');
    shown = true;
  }

  @override
  void dragMoved(double offset, Duration timeStamp) => offsets.add(offset);

  @override
  void dragEnded(double velocity) {
    calls.add('end');
    endVelocity = velocity;
  }
}

class DrawerTestDrawerCompositionProbe extends StatelessWidget {
  const DrawerTestDrawerCompositionProbe({super.key});

  @override
  Widget build(BuildContext context) {
    return Text(
      DrawerChromeCompositionScope.shouldCompose(context)
          ? 'drawer-chrome-active'
          : 'drawer-chrome-inactive',
    );
  }
}

Widget drawerTestBuildEagerGestureOwner() {
  return RawGestureDetector(
    behavior: HitTestBehavior.opaque,
    gestures: <Type, GestureRecognizerFactory>{
      EagerGestureRecognizer:
          GestureRecognizerFactoryWithHandlers<EagerGestureRecognizer>(
            EagerGestureRecognizer.new,
            (_) {},
          ),
    },
    child: const ColoredBox(
      key: ValueKey('eager-gesture-owner'),
      color: Colors.orange,
      child: SizedBox.expand(),
    ),
  );
}

Future<void> drawerTestLongPressDrag(
  WidgetTester tester,
  Offset start,
  Offset delta,
) async {
  final gesture = await tester.startGesture(start);
  await tester.pump(kLongPressTimeout + const Duration(milliseconds: 100));
  await gesture.moveBy(delta);
  await tester.pump();
  await gesture.up();
  await tester.pumpAndSettle();
}

Future<void> drawerTestWithTargetPlatform(
  TargetPlatform platform,
  Future<void> Function() action,
) async {
  debugDefaultTargetPlatformOverride = platform;
  try {
    await action();
  } finally {
    debugDefaultTargetPlatformOverride = null;
  }
}

Widget drawerTestBuildHorizontalScrollableContent({
  ScrollController? controller,
  Key? key,
}) {
  return ColoredBox(
    color: Colors.orange,
    child: HorizontalScrollGestureBoundary(
      child: SingleChildScrollView(
        key: key,
        controller: controller,
        scrollDirection: Axis.horizontal,
        child: const SizedBox(
          width: 1200,
          height: 844,
          child: ColoredBox(color: Colors.deepOrange),
        ),
      ),
    ),
  );
}

Future<void> drawerTestOpenDrawer(
  WidgetTester tester,
  GlobalKey<ResponsiveDrawerLayoutState> layoutKey,
) async {
  layoutKey.currentState!.open();
  await tester.pumpAndSettle();
}
