import 'dart:async';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit/platform/webview_cookie_helper.dart';
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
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

    await resetWebViewCookieHelperForTesting();
    expect(
      await WebViewCookieHelper.wipeSignInStore(
        clearCookiesForTesting: () async => true,
        clearWebsiteDataForTesting: () async => true,
      ),
      isTrue,
    );
    // Only a full clear settles what the failed wipe owes, after a restart
    // too: a later wipe does not clear the shared cache.
    await SignInStoreMark.read();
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

  test('a failed sign-in window wipe is still owed after a restart: the '
      'first auth WebView purges before it loads, and only then is it '
      'settled', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    PreferencesStore.debugOverride(await FlutterKeyValueStore.load());
    addTearDown(() async {
      await resetWebViewCookieHelperForTesting();
      PreferencesStore.debugReset();
    });

    expect(
      await WebViewCookieHelper.wipeSignInStore(
        clearCookiesForTesting: () async => false,
        clearWebsiteDataForTesting: () async => true,
      ),
      isFalse,
    );
    // A restart: the process forgets what it owed; the store does not.
    await resetWebViewCookieHelperForTesting();
    await SignInStoreMark.read();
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
