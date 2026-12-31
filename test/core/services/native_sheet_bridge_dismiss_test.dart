import 'dart:async';

import 'package:conduit/core/services/native_sheet_bridge.dart';
import 'package:conduit/core/services/native_sheet_cover.dart';
import 'package:conduit/platform/conduit_platform_apis.g.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../support/fake_time.dart';

final _dismissChannel = BasicMessageChannel<Object?>(
  'dev.flutter.pigeon.conduit.NativeSheetHostApi.dismiss',
  NativeSheetHostApi.pigeonChannelCodec,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final bridge = NativeSheetBridge.instance;
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  setUp(() {
    bridge.debugIsIOSOverride = true;
    bridge.debugSettingsSheetOpen = true;
  });

  tearDown(() {
    bridge
      ..debugIsIOSOverride = null
      ..debugSettingsSheetOpen = false;
    messenger.setMockDecodedMessageHandler<Object?>(_dismissChannel, null);
  });

  test('closing Settings waits until the sheet has gone', () async {
    messenger.setMockDecodedMessageHandler<Object?>(
      _dismissChannel,
      (_) async => <Object?>[true],
    );
    var closed = false;
    final closing = bridge.dismissSettings().then((value) => closed = value);
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(Duration.zero);
    expect(closed, isFalse);

    // The sheet's dismissal finished.
    bridge.onDismissed();
    await closing;

    expect(closed, isTrue);
    expect(bridge.settingsSheetOpen, isFalse);
  });

  test('a sheet still leaving once the wait is over is not taken as '
      'closed', () async {
    messenger.setMockDecodedMessageHandler<Object?>(
      _dismissChannel,
      (_) async => <Object?>[true],
    );

    expect(
      await bridge.dismissSettings(patience: const Duration(milliseconds: 10)),
      isFalse,
    );
  });

  test('a sheet still leaving once the wait is over says when it has '
      'gone', () async {
    messenger.setMockDecodedMessageHandler<Object?>(
      _dismissChannel,
      (_) async => <Object?>[true],
    );
    await bridge.dismissSettings(patience: const Duration(milliseconds: 10));
    expect(bridge.settingsLeaving, isTrue);
    var gone = false;
    unawaited(bridge.untilSettingsClosed().then((_) => gone = true));
    await Future<void>.delayed(Duration.zero);
    expect(gone, isFalse);

    bridge.onDismissed();
    await Future<void>.delayed(Duration.zero);

    expect(gone, isTrue);
    expect(bridge.settingsLeaving, isFalse);
  });

  test('a sheet asks who opened it whether it may close, and no sheet after it '
      'does', () async {
    final sheet = BasicMessageChannel<Object?>(
      'dev.flutter.pigeon.conduit.NativeSheetHostApi.presentResultSheet',
      NativeSheetHostApi.pigeonChannelCodec,
    );
    addTearDown(
      () => messenger.setMockDecodedMessageHandler<Object?>(sheet, null),
    );
    PlatformNativeSheetActionResult saves(String name) =>
        PlatformNativeSheetActionResult(actionId: 'save', values: {'name': name});
    final allowed = <bool>[];
    messenger.setMockDecodedMessageHandler<Object?>(sheet, (_) async {
      allowed
        ..add(await bridge.mayConfirmSheet(saves('Boats')))
        ..add(await bridge.mayConfirmSheet(saves('Tides')));
      return <Object?>[saves('Tides')];
    });
    final root = NativeSheetDetailConfig(id: 'names', title: 'Names');

    final result = await bridge.presentSheet(
      root: root,
      mayConfirm: (result) async => result.values['name'] != 'Boats',
    );
    expect(allowed, [false, true]);
    expect(result?.values, {'name': 'Tides'});

    allowed.clear();
    await bridge.presentSheet(root: root);
    expect(allowed, [true, true]);
  });

  test(
    'a sheet refused because one is open leaves that one its question',
    () async {
      final sheet = BasicMessageChannel<Object?>(
        'dev.flutter.pigeon.conduit.NativeSheetHostApi.presentResultSheet',
        NativeSheetHostApi.pigeonChannelCodec,
      );
      addTearDown(
        () => messenger.setMockDecodedMessageHandler<Object?>(sheet, null),
      );
      final open = Completer<Object?>();
      final refused = Completer<Object?>();
      final answers = [open.future, refused.future];
      messenger.setMockDecodedMessageHandler<Object?>(
        sheet,
        (_) => answers.removeAt(0),
      );
      final saves = PlatformNativeSheetActionResult(
        actionId: 'save',
        values: const {},
      );
      final root = NativeSheetDetailConfig(id: 'names', title: 'Names');
      final asked = <String>[];
      Future<bool> Function(NativeSheetActionResult) stays(String who) =>
          (_) async {
            asked.add(who);
            return false;
          };

      final first = bridge.presentSheet(root: root, mayConfirm: stays('first'));
      final second = bridge.presentSheet(
        root: root,
        mayConfirm: stays('second'),
      );
      await pumpEventQueue();
      expect(answers, isEmpty);
      expect(await bridge.mayConfirmSheet(saves), isFalse);
      refused.complete(<Object?>['ALREADY_PRESENTING', 'One is open', null]);
      expect(await second, isNull);
      expect(await bridge.mayConfirmSheet(saves), isFalse);
      expect(asked, ['first', 'first']);

      open.complete(<Object?>[saves]);
      expect((await first)?.actionId, 'save');
      expect(await bridge.mayConfirmSheet(saves), isTrue);
    },
  );

  fakeTimeTest('a sheet covers the window until it has gone, one over Settings '
      'too', () async {
    final picker = BasicMessageChannel<Object?>(
      'dev.flutter.pigeon.conduit.NativeSheetHostApi.presentOptionsSelector',
      NativeSheetHostApi.pigeonChannelCodec,
    );
    final picked = Completer<List<Object?>>();
    messenger.setMockDecodedMessageHandler<Object?>(
      picker,
      (_) => picked.future,
    );
    addTearDown(
      () => messenger.setMockDecodedMessageHandler<Object?>(picker, null),
    );
    final seen = <bool>[];
    void note() => seen.add(bridge.covering.value);
    bridge.covering.addListener(note);
    addTearDown(() => bridge.covering.removeListener(note));
    expect(bridge.covering.value, isTrue);

    final picking = bridge.presentOptionsSelector(
      title: 'Voice',
      options: const [NativeSheetOptionConfig(id: 'a', label: 'A')],
    );
    bridge.onDismissed();
    expect(bridge.covering.value, isTrue);
    picked.complete(<Object?>['a']);
    expect(await picking, 'a');

    // Answered, but still sliding away.
    expect(seen, isEmpty);
    await Future<void>.delayed(NativeSheetCover.leaving);
    expect(seen, [false]);
  });

  fakeTimeTest('the window stays covered from one sheet to the next', () async {
    bridge.debugSettingsSheetOpen = false;
    final cover = NativeSheetCover.instance;
    final seen = <bool>[];
    void note() => seen.add(cover.value);
    cover.addListener(note);
    addTearDown(() => cover.removeListener(note));
    await cover.over(() async {});
    final second = Completer<void>();
    final presenting = cover.over(() => second.future);
    await Future<void>.delayed(NativeSheetCover.leaving * 2);
    expect(seen, [true]);

    second.complete();
    await presenting;
    await Future<void>.delayed(NativeSheetCover.leaving);
    expect(seen, [true, false]);
  });

  test('a sheet that does not close says so', () async {
    messenger.setMockDecodedMessageHandler<Object?>(
      _dismissChannel,
      (_) async => <Object?>[false],
    );

    expect(await bridge.dismissSettings(), isFalse);
    expect(bridge.settingsSheetOpen, isTrue);
  });
}
