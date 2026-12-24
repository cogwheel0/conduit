import 'dart:async';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit/platform/flutter_cookie_jar.dart';
import 'package:conduit/platform/webview_cookie_helper.dart';
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_dashboard_cookie_registry.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:conduit/platform/flutter_key_value_store.dart';

void main() {
  // Where a sign-in window's mark is kept, per test.
  setUp(() {
    SignInStoreMark.debugDirectory = Directory.systemTemp.createTempSync(
      'webview-cookie-helper',
    );
  });
  tearDown(() {
    final dir = SignInStoreMark.debugDirectory;
    SignInStoreMark.debugDirectory = null;
    if (dir != null && dir.existsSync()) dir.deleteSync(recursive: true);
  });

  test('Hermes auth cookies remain tracked across automatic sign-in', () {
    final hermes = WebViewCookieHelper.cookieIdentityParts(
      name: '__Host-hermes_session_at',
    );
    final openWebUi = WebViewCookieHelper.cookieIdentityParts(name: 'token');

    check(
      hermesDashboardCookieIdentityDelta(
        current: {hermes, openWebUi},
        baseline: {hermes, openWebUi},
        retainedNames: const {'hermes_session_at'},
      ),
    ).deepEquals({hermes});
  });

  test('exact-host cleanup preserves shared parent-domain cookies', () {
    check(webViewCookieBelongsToExactHost(null, 'hermes.example.com')).isTrue();
    check(
      webViewCookieBelongsToExactHost(
        'hermes.example.com',
        'hermes.example.com',
      ),
    ).isTrue();
    check(webViewCookieBelongsToExactHost('.example.com', 'hermes.example.com'))
        .isFalse();
  });

  test('apple website data clear set targets storage without cookies', () {
    expect(
      appleWebsiteDataTypesForTesting,
      containsAll(<WebsiteDataType>{
        WebsiteDataType.WKWebsiteDataTypeLocalStorage,
        WebsiteDataType.WKWebsiteDataTypeSessionStorage,
        WebsiteDataType.WKWebsiteDataTypeIndexedDBDatabases,
        WebsiteDataType.WKWebsiteDataTypeWebSQLDatabases,
        WebsiteDataType.WKWebsiteDataTypeOfflineWebApplicationCache,
        WebsiteDataType.WKWebsiteDataTypeFetchCache,
        WebsiteDataType.WKWebsiteDataTypeServiceWorkerRegistrations,
      }),
    );
    expect(
      appleWebsiteDataTypesForTesting,
      isNot(contains(WebsiteDataType.WKWebsiteDataTypeCookies)),
    );
  });

  test('WebView data operations remain serialized after async waits', () async {
    final releaseFirst = Completer<void>();
    final firstEntered = Completer<void>();
    final order = <String>[];
    addTearDown(() async {
      if (!releaseFirst.isCompleted) releaseFirst.complete();
      await WebViewCookieHelper.waitForPendingDataOperations();
    });

    final first = serializeWebViewDataOperationForTesting(() async {
      order.add('first-start');
      firstEntered.complete();
      await releaseFirst.future;
      order.add('first-end');
      return 1;
    });
    await firstEntered.future;
    final second = serializeWebViewDataOperationForTesting(() async {
      order.add('second');
      return 2;
    });

    await Future<void>.delayed(Duration.zero);
    expect(order, ['first-start']);
    releaseFirst.complete();

    expect(await first, 1);
    expect(await second, 2);
    await WebViewCookieHelper.waitForPendingDataOperations();
    expect(order, ['first-start', 'first-end', 'second']);
  });

  test('restart logout fence requires a successful full clear', () async {
    SharedPreferences.setMockInitialValues({
      PreferenceKeys.incompleteLogoutFence: true,
    });
    PreferencesStore.debugOverride(await FlutterKeyValueStore.load());
    addTearDown(PreferencesStore.debugReset);

    expect(WebViewCookieHelper.requiresSuccessfulFullClear, isTrue);
  });

  test('older WebView recovery cannot erase a newer logout fence', () async {
    SharedPreferences.setMockInitialValues({
      PreferenceKeys.incompleteLogoutFence: true,
    });
    PreferencesStore.debugOverride(await FlutterKeyValueStore.load());
    final container = ProviderContainer();
    final clearStarted = Completer<void>();
    final releaseClear = Completer<void>();
    addTearDown(() async {
      if (!releaseClear.isCompleted) releaseClear.complete();
      await resetWebViewCookieHelperForTesting();
      container.dispose();
      PreferencesStore.debugReset();
    });

    final olderRecovery = WebViewCookieHelper.ensurePendingLogoutDataCleared(
      clearAllDataForTesting: () async {
        clearStarted.complete();
        await releaseClear.future;
        return true;
      },
    );
    await clearStarted.future;

    final newerFencePersisted = await container
        .read(incompleteLogoutFenceProvider.notifier)
        .persist(true);
    expect(newerFencePersisted, isTrue);
    releaseClear.complete();

    expect(await olderRecovery, isTrue);
    expect(
      PreferencesStore.getBool(PreferenceKeys.incompleteLogoutFence),
      isTrue,
    );
  });

  test('a sign-out purge that failed is still owed after a sign-in clears '
      'the marker: the next auth WebView purges first', () async {
    SharedPreferences.setMockInitialValues({
      PreferenceKeys.incompleteLogoutFence: true,
    });
    PreferencesStore.debugOverride(await FlutterKeyValueStore.load());
    addTearDown(() async {
      await resetWebViewCookieHelperForTesting();
      PreferencesStore.debugReset();
    });

    expect(await requestFullWebViewClearForTesting(() async => false), isFalse);
    // A newer sign-in commits, clearing the marker.
    await PreferencesStore.put(PreferenceKeys.incompleteLogoutFence, false);
    expect(WebViewCookieHelper.requiresSuccessfulFullClear, isTrue);

    var purged = 0;
    expect(
      await WebViewCookieHelper.ensurePendingLogoutDataCleared(
        clearAllDataForTesting: () async {
          purged++;
          return true;
        },
      ),
      isTrue,
    );
    expect(purged, 1);
    expect(WebViewCookieHelper.requiresSuccessfulFullClear, isFalse);
  });

  test('a sign-in window\'s wipe tries both clears, and one failing leaves '
      'a full clear owed by the next auth WebView', () async {
    addTearDown(resetWebViewCookieHelperForTesting);
    var dataCleared = 0;
    expect(
      await WebViewCookieHelper.wipeSignInStore(
        clearCookiesForTesting: () async => false,
        clearWebsiteDataForTesting: () async {
          dataCleared++;
          return true;
        },
      ),
      isFalse,
    );
    expect(dataCleared, 1);
    expect(WebViewCookieHelper.requiresSuccessfulFullClear, isTrue);
  });

  test('an auth WebView opened while a sign-in window\'s wipe is still '
      'running waits for all of it, and makes the full clear a failed '
      'cookie clear owes', () async {
    addTearDown(resetWebViewCookieHelperForTesting);
    final dataClearing = Completer<void>();
    final dataMayFinish = Completer<void>();
    final events = <String>[];
    final wiping = WebViewCookieHelper.wipeSignInStore(
      clearCookiesForTesting: () async => false,
      clearWebsiteDataForTesting: () async {
        dataClearing.complete();
        await dataMayFinish.future;
        events.add('website data cleared');
        return true;
      },
    );
    await dataClearing.future;

    // The next auth WebView asks for its boundary in the middle of the wipe.
    final boundary = WebViewCookieHelper.ensurePendingLogoutDataCleared(
      clearAllDataForTesting: () async {
        events.add('purged');
        return true;
      },
    );
    dataMayFinish.complete();

    expect(await wiping, isFalse);
    expect(await boundary, isTrue);
    // The purge waits for the whole wipe, not only for its cookie step.
    expect(events, ['website data cleared', 'purged']);
  });

  // What the store owes, on disk and in this run, after each thing that can
  // happen to it. The next auth web view purges whatever is owed first.
  group('what the sign-in store owes:', () {
    late Directory dir;
    setUp(() {
      dir = SignInStoreMark.debugDirectory!;
      PreferencesStore.debugOverride(InMemoryKeyValueStore());
    });
    tearDown(() async {
      await resetWebViewCookieHelperForTesting();
      PreferencesStore.debugReset();
    });

    String? onDisk() {
      final file = File('${dir.path}/sign_in_store_in_use');
      return file.existsSync() ? file.readAsStringSync() : null;
    }

    /// The purges the next auth web view makes, and whether it may load.
    Future<(int, bool)> nextWebView({bool works = true}) async {
      var purges = 0;
      final may = await WebViewCookieHelper.ensurePendingLogoutDataCleared(
        clearAllDataForTesting: () async {
          purges++;
          return works;
        },
      );
      return (purges, may);
    }

    Future<void> after(_Event event) async {
      switch (event) {
        case _Event.opened:
          expect(await WebViewCookieHelper.openSignInWindow(), isTrue);
        case _Event.closed:
          WebViewCookieHelper.closeSignInWindow();
        case _Event.wiped || _Event.cookiesStayed || _Event.dataStayed:
          expect(
            await WebViewCookieHelper.wipeSignInStore(
              clearCookiesForTesting: () async => event != _Event.cookiesStayed,
              clearWebsiteDataForTesting: () async =>
                  event != _Event.dataStayed,
            ),
            event == _Event.wiped,
          );
        case _Event.purged:
          expect((await nextWebView()).$2, isTrue);
        case _Event.purgeFailed:
          // It ran, and the page that asked for it may not load.
          expect(await nextWebView(works: false), (1, false));
        case _Event.signOutPurgeFailed:
          await requestFullWebViewClearForTesting(() async => false);
        case _Event.signedOut:
          debugIsWebViewSupportedOverride = true;
          addTearDown(() => debugIsWebViewSupportedOverride = null);
          await const FlutterCookieJar().clearBeforeNextSignIn();
        case _Event.writesFail:
          // Where the file would go is a file itself.
          SignInStoreMark.debugDirectory = Directory(
            (File('${dir.path}/blocked')..writeAsStringSync('')).path,
          );
        case _Event.writesWork:
          SignInStoreMark.debugDirectory = dir;
        case _Event.earlierRecord:
          PreferencesStore.debugOverride(
            InMemoryKeyValueStore({PreferenceKeys.webViewFullClearOwed: true}),
          );
        case _Event.restarted:
          // What the process knew is gone; the disk is not.
          await resetWebViewCookieHelperForTesting();
      }
    }

    test('an account signed out of while the disk takes no mark: the next '
        'page of this run still purges', () async {
      await after(_Event.writesFail);
      await after(_Event.signedOut);
      expect(await nextWebView(), (1, true));
    });

    test('a clean-up that hangs does not hold up the mark of an account '
        'signed out of', () async {
      final hung = Completer<bool>();
      final clearing = requestFullWebViewClearForTesting(() => hung.future);
      await after(_Event.signedOut);
      expect(onDisk(), 'window');
      hung.complete(true);
      await clearing;
    });

    test('the store is named as an account\'s once its sign-in worked, and '
        'only until it is used again', () async {
      final page = WebViewCookieHelper.claimSignInStore();
      await WebViewCookieHelper.keepSessionOf('account-a', page);
      expect(onDisk(), 'account:account-a');
      await after(_Event.restarted);
      // Nothing is owed for it.
      expect(await nextWebView(), (0, true));
      expect(await WebViewCookieHelper.takeSessionOf('account-b'), isFalse);
      expect(onDisk(), isNull);
      expect(await WebViewCookieHelper.takeSessionOf('account-a'), isFalse);
    });

    for (final (what, events) in [
      ('a sign-out', [_Event.signedOut]),
      ('a sign-in window', [_Event.opened]),
      ('a clean-up that failed', [_Event.dataStayed]),
      ('a clean-up that failed on a full disk', [
        _Event.writesFail,
        _Event.dataStayed,
      ]),
    ]) {
      test('$what takes the name of the store away, and none is given while '
          'it is owed', () async {
        final page = WebViewCookieHelper.claimSignInStore();
        await WebViewCookieHelper.keepSessionOf('account-a', page);
        for (final event in events) {
          await after(event);
        }
        expect(await WebViewCookieHelper.takeSessionOf('account-a'), isFalse);
        await WebViewCookieHelper.keepSessionOf('account-a', page);
        expect((await nextWebView()).$1, 1);
      });
    }

    test('a sign-in that worked names nothing once another page has the '
        'store', () async {
      final page = WebViewCookieHelper.claimSignInStore();
      WebViewCookieHelper.claimSignInStore();
      await WebViewCookieHelper.keepSessionOf('account-a', page);
      expect(onDisk(), isNull);
    });

    const failedUnwritten = [
      _Event.opened,
      _Event.closed,
      _Event.writesFail,
      _Event.cookiesStayed,
      _Event.writesWork,
    ];
    for (final (name, events, disk, purges)
        in <(String, List<_Event>, String?, int)>[
          ('a wipe with nothing owed', [_Event.wiped], null, 0),
          ('a window open', [_Event.opened], 'window', 1),
          (
            'a wipe while the window is open',
            [_Event.opened, _Event.wiped],
            'window',
            1,
          ),
          (
            'a wipe once the window closed',
            [_Event.opened, _Event.closed, _Event.wiped],
            null,
            0,
          ),
          (
            'cookies that stayed',
            [_Event.opened, _Event.closed, _Event.cookiesStayed],
            'full',
            1,
          ),
          (
            'website data that stayed',
            [_Event.opened, _Event.closed, _Event.dataStayed],
            'full',
            1,
          ),
          ('a wipe that failed with no window', [_Event.dataStayed], 'full', 1),
          (
            'a wipe after one that failed',
            [_Event.opened, _Event.closed, _Event.dataStayed, _Event.wiped],
            'full',
            1,
          ),
          (
            'a purge after a wipe that failed',
            [_Event.dataStayed, _Event.purged],
            null,
            0,
          ),
          // The full debt could not be written: the window's mark stands for it.
          ('a failed wipe the disk did not take', failedUnwritten, 'window', 1),
          (
            'a wipe after a failed one the disk did not take',
            [...failedUnwritten, _Event.wiped],
            'window',
            1,
          ),
          (
            'a purge after a failed wipe the disk did not take',
            [...failedUnwritten, _Event.purged],
            null,
            0,
          ),
          (
            'a window opened after a purge that settled it all',
            [_Event.dataStayed, _Event.purged, _Event.opened],
            'window',
            1,
          ),
          (
            'a purge that failed after a crash, then a wipe',
            [_Event.opened, _Event.restarted, _Event.purgeFailed, _Event.wiped],
            'full',
            1,
          ),
          (
            'a sign-out purge that failed',
            [_Event.signOutPurgeFailed],
            'full',
            1,
          ),
          ('an account signed out of', [_Event.signedOut], 'window', 1),
          (
            'an account signed out of, then a page that starts with a wipe',
            [_Event.signedOut, _Event.wiped],
            null,
            0,
          ),
          (
            'an account signed out of, then a purge',
            [_Event.signedOut, _Event.purged],
            null,
            0,
          ),
          (
            'an account signed out of after a purge that failed',
            [_Event.signOutPurgeFailed, _Event.signedOut],
            'full',
            1,
          ),
          // An earlier build's record is a full clear owed.
          ('an earlier record', [_Event.earlierRecord], null, 1),
          (
            'a wipe over an earlier record',
            [_Event.earlierRecord, _Event.wiped],
            null,
            1,
          ),
          (
            'a window opened over an earlier record, wiped',
            [_Event.earlierRecord, _Event.opened, _Event.closed, _Event.wiped],
            'full',
            1,
          ),
          (
            'a purge of an earlier record',
            [_Event.earlierRecord, _Event.purged],
            null,
            0,
          ),
        ]) {
      test('$name leaves ${disk ?? 'no mark'} on disk, and $purges to purge '
          'after a restart', () async {
        for (final event in events) {
          await after(event);
        }
        expect(onDisk(), disk);

        await after(_Event.restarted);
        expect(await nextWebView(), (purges, true));
        // Settled for good, on disk too.
        expect(onDisk(), isNull);
        await after(_Event.restarted);
        expect(await nextWebView(), (0, true));
      });
    }
  });

  // A sign-in window copies the account's proxy cookie into the store; a
  // missing web view plugin must not throw out of that step, which runs
  // after the server's sign-in request was begun.
  test('setting session cookies with no web view plugin reports '
      'false', () async {
    debugIsWebViewSupportedOverride = true;
    addTearDown(() => debugIsWebViewSupportedOverride = null);
    check(
      await WebViewCookieHelper.setSessionCookies(
        'https://chat.example',
        const {'proxy_session': 'value'},
      ),
    ).isFalse();
  });

  test('only the newest full-clear completion releases its flag', () async {
    final firstEntered = Completer<void>();
    final releaseFirst = Completer<void>();
    final secondEntered = Completer<void>();
    final releaseSecond = Completer<void>();
    addTearDown(() async {
      if (!releaseFirst.isCompleted) releaseFirst.complete();
      if (!releaseSecond.isCompleted) releaseSecond.complete();
      await resetWebViewCookieHelperForTesting();
    });

    final first = requestFullWebViewClearForTesting(() async {
      firstEntered.complete();
      await releaseFirst.future;
      return true;
    });
    await firstEntered.future;
    final second = requestFullWebViewClearForTesting(() async {
      secondEntered.complete();
      await releaseSecond.future;
      return true;
    });

    releaseFirst.complete();
    expect(await first, isTrue);
    expect(webViewFullClearRequiredForTesting, isTrue);

    await secondEntered.future;
    releaseSecond.complete();
    expect(await second, isTrue);
    expect(webViewFullClearRequiredForTesting, isFalse);
  });

  group('verified cookie clearing', () {
    test('accepts an already-empty store when delete reports false', () async {
      expect(
        await deleteAllWebViewCookiesWithVerification(
          deleteAllCookies: () async => false,
          remainingCookieCount: () async => 0,
        ),
        isTrue,
      );
    });

    test('rejects false deletion when cookies remain', () async {
      expect(
        await deleteAllWebViewCookiesWithVerification(
          deleteAllCookies: () async => false,
          remainingCookieCount: () async => 1,
        ),
        isFalse,
      );
    });

    test('rejects platform deletion and verification failures', () async {
      expect(
        await deleteAllWebViewCookiesWithVerification(
          deleteAllCookies: () => Future<bool>.error(
            PlatformException(code: 'cookie-store-failed'),
          ),
          remainingCookieCount: () async => 0,
        ),
        isFalse,
      );
      expect(
        await deleteAllWebViewCookiesWithVerification(
          deleteAllCookies: () async => false,
          remainingCookieCount: () =>
              Future<int>.error(PlatformException(code: 'cookie-read-failed')),
        ),
        isFalse,
      );
    });

    test(
      'trusts a non-throwing delete when enumeration is unimplemented',
      () async {
        // Android: removeAllCookies returns false for an already-empty store
        // and getAllCookies is not implemented, so verification must not turn
        // the routine empty-store clear into a failure.
        expect(
          await deleteAllWebViewCookiesWithVerification(
            deleteAllCookies: () async => false,
            remainingCookieCount: () =>
                Future<int>.error(UnimplementedError('getAllCookies')),
          ),
          isTrue,
        );
      },
    );
  });
}

/// What can happen to the store a sign-in window uses.
enum _Event {
  opened,
  closed,
  wiped,
  cookiesStayed,
  dataStayed,
  purged,
  purgeFailed,
  signOutPurgeFailed,
  signedOut,
  writesFail,
  writesWork,
  earlierRecord,
  restarted,
}
