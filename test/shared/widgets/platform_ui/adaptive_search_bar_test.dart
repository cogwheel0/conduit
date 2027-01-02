import 'package:conduit/shared/theme/theme_extensions.dart';
import 'package:conduit/shared/widgets/conduit_components.dart';
import 'package:conduit/shared/widgets/legacy_design_compatibility.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:cupertino_native_better/cupertino_native_better.dart'
    show CNSearchBar;
import 'package:cupertino_ui/cupertino_ui.dart' show CupertinoButton;
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../../../support/hint_whole.dart';
import '../../../support/native_platform_views.dart';

// The package draws CNSearchBar natively or as a Flutter fallback depending on
// the host running the test, so these tests drive the bar through its
// callbacks, which both report through, and never look inside it.
void main() {
  setUp(() {
    stubNativePlatformViews();
    PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.iOS;
    PlatformUiCapabilities.debugIOSMajorVersionOverride = 26;
    PlatformUiCapabilities.debugNativeIOS26Override = true;
  });
  tearDown(PlatformUiCapabilities.resetDebugOverrides);

  final ios = TargetPlatformVariant.only(TargetPlatform.iOS);

  Widget host(Widget child) => MaterialApp(
    builder: (context, child) => LegacyDesignCompatibility(child: child!),
    home: Scaffold(
      body: Padding(padding: const EdgeInsets.all(16), child: child),
    ),
  );

  // The package holds glass back for 500 ms after its first platform view.
  Future<void> show(WidgetTester tester, Widget field) async {
    await tester.pumpWidget(host(field));
    await tester.pump(const Duration(milliseconds: 500));
  }

  final searchBar = find.byType(CNSearchBar);
  final flutterField = find.byType(EditableText);
  CNSearchBar bar(WidgetTester tester) => tester.widget<CNSearchBar>(searchBar);

  testWidgets('iOS 26 uses the system search bar, set up to keep its text', (
    tester,
  ) async {
    final controller = TextEditingController();
    addTearDown(controller.dispose);
    final focusNode = FocusNode();
    addTearDown(focusNode.dispose);
    await show(tester, _field(controller, focus: focusNode));

    expect(bar(tester).placeholder, 'Search things');
    expect(bar(tester).expandable, isFalse);
    expect(bar(tester).expandedHeight, TouchTarget.minimum);
    // The app's text and focus reach the field through its controller.
    expect(bar(tester).controller, isNotNull);
    // Cancel would collapse a bar that cannot expand again, and a bar hidden
    // under a modal comes back without its text.
    expect(bar(tester).showCancelButton, isFalse);
    expect(bar(tester).autoHideOnModal, isFalse);
  }, variant: ios);

  testWidgets('an opt-out or older iOS keep the Flutter field', (tester) async {
    final controller = TextEditingController();
    addTearDown(controller.dispose);

    await show(tester, _field(controller, native: false));
    expect(searchBar, findsNothing);
    expect(flutterField, findsOneWidget);

    PlatformUiCapabilities.debugIOSMajorVersionOverride = 25;
    PlatformUiCapabilities.debugNativeIOS26Override = false;
    await show(tester, _field(controller));
    expect(searchBar, findsNothing);
  }, variant: ios);

  testWidgets('each edit fills the controller and is reported, clearing too', (
    tester,
  ) async {
    final controller = TextEditingController();
    addTearDown(controller.dispose);
    final changes = <String>[];
    var clears = 0;
    await show(
      tester,
      _field(controller, onChanged: changes.add, onClear: () => clears++),
    );

    bar(tester).onChanged!('a');
    bar(tester).onChanged!('ab');
    expect(controller.text, 'ab');
    expect(controller.selection, const TextSelection.collapsed(offset: 2));

    // The clear button empties the field; as the iOS Flutter field does, the
    // empty text is reported as an edit.
    bar(tester).onChanged!('');
    expect(controller.text, isEmpty);
    expect(changes, ['a', 'ab', '']);
    expect(clears, 0);
  }, variant: ios);

  testWidgets('text the app sets goes to the field and is not reported back', (
    tester,
  ) async {
    final saved = TextEditingController(text: 'saved query');
    addTearDown(saved.dispose);
    final changes = <String>[];
    await show(tester, _field(saved, onChanged: changes.add));

    // A saved query no longer needs the Flutter field.
    expect(searchBar, findsOneWidget);
    // The field reports the text it was given; the app knows it already.
    bar(tester).onChanged!('saved query');
    expect(changes, isEmpty);
    // What the person types from there is theirs.
    bar(tester).onChanged!('saved query 2');
    expect(changes, ['saved query 2']);
    expect(saved.text, 'saved query 2');

    saved.clear();
    await tester.pump();
    bar(tester).onChanged!('');
    expect(changes, ['saved query 2']);
  }, variant: ios);

  testWidgets(
    'the focus node stands for the field, and a dragged list takes it away',
    (tester) async {
      final controller = TextEditingController();
      addTearDown(controller.dispose);
      final focusNode = FocusNode();
      addTearDown(focusNode.dispose);
      await show(
        tester,
        Column(
          children: [
            _field(controller, focus: focusNode),
            Expanded(
              child: ListView(
                key: const ValueKey('results'),
                keyboardDismissBehavior:
                    ScrollViewKeyboardDismissBehavior.onDrag,
                children: [
                  for (var i = 0; i < 40; i++)
                    SizedBox(height: 48, child: Text('Result $i')),
                ],
              ),
            ),
          ],
        ),
      );

      // Asking for focus asks the native field for its keyboard, which a
      // caller can do only once the node is in the tree.
      expect(focusNode.context, isNotNull);
      focusNode.requestFocus();
      await tester.pump();
      expect(focusNode.hasFocus, isTrue);

      // Dragging the results takes focus from the node, which tells the
      // native field to put its keyboard away.
      await tester.drag(
        find.byKey(const ValueKey('results')),
        const Offset(0, -200),
      );
      await tester.pump();
      expect(focusNode.hasFocus, isFalse);

      // A tap on the field, which focuses it natively, focuses the node
      // too, so the next drag reaches the field as well.
      await tester.tap(searchBar);
      await tester.pump();
      expect(focusNode.hasFocus, isTrue);
      await tester.drag(
        find.byKey(const ValueKey('results')),
        const Offset(0, 200),
      );
      await tester.pump();
      expect(focusNode.hasFocus, isFalse);
    },
    variant: ios,
  );

  testWidgets(
    'texts the app sets in quick succession are not reported as edits',
    (tester) async {
      final query = TextEditingController();
      addTearDown(query.dispose);
      final changes = <String>[];
      await show(tester, _field(query, onChanged: changes.add));

      // The field reports back each text the app gives it, as the native
      // field does once it has taken it; the package's Flutter fallback,
      // which tests get, reports it at once.
      query.text = 'alpha';
      query.text = 'beta';
      await tester.pump();
      // A text sent again reports nothing new.
      bar(tester).onChanged!('beta');
      expect(changes, isEmpty);
      expect(query.text, 'beta');

      // An edit is still the person's.
      bar(tester).onChanged!('beta 2');
      expect(changes, ['beta 2']);
      expect(query.text, 'beta 2');
    },
    variant: ios,
  );

  testWidgets(
    'text replaced before the field could take it does not hide an edit',
    (tester) async {
      final query = TextEditingController(text: 'draft');
      addTearDown(query.dispose);
      final changes = <String>[];
      // The first text is set before the field exists, then replaced.
      await tester.pumpWidget(host(_field(query, onChanged: changes.add)));
      query.clear();
      await tester.pump(const Duration(milliseconds: 500));

      // Typing that same text later is the person's edit.
      bar(tester).onChanged!('draft');
      expect(changes, ['draft']);
      expect(query.text, 'draft');
    },
    variant: ios,
  );

  testWidgets('a new placeholder replaces the field and keeps the query', (
    tester,
  ) async {
    final controller = TextEditingController();
    addTearDown(controller.dispose);
    final changes = <String>[];
    await show(tester, _field(controller, onChanged: changes.add));
    bar(tester).onChanged!('ada');
    final typedInto = tester.state(searchBar);

    // The native placeholder is fixed when the field is created.
    await show(
      tester,
      _field(controller, onChanged: changes.add, hint: 'Search groups'),
    );
    expect(tester.state(searchBar), isNot(same(typedInto)));
    expect(bar(tester).placeholder, 'Search groups');
    expect(controller.text, 'ada');
    // The new field reports the query it was given; it is not an edit.
    bar(tester).onChanged!('ada');
    expect(changes, ['ada']);
  }, variant: ios);

  testWidgets(
    "the field is as high as large words need, and a bar's holds its "
    'words at the largest size it has room for',
    (tester) async {
      final controller = TextEditingController(text: 'Tides');
      addTearDown(controller.dispose);
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      PlatformUiCapabilities.resetDebugOverrides();
      final field = find.byType(ConduitGlassSearchField);
      for (final (scale, inBar) in [
        (1.0, false),
        (1.3, false),
        (2.0, false),
        (3.1, false),
        (3.1, true),
      ]) {
        tester.platformDispatcher.textScaleFactorTestValue = scale;
        final shown = _field(controller, native: false);
        await show(
          tester,
          Align(
            alignment: Alignment.topCenter,
            child: inBar
                ? MediaQuery.withClampedTextScaling(
                    maxScaleFactor:
                        ConduitGlassSearchField.barMaxTextScaleFactor,
                    child: shown,
                  )
                : shown,
          ),
        );
        final box = tester.getRect(field);
        final words = tester.renderObject<RenderEditable>(
          find.byElementPredicate((e) => e.renderObject is RenderEditable).last,
        );
        final top = words.localToGlobal(Offset.zero).dy;
        final reason = '$scale ${inBar ? 'in a bar' : ''}';
        expect(
          box.height,
          scale <= 1.3 || inBar ? TouchTarget.minimum : greaterThan(44),
          reason: reason,
        );
        expect(top, greaterThanOrEqualTo(box.top), reason: reason);
        expect(
          top + words.preferredLineHeight,
          lessThanOrEqualTo(box.bottom),
          reason: reason,
        );
        expect(
          words.size.height,
          greaterThanOrEqualTo(words.preferredLineHeight),
        );
      }
    },
    variant: const TargetPlatformVariant({
      TargetPlatform.iOS,
      TargetPlatform.android,
    }),
  );

  for (final native in [false, true]) {
    testWidgets(
      'at a large text size ${native ? 'the system\'s field gives way to one that' : 'the field'} '
      'shows a long hint whole, and in a bar it stays one line',
      (tester) async {
        if (!native) PlatformUiCapabilities.resetDebugOverrides();
        tester.view
          ..physicalSize = const Size(390, 800)
          ..devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        final controller = TextEditingController();
        addTearDown(controller.dispose);
        final focus = FocusNode();
        addTearDown(focus.dispose);
        addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
        tester.platformDispatcher.textScaleFactorTestValue = 2;
        final typed = <String>[];
        var cleared = 0;
        const hint = 'Search people and groups';
        final shown = _field(
          controller,
          native: native,
          focus: focus,
          hint: hint,
          onChanged: typed.add,
          onClear: () => cleared++,
        );
        final field = find.byType(ConduitGlassSearchField);
        await show(tester, Align(child: shown));
        expect(searchBar, findsNothing);
        await expectHintWhole(tester, field, hint);
        expect(typed, ['Gardenplans']);
        expect(focus.hasFocus, isTrue);
        final isIOS = PlatformUiCapabilities.isIOS;
        final clear = find.descendant(
          of: field,
          matching: find.byType(isIOS ? CupertinoButton : IconButton),
        );
        expect(
          tester.getSize(clear).shortestSide,
          greaterThanOrEqualTo(TouchTarget.minimum),
        );
        await tester.tap(clear);
        await tester.pump();
        // On iOS it is an edit; elsewhere the page empties the field.
        expect((typed.last, cleared), isIOS ? ('', 0) : ('Gardenplans', 1));
        controller.clear();

        await show(
          tester,
          Align(
            child: MediaQuery.withClampedTextScaling(
              maxScaleFactor: ConduitGlassSearchField.barMaxTextScaleFactor,
              child: shown,
            ),
          ),
        );
        expect(tester.getSize(field).height, TouchTarget.minimum);
        expect(tester.takeException(), isNull);
        // The system's field asks for the keyboard again for a while.
        await tester.pumpWidget(const SizedBox());
        await tester.pump(const Duration(seconds: 5));
      },
      variant: native
          ? ios
          : const TargetPlatformVariant({
              TargetPlatform.iOS,
              TargetPlatform.android,
            }),
    );
  }

  for (final native in [false, true]) {
    testWidgets(
      'the keyboard stays where a width change gives the search ${native ? 'the system\'s' : 'another'} field',
      (tester) async {
        if (!native) PlatformUiCapabilities.resetDebugOverrides();
        addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
        tester.platformDispatcher.textScaleFactorTestValue = 2;
        final controller = TextEditingController();
        addTearDown(controller.dispose);
        Future<void> turn(double width) async {
          await show(
            tester,
            Center(
              child: SizedBox(
                width: width,
                child: _field(controller, native: native, hint: 'Ten square'),
              ),
            ),
          );
          await tester.pump();
          await tester.pump();
        }

        await turn(300);
        await tester.tap(flutterField);
        await tester.pump();
        expect(tester.testTextInput.isVisible, isTrue);
        final focus = FocusManager.instance.primaryFocus!;
        await turn(600);
        expect(searchBar, native ? findsOneWidget : findsNothing);
        expect(focus.hasFocus, isTrue);
        await turn(300);
        expect(searchBar, findsNothing);
        expect(focus.hasFocus, isTrue);
        expect(tester.testTextInput.hasAnyClients, isTrue);
        expect(tester.testTextInput.isVisible, isTrue);
        await tester.pumpWidget(const SizedBox());
        await tester.pump(const Duration(seconds: 5));
      },
      variant: native
          ? ios
          : const TargetPlatformVariant({
              TargetPlatform.iOS,
              TargetPlatform.android,
            }),
    );
  }

  for (final native in [false, true]) {
    testWidgets(
      'the keyboard stays as the text grows and the hint still fits '
      '${native ? 'the system\'s' : 'the app\'s'} field',
      (tester) async {
        if (!native) PlatformUiCapabilities.resetDebugOverrides();
        addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
        final controller = TextEditingController();
        addTearDown(controller.dispose);
        final focus = FocusNode();
        addTearDown(focus.dispose);
        await show(
          tester,
          _field(controller, focus: focus, native: native, hint: 'Ten'),
        );
        final shown = native
            ? find.byType(AdaptiveNativeSearchBar)
            : flutterField;
        focus.requestFocus();
        await tester.pump();
        final before = tester.state(shown);
        for (final scale in [2.0, 1.0]) {
          tester.platformDispatcher.textScaleFactorTestValue = scale;
          await tester.pump();
          await tester.pump();
          expect(tester.state(shown), same(before));
          expect(focus.hasFocus, isTrue);
          if (!native) expect(tester.testTextInput.isVisible, isTrue);
        }
        await tester.pumpWidget(const SizedBox());
        await tester.pump(const Duration(seconds: 5));
      },
      variant: native
          ? ios
          : const TargetPlatformVariant({
              TargetPlatform.iOS,
              TargetPlatform.android,
            }),
    );
  }

  testWidgets(
    "whether a hint fits the system's field goes by the size that draws it",
    (tester) async {
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      tester.platformDispatcher.textScaleFactorTestValue = 2;
      final controller = TextEditingController();
      addTearDown(controller.dispose);
      // Ten of the test font's squares: 320 wide at the app's 16, 340 at the system's 17.
      for (final (room, system) in [(325.0, false), (345.0, true)]) {
        await show(
          tester,
          Center(
            child: SizedBox(
              width: room + 32 + 2 * 20,
              child: _field(controller, hint: 'Ten square'),
            ),
          ),
        );
        expect(
          searchBar,
          system ? findsOneWidget : findsNothing,
          reason: '$room',
        );
      }
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 5));
    },
    variant: ios,
  );

  testWidgets('the system field is made again at the height a new text size '
      'needs, with its text, and in a bar its words stay as large as fit', (
    tester,
  ) async {
    final controller = TextEditingController(text: 'tides');
    addTearDown(controller.dispose);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    final field = _field(controller, hint: 'Search');
    await show(tester, field);
    final before = tester.state(searchBar);
    expect(bar(tester).expandedHeight, TouchTarget.minimum);
    expect(bar(tester).labelFontSize, isNull);

    tester.platformDispatcher.textScaleFactorTestValue = 3.1;
    await tester.pump(const Duration(milliseconds: 500));
    expect(tester.state(searchBar), isNot(same(before)));
    expect(bar(tester).expandedHeight, greaterThan(17 * 3.1 * 1.2));
    expect(bar(tester).labelFontSize, isNull);
    await tester.pump(const Duration(milliseconds: 500));
    // The new field holds the text, not the app's controller alone.
    expect(
      find.descendant(of: searchBar, matching: find.text('tides')),
      findsOneWidget,
    );

    await show(
      tester,
      MediaQuery.withClampedTextScaling(
        maxScaleFactor: ConduitGlassSearchField.barMaxTextScaleFactor,
        child: field,
      ),
    );
    expect(bar(tester).expandedHeight, TouchTarget.minimum);
    // The field multiplies it with the system's 3.1.
    expect(bar(tester).labelFontSize! * 3.1, moreOrLessEquals(17 * 1.3));
    for (final symbol in [bar(tester).searchIcon, bar(tester).clearIcon]) {
      expect(symbol!.size * 3.1, moreOrLessEquals(16 * 1.3));
    }
  }, variant: ios);
}

ConduitGlassSearchField _field(
  TextEditingController controller, {
  FocusNode? focus,
  bool native = true,
  String hint = 'Search things',
  ValueChanged<String>? onChanged,
  VoidCallback? onClear,
}) => ConduitGlassSearchField(
  controller: controller,
  focusNode: focus,
  hintText: hint,
  query: controller.text,
  onChanged: onChanged ?? (_) {},
  onClear: onClear ?? () {},
  nativeOnIOS26: native,
);
