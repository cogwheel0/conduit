import 'dart:io' show Platform;

import 'package:conduit_core/auth/webview_cookie_identity.dart';
import 'package:conduit_core/network/network_address.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';

import 'package:conduit_core/persistence/unfinished_sign_outs.dart';

import 'package:conduit_core/utils/debug_logger.dart';

import 'sign_in_store_mark.dart';

export 'sign_in_store_mark.dart' show SignInStoreDebt, SignInStoreMark;

export 'package:conduit_core/auth/webview_cookie_identity.dart'
    show webViewCookieBelongsToExactHost;

final Set<WebsiteDataType> _appleWebsiteDataTypes = <WebsiteDataType>{
  WebsiteDataType.WKWebsiteDataTypeLocalStorage,
  WebsiteDataType.WKWebsiteDataTypeSessionStorage,
  WebsiteDataType.WKWebsiteDataTypeIndexedDBDatabases,
  WebsiteDataType.WKWebsiteDataTypeWebSQLDatabases,
  WebsiteDataType.WKWebsiteDataTypeOfflineWebApplicationCache,
  WebsiteDataType.WKWebsiteDataTypeFetchCache,
  WebsiteDataType.WKWebsiteDataTypeServiceWorkerRegistrations,
};

/// Deletes cookies and verifies the empty-store postcondition when the
/// platform reports `false`. Android uses `false` both for "nothing removed"
/// and some failures, so the boolean alone is not a safe freshness boundary.
@visibleForTesting
Future<bool> deleteAllWebViewCookiesWithVerification({
  required Future<bool> Function() deleteAllCookies,
  required Future<int> Function() remainingCookieCount,
}) async {
  final bool deleted;
  try {
    deleted = await deleteAllCookies();
  } catch (_) {
    return false;
  }
  if (deleted) return true;
  try {
    return await remainingCookieCount() == 0;
  } on UnimplementedError {
    // Android cannot enumerate cookies (getAllCookies is unimplemented in
    // flutter_inappwebview_android), and its `false` from removeAllCookies
    // means "no cookies were removed" — the normal result for an already-empty
    // store. Treating that as failure would block every fresh SSO sign-in and
    // permanently arm the incomplete-logout fence on Android, so when
    // verification is unavailable the non-throwing delete is the postcondition.
    return true;
  } catch (_) {
    return false;
  }
}

/// Check if WebView is supported on the current platform.
///
/// Proxy/SSO auth WebViews are only supported on iOS and Android.
@visibleForTesting
bool? debugIsWebViewSupportedOverride;

bool get isWebViewSupported =>
    debugIsWebViewSupportedOverride ??
    (!kIsWeb && (Platform.isIOS || Platform.isAndroid));

/// Helper for managing WebView data and cookies.
///
/// This is isolated in its own file to prevent platform coupling issues
/// when the WebView package isn't available.
class WebViewCookieHelper {
  // Released once drained so a completed chain does not keep its creating
  // zone alive; later callers would be stranded if that zone stopped running,
  // as a finished fake-async widget test does.
  static Future<void>? _dataOperationTail;
  static bool _fullClearRequired = false;
  static int _fullClearGeneration = 0;

  static Future<T> _serializeDataOperation<T>(Future<T> Function() operation) {
    final result = (_dataOperationTail ?? Future<void>.value()).then<T>(
      (_) => operation(),
    );
    // A failed platform operation must not strand later auth flows. Individual
    // callers still receive the original result/error while the shared barrier
    // advances after either outcome.
    late final Future<void> tail;
    tail = result
        .then<void>((_) {}, onError: (Object _, StackTrace _) {})
        .whenComplete(() {
          if (identical(_dataOperationTail, tail)) _dataOperationTail = null;
        });
    _dataOperationTail = tail;
    return result;
  }

  /// The auth web view that started last owns the store. A sign-in window
  /// wipes the store once it is left and again once its web view is gone,
  /// after its closing animation; an auth page started meanwhile owns it
  /// then, and the older window wipes nothing.
  static Object? _signInStoreOwner;

  /// Makes the auth web view starting now the store's owner.
  static Object claimSignInStore() => _signInStoreOwner = Object();

  /// Whether [owner], from [claimSignInStore], still owns the store.
  static bool ownsSignInStore(Object? owner) =>
      owner != null && identical(_signInStoreOwner, owner);

  /// Sign-in windows open now ([openSignInWindow]); none, a clean-up that
  /// worked clears the mark.
  static int _openSignInWindows = 0;

  /// Marks the store as holding a sign-in window's data before that window
  /// shows anything ([SignInStoreMark], synced to disk), in order with every
  /// clean-up. False when the disk did not take it: the window must not
  /// load. Each true is ended by one [closeSignInWindow], once the window's
  /// web view is gone.
  static Future<bool> openSignInWindow() {
    _openSignInWindows++;
    return _serializeDataOperation(() async {
      final marked = await SignInStoreMark.write(SignInStoreDebt.window);
      if (!marked) _openSignInWindows--;
      return marked;
    });
  }

  /// The window [openSignInWindow] marked for is gone; its mark stays until
  /// a clean-up after this one works.
  static void closeSignInWindow() {
    if (_openSignInWindows > 0) _openSignInWindows--;
  }

  static Future<T> runSerializedDataOperation<T>(
    Future<T> Function() operation,
  ) => _serializeDataOperation(operation);

  /// Waits until every cookie/storage mutation requested before this call has
  /// completed. Proxy auth uses this before constructing its WebView so a late
  /// logout purge cannot erase the new flow's cookies or local storage.
  static Future<void> waitForPendingDataOperations() =>
      _dataOperationTail ?? Future<void>.value();

  /// True when a logout full-data purge failed in this process, or its durable
  /// incomplete-logout marker still requires recovery after a restart, or the
  /// store may hold a sign-in window's data ([SignInStoreMark], once read
  /// this run): one is open, a clean-up failed, or the app stopped while one
  /// was open.
  static bool get requiresSuccessfulFullClear =>
      _fullClearRequired ||
      UnfinishedSignOuts.stored().any ||
      (SignInStoreMark.owed ?? SignInStoreDebt.none) != SignInStoreDebt.none;

  /// Whether an earlier sign-in's data is still owed a clear now, after every
  /// clean-up asked for before. A sign-in page asks before it uses the store
  /// itself: what it owes later is its own.
  static Future<bool> owesEarlierClear() => _serializeDataOperation(() async {
    await SignInStoreMark.read();
    return requiresSuccessfulFullClear;
  });

  /// Establishes a successful full-data boundary before a new auth WebView is
  /// created. Ordinary proxy navigation preserves cookies; only a prior failed
  /// or incomplete logout causes this method to purge them. [wanted] says, as
  /// its turn comes, whether whoever asked still wants it: if not, nothing is
  /// purged, what is owed stays owed, and the answer is false.
  static Future<bool> ensurePendingLogoutDataCleared({
    bool Function()? wanted,
    @visibleForTesting Future<bool> Function()? clearAllDataForTesting,
  }) {
    if (clearAllDataForTesting == null && !isWebViewSupported) {
      return Future<bool>.value(true);
    }
    // Claim a currently-known requirement before queueing so an older purge
    // cannot release the flag while this newer boundary is still pending.
    int? clearGeneration = requiresSuccessfulFullClear
        ? _claimFullClearRequirement()
        : null;
    return _serializeDataOperation(() async {
      await SignInStoreMark.read();
      if (!requiresSuccessfulFullClear) return true;
      if (wanted != null && !wanted()) return false;
      clearGeneration ??= _claimFullClearRequirement();
      final success =
          await (clearAllDataForTesting ?? _clearAllWebViewDataUnlocked)();
      // This helper owns only the serialized WebView boundary. The durable
      // incomplete-logout fence is shared with secure-storage cleanup and must
      // be mutated exclusively through IncompleteLogoutFence's generation-
      // checked queue. AuthStateManager clears it after both cleanup domains
      // succeed; an older WebView completion must never erase a newer logout.
      // A full clear requested while this recovery was running owns the flag.
      // Its queued completion is the only one allowed to release that newer
      // requirement.
      if (clearGeneration == _fullClearGeneration) {
        _fullClearRequired = !success;
        await (success ? _settleSignInStore(full: true) : _oweFullClear());
      }
      return success;
    });
  }

  /// Wipes the store a sign-in window used: its cookies and its website
  /// data, both attempted whichever fails, as one operation an auth WebView
  /// opened meanwhile waits for. One failing leaves a full clear owed at
  /// once, which the next auth WebView makes before it loads anything
  /// ([ensurePendingLogoutDataCleared]), after a restart too: the window's
  /// mark ([openSignInWindow]) stays. Both working, the mark goes once no
  /// sign-in window is open.
  static Future<bool> wipeSignInStore({
    @visibleForTesting Future<bool> Function()? clearCookiesForTesting,
    @visibleForTesting Future<bool> Function()? clearWebsiteDataForTesting,
  }) {
    // No WebView here: no store to wipe, and nothing owed.
    if (clearCookiesForTesting == null && !isWebViewSupported) {
      return Future<bool>.value(true);
    }
    return _serializeDataOperation(() async {
      final cookies = await (clearCookiesForTesting ?? _clearCookiesUnlocked)();
      if (!cookies) await _oweFullClear();
      final data =
          await (clearWebsiteDataForTesting ?? _clearWebsiteDataUnlocked)();
      if (cookies && !data) await _oweFullClear();
      if (cookies && data) await _settleSignInStore(full: false);
      return cookies && data;
    });
  }

  /// A failed clean-up's debt: only a full clear settles it, in this run
  /// and on disk. A failed write still leaves it owed in this run, and a
  /// window's own mark on disk. Not the incomplete-logout fence: that
  /// one also keeps saved sign-ins from coming back, which a web view's
  /// leftovers must not do.
  static Future<void> _oweFullClear() async {
    _fullClearRequired = true;
    await SignInStoreMark.write(SignInStoreDebt.full);
  }

  /// Marks the store as holding an account that was signed out, as an open
  /// sign-in window marks it: the next account sign-in page clears it before
  /// it loads, after a restart too. Embeds and Hermes' pages do not ask.
  ///
  /// Not in turn with the clean-ups, one of which may hang: one running
  /// already clears that account's data as well, so it may take the mark.
  /// A mark the disk did not take holds for this run.
  ///
  /// [everything], all accounts signed out of: only a full clear settles
  /// that, and Hermes' pages make it as well ([clearOwedToEverybody]).
  static Future<bool> clearBeforeNextSignIn({bool everything = false}) async {
    if (!isWebViewSupported) return true;
    final debt = everything ? SignInStoreDebt.full : SignInStoreDebt.window;
    if (await SignInStoreMark.write(debt)) return true;
    _fullClearRequired = true;
    return false;
  }

  /// Before a Hermes page uses the store: clears it when a full clear is owed or
  /// under way, as after signing out of all accounts. What signing out of one account
  /// leaves to the next sign-in page is none of Hermes'. False when it could
  /// not be cleared.
  static Future<bool> clearOwedToEverybody({
    @visibleForTesting Future<bool> Function()? clearAllDataForTesting,
  }) async {
    if (clearAllDataForTesting == null && !isWebViewSupported) return true;
    bool owed() =>
        _fullClearRequired || SignInStoreMark.owed == SignInStoreDebt.full;
    await SignInStoreMark.read();
    if (!owed()) return true;
    final cleared = await ensurePendingLogoutDataCleared(
      wanted: owed,
      clearAllDataForTesting: clearAllDataForTesting,
    );
    return cleared || !owed();
  }

  /// A clean-up worked ([full] when it was a full clear): the store holds
  /// no sign-in window's data, unless one is open. While a full clear is
  /// owed or on its way, a wipe settles nothing: the mark on disk may be all
  /// that tells the next run.
  static Future<void> _settleSignInStore({required bool full}) async {
    if (_openSignInWindows > 0 || (!full && _fullClearRequired)) return;
    await SignInStoreMark.settle(full: full);
  }

  static int _claimFullClearRequirement() {
    _fullClearRequired = true;
    return ++_fullClearGeneration;
  }

  static Future<bool> _requestFullClear(Future<bool> Function() clearAllData) {
    // Claim the flag synchronously, before serialisation can queue this clear
    // behind an older operation. Only this newest generation may release it.
    final clearGeneration = _claimFullClearRequirement();
    return _serializeDataOperation(() async {
      final success = await clearAllData();
      if (clearGeneration == _fullClearGeneration) {
        _fullClearRequired = !success;
        await (success ? _settleSignInStore(full: true) : _oweFullClear());
      }
      return success;
    });
  }

  /// Clears all WebView cookies.
  ///
  /// Returns true if cookies were cleared, false if not supported or failed.
  /// Checks platform support internally, so safe to call on any platform.
  /// [wanted] is asked as its turn comes: no longer, nothing is cleared.
  static Future<bool> clearCookies({bool Function()? wanted}) async {
    // Only supported on mobile platforms
    if (!isWebViewSupported) return false;

    return _serializeDataOperation(
      () async => (wanted?.call() ?? true) && await _clearCookiesUnlocked(),
    );
  }

  /// Clears persistent website storage without changing the logout marker.
  /// Fresh SSO sessions use this together with verified cookie deletion so a
  /// prior identity cannot survive in local/session storage or IndexedDB.
  /// [wanted] is asked as for [clearCookies].
  static Future<bool> clearWebsiteData({bool Function()? wanted}) async {
    if (!isWebViewSupported) return false;
    return _serializeDataOperation(
      () async => (wanted?.call() ?? true) && await _clearWebsiteDataUnlocked(),
    );
  }

  static Future<bool> _clearWebsiteDataUnlocked() async {
    try {
      await _clearWebStorage();
      DebugLogger.auth('WebView storage cleared', scope: 'auth/webview');
      return true;
    } catch (error) {
      DebugLogger.warning(
        'webview-storage-clear-failed',
        scope: 'auth/webview',
        data: {'errorType': error.runtimeType.toString()},
      );
      return false;
    }
  }

  /// Sets [cookies] for [url]'s own host only (no `Domain`), at `/`, as
  /// session cookies the page's scripts cannot read: a sign-in proxy's
  /// session carried into a fresh sign-in window. Returns whether every one
  /// was written. One refused leaves the window without it, and the proxy
  /// asks for its sign-in, as before.
  static Future<bool> setSessionCookies(
    String url,
    Map<String, String> cookies,
  ) async {
    if (cookies.isEmpty) return true;
    final uri = Uri.tryParse(url);
    if (!isWebViewSupported || uri == null || uri.host.isEmpty) return false;
    final origin = WebUri(
      Uri(
        scheme: uri.scheme,
        host: networkHost(uri.host),
        port: uri.hasPort ? uri.port : null,
        path: '/',
      ).toString(),
    );
    return _serializeDataOperation(() async {
      final CookieManager manager;
      try {
        manager = CookieManager.instance();
      } catch (error) {
        // No web view plugin: no cookie is set, and nothing is thrown at a
        // sign-in whose request is already begun.
        DebugLogger.warning(
          'sign-in-cookie-set-failed',
          scope: 'auth/webview',
          data: {'errorType': error.runtimeType.toString()},
        );
        return false;
      }
      var all = true;
      for (final MapEntry(:key, :value) in cookies.entries) {
        try {
          final written = await manager.setCookie(
            url: origin,
            name: key,
            value: value,
            path: '/',
            isSecure: uri.scheme.toLowerCase() == 'https',
            isHttpOnly: true,
          );
          all = all && written;
        } catch (error) {
          DebugLogger.warning(
            'sign-in-cookie-set-failed',
            scope: 'auth/webview',
            data: {'errorType': error.runtimeType.toString()},
          );
          all = false;
        }
      }
      return all;
    });
  }

  static Future<bool> _clearCookiesUnlocked() {
    final manager = CookieManager.instance();
    return deleteAllWebViewCookiesWithVerification(
      deleteAllCookies: manager.deleteAllCookies,
      remainingCookieCount: () async => (await manager.getAllCookies()).length,
    );
  }

  /// Deletes only the supplied cookie identities at one exact origin.
  static Future<bool> deleteCookieIdentitiesForOrigin(
    String origin,
    Set<String> identities,
  ) => _serializeDataOperation(
    () => deleteCookieIdentitiesForOriginUnlocked(origin, identities),
  );

  /// Performs an exact-cookie deletion inside an already-serialized mutation.
  static Future<bool> deleteCookieIdentitiesForOriginUnlocked(
    String origin,
    Set<String> identities,
  ) async {
    if (!isWebViewSupported) return true;
    final given = Uri.tryParse(origin);
    final uri = given == null ? null : networkUri(given);
    if (uri == null ||
        (uri.scheme != 'http' && uri.scheme != 'https') ||
        uri.host.isEmpty) {
      return false;
    }
    final url = WebUri(
      uri
          .replace(
            path: uri.path.isEmpty ? '/' : uri.path,
            query: null,
            fragment: null,
          )
          .toString(),
    );
    try {
      final manager = CookieManager.instance();
      if (identities.isEmpty) return true;
      final cookies = await manager.getCookies(url: url);
      var success = true;
      for (final cookie in cookies.where(
        (cookie) => identities.contains(cookieIdentity(cookie)),
      )) {
        final deleted = Platform.isAndroid
            ? await _expireAndroidCookie(manager, url, cookie)
            : await manager.deleteCookie(
                url: url,
                name: cookie.name,
                path: cookie.path ?? '/',
                domain: cookie.domain,
              );
        success = success && deleted;
      }
      final remaining = await manager.getCookies(url: url);
      return success &&
          remaining.every(
            (cookie) => !identities.contains(cookieIdentity(cookie)),
          );
    } catch (error) {
      DebugLogger.warning(
        'origin-cookie-clear-failed',
        scope: 'auth/webview',
        data: {'errorType': error.runtimeType.toString()},
      );
      return false;
    }
  }

  /// inappwebview's Android `deleteCookie` writes `Domain=` whenever the
  /// cookie reports one and never `Secure`, so Chromium refuses to expire a
  /// `__Host-`/`__Secure-` cookie (the Hermes dashboard session) and a
  /// host-only one stays. Expire it under every identity core's rule lists;
  /// the caller re-reads the store to confirm.
  static Future<bool> _expireAndroidCookie(
    CookieManager manager,
    WebUri url,
    Cookie cookie,
  ) async {
    var any = false;
    for (final expiry in androidWebViewCookieExpiries(
      url: url.uriValue,
      name: cookie.name,
      path: cookie.path,
      domain: cookie.domain,
    )) {
      final written = await manager.setCookie(
        url: url,
        name: cookie.name,
        value: '',
        path: expiry.path,
        domain: expiry.domain,
        maxAge: 0,
        isSecure: expiry.secure,
      );
      any = any || written;
    }
    return any;
  }

  static Future<Set<String>> cookieIdentitiesForOrigin(String origin) async {
    if (!isWebViewSupported) return const {};
    final given = Uri.tryParse(origin);
    final uri = given == null ? null : networkUri(given);
    if (uri == null || uri.host.isEmpty) return const {};
    final cookies = await CookieManager.instance().getCookies(
      url: WebUri(
        uri
            .replace(
              path: uri.path.isEmpty ? '/' : uri.path,
              query: null,
              fragment: null,
            )
            .toString(),
      ),
    );
    return cookies
        .where(
          (cookie) => webViewCookieBelongsToExactHost(
            cookie.domain,
            uri.host.toLowerCase(),
          ),
        )
        .map(cookieIdentity)
        .toSet();
  }

  static String cookieIdentity(Cookie cookie) => cookieIdentityParts(
    name: cookie.name,
    path: cookie.path,
    domain: cookie.domain,
  );

  static String cookieIdentityParts({
    required String name,
    String? path,
    String? domain,
  }) => webViewCookieIdentity(name: name, path: path, domain: domain);

  /// Clears all WebView data including cookies, localStorage, and cache.
  ///
  /// This should be called on logout to ensure SSO sessions are fully cleared.
  /// Returns true if all data was cleared successfully.
  static Future<bool> clearAllWebViewData() async {
    if (!isWebViewSupported) return false;
    return _requestFullClear(_clearAllWebViewDataUnlocked);
  }

  static Future<bool> _clearAllWebViewDataUnlocked() async {
    var success = true;

    // Clear cookies and verify the postcondition. A `false` platform result can
    // mean either an already-empty store or a failure.
    final cookiesCleared = await _clearCookiesUnlocked();
    if (cookiesCleared) {
      DebugLogger.auth('WebView cookies cleared', scope: 'auth/webview');
    } else {
      DebugLogger.warning('webview-cookie-clear-failed', scope: 'auth/webview');
      success = false;
    }

    // Clear localStorage and other persistent website data.
    try {
      await _clearWebStorage();
      DebugLogger.auth('WebView storage cleared', scope: 'auth/webview');
    } catch (e) {
      DebugLogger.warning(
        'webview-storage-clear-failed',
        scope: 'auth/webview',
        data: {'errorType': e.runtimeType.toString()},
      );
      success = false;
    }

    // Clear the shared WebView cache separately so unsupported storage APIs
    // don't skip cache removal on supported platforms.
    try {
      await InAppWebViewController.clearAllCache();
      DebugLogger.auth('WebView cache cleared', scope: 'auth/webview');
    } catch (e) {
      DebugLogger.warning(
        'webview-cache-clear-failed',
        scope: 'auth/webview',
        data: {'errorType': e.runtimeType.toString()},
      );
      success = false;
    }

    return success;
  }

  static Future<void> _clearWebStorage() async {
    if (Platform.isAndroid) {
      await WebStorageManager.instance().deleteAllData();
      return;
    }

    if (Platform.isIOS) {
      await WebStorageManager.instance().removeDataModifiedSince(
        dataTypes: _appleWebsiteDataTypes,
        date: DateTime.fromMillisecondsSinceEpoch(0),
      );
      return;
    }
  }

  /// Gets cookies from the current WebView cookie store.
  ///
  /// This can be used to extract session cookies set by proxy authentication
  /// and pass them to HTTP clients like Dio.
  ///
  /// Returns a map of cookie names to values, or empty map if unavailable.
  static Future<Map<String, String>> getCookiesFromController(
    InAppWebViewController controller,
  ) async {
    if (!isWebViewSupported) return {};

    return _serializeDataOperation(() async {
      try {
        final url = await controller.getUrl();
        if (url == null) return <String, String>{};

        final cookies = await CookieManager.instance().getCookies(
          url: url,
          webViewController: controller,
        );
        final cookieMap = <String, String>{};
        for (final cookie in cookies) {
          cookieMap[cookie.name] = cookie.value;
        }

        DebugLogger.auth(
          'Retrieved ${cookieMap.length} cookies from WebView',
          scope: 'auth/webview',
        );
        return cookieMap;
      } catch (e) {
        DebugLogger.warning(
          'webview-get-cookies-failed',
          scope: 'auth/webview',
          data: {'errorType': e.runtimeType.toString()},
        );
        return <String, String>{};
      }
    });
  }

  /// Formats cookies as a Cookie header string.
  ///
  /// This converts a map of cookie names to values into a properly formatted
  /// Cookie header that can be sent with HTTP requests.
  static String formatCookieHeader(Map<String, String> cookies) {
    if (cookies.isEmpty) return '';
    return cookies.entries.map((e) => '${e.key}=${e.value}').join('; ');
  }
}

@visibleForTesting
Set<WebsiteDataType> get appleWebsiteDataTypesForTesting =>
    _appleWebsiteDataTypes;

@visibleForTesting
Future<T> serializeWebViewDataOperationForTesting<T>(
  Future<T> Function() operation,
) => WebViewCookieHelper._serializeDataOperation(operation);

@visibleForTesting
Future<bool> requestFullWebViewClearForTesting(
  Future<bool> Function() clearAllData,
) => WebViewCookieHelper._requestFullClear(clearAllData);

@visibleForTesting
bool get webViewFullClearRequiredForTesting =>
    WebViewCookieHelper._fullClearRequired;

@visibleForTesting
Future<void> resetWebViewCookieHelperForTesting() async {
  await WebViewCookieHelper._dataOperationTail;
  WebViewCookieHelper._dataOperationTail = null;
  WebViewCookieHelper._fullClearRequired = false;
  WebViewCookieHelper._fullClearGeneration = 0;
  WebViewCookieHelper._openSignInWindows = 0;
  SignInStoreMark.debugForget();
}
