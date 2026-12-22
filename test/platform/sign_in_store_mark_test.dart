import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit/platform/webview_cookie_helper.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:flutter_test/flutter_test.dart';

/// The file a sign-in window's mark is kept in: a window may load only once
/// the mark is confirmed on disk. What settles it is with the clean-ups, in
/// webview_cookie_helper_test.dart. Whether the operating system keeps a
/// synced file through a crash is the platform's promise, not something a
/// test can show; these show the order.
void main() {
  late Directory dir;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('sign-in-store-mark');
    SignInStoreMark.debugDirectory = dir;
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
  });

  tearDown(() async {
    await resetWebViewCookieHelperForTesting();
    SignInStoreMark.debugDirectory = null;
    PreferencesStore.debugReset();
    if (dir.existsSync()) dir.deleteSync(recursive: true);
  });

  File markFile() => File('${dir.path}/sign_in_store_in_use');

  test('a sign-in window is marked on disk before it may load', () async {
    check(await WebViewCookieHelper.openSignInWindow()).isTrue();
    check(markFile().readAsStringSync()).equals('window');
  });

  test('a mark the disk refuses keeps the window from loading', () async {
    // Where the file would go is a file itself: nothing can be written.
    final blocked = File('${dir.path}/blocked')..writeAsStringSync('');
    SignInStoreMark.debugDirectory = Directory(blocked.path);

    check(await WebViewCookieHelper.openSignInWindow()).isFalse();
  });

  // Not knowing where the file is reads as a full clear owed, which is a
  // debt, not a mark on disk.
  test('a mark with nowhere known to go keeps the window from loading, '
      'before and after a full clear that worked', () async {
    SignInStoreMark.debugDirectory = _UnknownDirectory();
    check(await WebViewCookieHelper.openSignInWindow()).isFalse();

    var purged = 0;
    Future<bool> nextWebView() =>
        WebViewCookieHelper.ensurePendingLogoutDataCleared(
          clearAllDataForTesting: () async {
            purged++;
            return true;
          },
        );
    check(await nextWebView()).isTrue();
    // Settled for this run, though no file could be removed.
    check(await nextWebView()).isTrue();
    check(purged).equals(1);
    check(await WebViewCookieHelper.openSignInWindow()).isFalse();

    // Found again: the mark is written, and only then may the window load.
    SignInStoreMark.debugDirectory = dir;
    check(await WebViewCookieHelper.openSignInWindow()).isTrue();
    check(markFile().readAsStringSync()).equals('window');
  });
}

/// The app support directory when the platform cannot say where it is.
final class _UnknownDirectory implements Directory {
  @override
  String get path => throw const FileSystemException('unknown directory');

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw const FileSystemException('unknown directory');
}
