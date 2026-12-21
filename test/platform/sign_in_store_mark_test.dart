import 'package:checks/checks.dart';
import 'package:conduit/platform/webview_cookie_helper.dart';
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:flutter_test/flutter_test.dart';

/// The mark that the web views' store may hold a sign-in window's data:
/// written, checked, before the window shows anything, and cleared only by
/// a clean-up that is known to have worked once no such window is open. A
/// failed wipe, or an app that stops while the window is open, leaves it
/// set, and the next auth web view purges everything before it loads.
void main() {
  late _Preferences preferences;

  setUp(() {
    preferences = _Preferences();
    PreferencesStore.debugOverride(preferences);
  });

  tearDown(() async {
    await resetWebViewCookieHelperForTesting();
    PreferencesStore.debugReset();
  });

  bool? mark() => PreferencesStore.getBool(PreferenceKeys.signInStoreInUse);

  Future<bool> wipe({bool cookies = true, bool data = true}) =>
      WebViewCookieHelper.wipeSignInStore(
        clearCookiesForTesting: () async => cookies,
        clearWebsiteDataForTesting: () async => data,
      );

  Future<int> purgesBeforeNextWebView() async {
    var purged = 0;
    check(
      await WebViewCookieHelper.ensurePendingLogoutDataCleared(
        clearAllDataForTesting: () async {
          purged++;
          return true;
        },
      ),
    ).isTrue();
    return purged;
  }

  test('a sign-in window is marked on disk before it may load', () async {
    check(await WebViewCookieHelper.openSignInWindow()).isTrue();
    check(mark()).equals(true);
  });

  test('a mark the disk refuses keeps the window from loading', () async {
    preferences.refuseWrites = true;

    check(await WebViewCookieHelper.openSignInWindow()).isFalse();
    check(mark()).isNull();
  });

  test('the mark stays while the window is open, and after a wipe that '
      'failed in part; a full wipe once it closed clears it', () async {
    check(await WebViewCookieHelper.openSignInWindow()).isTrue();
    check(await wipe()).isTrue();
    check(mark()).equals(true);

    WebViewCookieHelper.closeSignInWindow();
    check(await wipe(data: false)).isFalse();
    check(mark()).equals(true);
    check(await wipe(cookies: false)).isFalse();
    check(mark()).equals(true);

    check(await wipe()).isTrue();
    check(mark()).equals(false);
  });

  test('an app that stopped with a window open purges before the next auth '
      'web view loads, and only then clears the mark', () async {
    check(await WebViewCookieHelper.openSignInWindow()).isTrue();
    // The process ends: what it knew in memory is gone, the disk is not.
    await resetWebViewCookieHelperForTesting();
    check(WebViewCookieHelper.requiresSuccessfulFullClear).isTrue();

    check(await purgesBeforeNextWebView()).equals(1);
    check(mark()).equals(false);
    check(await purgesBeforeNextWebView()).equals(0);
  });

  test('a failed wipe whose window was marked is owed after a restart even '
      'when the disk refuses every later write', () async {
    check(await WebViewCookieHelper.openSignInWindow()).isTrue();
    preferences.refuseWrites = true;
    WebViewCookieHelper.closeSignInWindow();
    check(await wipe(cookies: false)).isFalse();

    await resetWebViewCookieHelperForTesting();
    check(WebViewCookieHelper.requiresSuccessfulFullClear).isTrue();
    check(await purgesBeforeNextWebView()).equals(1);
  });

  // The record a failed wipe left before this mark is the mark itself: an
  // install with it set purges once.
  test('an install that owed a full clear under the earlier record purges '
      'before the next auth web view', () async {
    PreferencesStore.debugOverride(
      _Preferences({'webview_full_clear_owed_v1': true}),
    );

    check(WebViewCookieHelper.requiresSuccessfulFullClear).isTrue();
    check(await purgesBeforeNextWebView()).equals(1);
    check(WebViewCookieHelper.requiresSuccessfulFullClear).isFalse();
  });
}

/// The app's preferences, whose disk can refuse every write.
final class _Preferences extends InMemoryKeyValueStore {
  _Preferences([super.seed]);

  bool refuseWrites = false;

  @override
  Future<bool> setBool(String key, bool value) async =>
      !refuseWrites && await super.setBool(key, value);

  @override
  Future<bool> remove(String key) async =>
      !refuseWrites && await super.remove(key);
}
