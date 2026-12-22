import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit/platform/webview_cookie_helper.dart';
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:flutter_test/flutter_test.dart';

/// What the web views' store may hold that the next auth web view must
/// clear first, kept in a file synced to disk: written before a sign-in
/// window shows anything, settled only by a clean-up that is known to have
/// worked. Whether the operating system keeps a synced file through a crash
/// is the platform's promise, not something a test can show; these show
/// the order and the rules.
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
    debugIsWebViewSupportedOverride = null;
    if (dir.existsSync()) dir.deleteSync(recursive: true);
  });

  File markFile() => File('${dir.path}/sign_in_store_in_use');
  String? onDisk() =>
      markFile().existsSync() ? markFile().readAsStringSync() : null;

  /// A restart: what the process knew is gone, the disk is not.
  Future<void> restart() => resetWebViewCookieHelperForTesting();

  Future<bool> wipe({bool cookies = true, bool data = true}) =>
      WebViewCookieHelper.wipeSignInStore(
        clearCookiesForTesting: () async => cookies,
        clearWebsiteDataForTesting: () async => data,
      );

  Future<int> purgesBeforeNextWebView({bool works = true}) async {
    var purged = 0;
    await WebViewCookieHelper.ensurePendingLogoutDataCleared(
      clearAllDataForTesting: () async {
        purged++;
        return works;
      },
    );
    return purged;
  }

  test('a sign-in window is marked on disk before it may load', () async {
    check(await WebViewCookieHelper.openSignInWindow()).isTrue();
    check(onDisk()).equals('window');
  });

  test('a mark the disk refuses keeps the window from loading', () async {
    // Where the file would go is a file itself: nothing can be written.
    final blocked = File('${dir.path}/blocked')..writeAsStringSync('');
    SignInStoreMark.debugDirectory = Directory(blocked.path);

    check(await WebViewCookieHelper.openSignInWindow()).isFalse();
  });

  test(
    'the mark stays while the window is open, and after a wipe that '
    'failed in part; only a full clear settles what that failure owes',
    () async {
      check(await WebViewCookieHelper.openSignInWindow()).isTrue();
      check(await wipe()).isTrue();
      check(onDisk()).equals('window');

      WebViewCookieHelper.closeSignInWindow();
      check(await wipe(data: false)).isFalse();
      check(onDisk()).equals('full');
      check(await wipe()).isTrue();
      // A wipe settles a window's mark, never a full clear owed.
      check(onDisk()).equals('full');

      check(await purgesBeforeNextWebView()).equals(1);
      check(onDisk()).isNull();
    },
  );

  test('a window\'s own wipe settles its mark', () async {
    check(await WebViewCookieHelper.openSignInWindow()).isTrue();
    WebViewCookieHelper.closeSignInWindow();
    check(await wipe()).isTrue();
    check(onDisk()).isNull();

    await restart();
    check(await purgesBeforeNextWebView()).equals(0);
  });

  test('an app that stopped with a window open purges before the next auth '
      'web view loads, and only then clears the mark', () async {
    check(await WebViewCookieHelper.openSignInWindow()).isTrue();
    await restart();

    check(await purgesBeforeNextWebView()).equals(1);
    check(onDisk()).isNull();
    check(await purgesBeforeNextWebView()).equals(0);
  });

  test('a failed wipe after a marked window is still owed after a restart, '
      'even when its own write of the debt fails', () async {
    check(await WebViewCookieHelper.openSignInWindow()).isTrue();
    WebViewCookieHelper.closeSignInWindow();
    // The window's mark is on disk; nothing can be written over it now.
    await Process.run('chmod', ['444', markFile().path]);
    check(await wipe(cookies: false)).isFalse();

    await restart();
    check(await purgesBeforeNextWebView()).equals(1);
  });

  test('a full clear that fails is owed after a restart, and a wipe does '
      'not settle it', () async {
    check(await WebViewCookieHelper.openSignInWindow()).isTrue();
    WebViewCookieHelper.closeSignInWindow();
    await restart();
    check(await purgesBeforeNextWebView(works: false)).equals(1);
    check(await wipe()).isTrue();

    await restart();
    check(await purgesBeforeNextWebView()).equals(1);
    check(onDisk()).isNull();
  });

  // The record a failed wipe left in earlier builds is a full clear owed:
  // an install with it set purges once, and an ordinary wipe does not
  // settle it.
  test('an install that owed a full clear under the earlier record purges '
      'once, and only a full clear settles it', () async {
    PreferencesStore.debugOverride(
      InMemoryKeyValueStore({PreferenceKeys.webViewFullClearOwed: true}),
    );

    check(await wipe()).isTrue();
    await restart();
    check(await purgesBeforeNextWebView()).equals(1);
    check(PreferencesStore.getBool(PreferenceKeys.webViewFullClearOwed))
        .equals(false);
    await restart();
    check(await purgesBeforeNextWebView()).equals(0);
  });

  // A sign-in window copies the account's proxy cookie into the store; a
  // missing web view plugin must not throw out of that step, which runs
  // after the server's sign-in request was begun.
  test(
    'setting session cookies with no web view plugin reports false',
    () async {
      debugIsWebViewSupportedOverride = true;
      check(
        await WebViewCookieHelper.setSessionCookies(
          'https://chat.example',
          const {'proxy_session': 'value'},
        ),
      ).isFalse();
    },
  );
}
