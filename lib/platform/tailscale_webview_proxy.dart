import 'dart:async';
import 'dart:io' show Platform;
import 'dart:math';

import 'package:collection/collection.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart'
    show PlatformInfo;
import 'package:conduit_core/features/tailscale/models/tailscale_models.dart';
import 'package:conduit_core/features/tailscale/providers/tailscale_overrides_sync.dart';
import 'package:conduit_core/features/tailscale/providers/tailscale_providers.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_host_key.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_host_patterns.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_page_script.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_router.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform, kIsWeb, visibleForTesting;
import 'package:flutter/services.dart' show MethodChannel;
import 'package:flutter/widgets.dart' show State, StatefulWidget, VoidCallback;
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// Synchronizes Conduit's inbuilt Tailscale loopback proxy with in-app
/// WebViews (`WKWebsiteDataStore.proxyConfigurations` on iOS 17+ and
/// `androidx.webkit.ProxyController` on Android) so OAuth / reverse-proxy
/// browser sign-in works against Tailscale-only servers.
final tailscaleWebViewProxyProvider = Provider<void>((ref) {
  ref.watch(tailscaleControllerProvider);
  final router = ref.watch(tailscaleRouterProvider);
  // The router holds the saved servers' overrides; a change to them changes
  // the rules without a new snapshot. A sign-in page's server not saved yet
  // asks for the rule itself ([TailscaleWebViewGate]).
  ref.watch(tailscaleServerOverridesSyncProvider);
  _webViewProxySync.request(router);
});

final _webViewProxySync = WebViewProxySync<TailscaleRouter>(_syncWebViewProxy);

/// Runs one sync at a time. The platform calls of an older sync can finish
/// after a newer one starts, so a request made while one runs waits for it,
/// and only the newest of those runs next.
@visibleForTesting
final class WebViewProxySync<T> {
  WebViewProxySync(this._apply);

  /// Applies a state; answers whether its rule is in force, false when
  /// nothing of it is, and null when that can't be told. It writes to the
  /// platform only while `current` answers true.
  final Future<bool?> Function(T state, bool Function() current) _apply;
  T? _next;
  bool _hasNext = false;
  bool _running = false;
  bool _installed = false;
  Completer<bool>? _idle;

  /// Counts requests. An apply may write only while no newer state has been
  /// requested since its own: then it is the newest, however late it runs.
  int _version = 0;

  /// The version whose apply last finished; [_installed] is its answer.
  int _answered = -1;

  /// What the last apply was given ([_ruleOf]).
  Object? _made;

  /// Whether the rule [state] makes now is in force or on its way: a change
  /// to it may not have asked for its rule yet, or the platform failed.
  bool isFor(T state) =>
      (_running || _installed) &&
      const DeepCollectionEquality().equals(
        _hasNext ? _ruleOf(_next) : _made,
        _ruleOf(state),
      );

  static Object? _ruleOf(Object? state) =>
      state is TailscaleRouter ? _webViewRule(state) : state;

  /// Whether a rule may be in force: one was applied, or tried and not refused
  /// for sure, and has not been taken back for sure since.
  bool get mayHoldRule => _mayHold.isNotEmpty;

  /// The applies whose rule may be in force, by their order.
  final _mayHold = <int>{};
  int _applies = 0;

  static bool _namesHosts(Object? state) =>
      state is! TailscaleRouter || _webViewRuleNamesHosts(state);

  /// Each time the newest state is in force.
  Stream<void> get taken => _taken.stream;
  final _taken = StreamController<void>.broadcast();

  void request(T state) {
    _version++;
    _next = state;
    _hasNext = true;
    if (_running) return;
    _running = true;
    unawaited(_drain());
  }

  /// Completes once the newest state requested so far has been applied,
  /// with whether its rule is in force.
  Future<bool> get applied => _running
      ? (_idle ??= Completer<bool>()).future
      : Future.value(_installed);

  Future<void> _drain() async {
    try {
      var retried = false;
      while (_hasNext) {
        final state = _next as T;
        _hasNext = false;
        _next = null;
        // A platform call that never settles would hold every later rule,
        // a sign-in page's server let go too: it is waited on no longer,
        // and tried once more, as nothing else may ask again. Should it
        // finish while still the newest, it says what is in force.
        final version = _version;
        _made = _ruleOf(state);
        final namesHosts = _namesHosts(state);
        final apply = ++_applies;
        if (namesHosts) _mayHold.add(apply);
        final applying = _apply(state, () => _version == version);
        unawaited(
          applying.then((inForce) {
            // Told of an older state too. The platform takes the calls in
            // their order: one that took the rule back did so for those before
            // it, and one that was refused leaves them.
            if (namesHosts) {
              if (inForce == false) _mayHold.remove(apply);
            } else if (inForce == true) {
              _mayHold.removeWhere((earlier) => earlier < apply);
            }
            if (_version != version) return;
            _installed = inForce == true;
            _answered = version;
            if (inForce != true) return;
            _taken.add(null);
          }, onError: (_) {}),
        );
        var stalled = false;
        await applying.timeout(
          kTailscaleNodeWait,
          onTimeout: () {
            stalled = true;
            return false;
          },
        );
        // Not in force until an apply of the newest state says it is.
        if (_answered != _version) _installed = false;
        if (stalled && !_hasNext && !retried) {
          retried = true;
          _next = state;
          _hasNext = true;
        } else if (_hasNext) {
          retried = false;
        }
      }
    } finally {
      _running = false;
      final idle = _idle;
      _idle = null;
      idle?.complete(_installed);
    }
  }
}

/// The scripts for a web view that opens [page], one of a server or one that
/// may go on to one ([tailscalePageScript]): none when no server is set to
/// always use Tailscale. For a web view made once its rule is ready
/// ([TailscaleWebViewGate]).
List<UserScript> tailscalePageScripts(Uri? page) {
  final script = tailscalePageScript(
    TailscaleWebViewGate.debugEmbedRule?.router ?? TailscaleRouter.instance,
    page: page,
  );
  return [
    if (script.isNotEmpty)
      UserScript(
        source: script,
        injectionTime: UserScriptInjectionTime.AT_DOCUMENT_START,
        forMainFrameOnly: false,
        allowedOriginRules: const {'*'},
      ),
  ];
}

typedef WhyNotShown = String Function(AppLocalizations l10n);

/// Holds a sign-in page's first load until the web views' rule counts its
/// server, saved or not yet: the server is held as saved with [routing]
/// until [dispose] ([TailscaleRouter.holdDraft]), the saved servers are read
/// (or the node wait passes, and what is known is all there is), and that
/// rule is applied. [ready] is false when the page needs the rule (its
/// server goes through the node, or is refused) and it is not in force: the
/// page then shows its failure, not the server, and may ask again. One gate
/// serves a page for as long as it is open.
final class TailscaleWebViewGate {
  TailscaleWebViewGate(
    String url,
    ServerTailscaleRouting routing, {
    TailscaleRouter? router,
    WebViewProxySync<TailscaleRouter>? sync,
  }) : _page = Uri.tryParse(url),
       _routing = routing {
    final proxy = sync ?? debugEmbedRule?.sync ?? _platformSync;
    if (proxy == null) {
      _ready = () async => true;
      _refuses = (_) async => false;
      return;
    }
    final active = router ?? debugEmbedRule?.router ?? TailscaleRouter.instance;
    _router = active;
    final letGo = active.holdDraft(url, routing);
    _release = () {
      letGo();
      proxy.request(active);
    };
    // A platform that never acknowledges the rule is not waited on for
    // ever: what needs the rule then stays shut.
    Future<bool> applied() =>
        proxy.applied.timeout(kTailscaleNodeWait, onTimeout: () => false);
    // A web view's rule is by host: one the rule covers needs it, even
    // for a page whose own server goes direct (another server on the
    // host set to Always), as the page could go on to that server.
    bool needsRule(Uri page, ServerTailscaleRouting routing) =>
        active.decide(page, explicitOverride: routing, waited: true)
            is! TailscaleDirectRoute ||
        _ruleCovers(active, tailscaleHostKey(page.host));
    final page = _page;
    _ready = () async {
      await active.waitForServers();
      proxy.request(active);
      if (await applied()) return true;
      return page == null || page.host.isEmpty || !needsRule(page, routing);
    };
    _refuses = (later) async {
      if (!needsRule(later, _routingOf(later))) return false;
      if (!proxy.isFor(active)) proxy.request(active);
      return !await applied();
    };
  }

  /// Whether an embed may load, once the web views' rule is the one of what is
  /// saved now, or after [kTailscaleNodeWait]: right after a cold start it
  /// still refuses every host, or doesn't know the tailnet. With no rule in
  /// force, [page], as it will be loaded, loads only if it needs none.
  /// Without one it is a page of the app's own, which may ask for any host:
  /// it loads only where the system can't take that rule, as nothing could
  /// ever open it there. A rule it could take and didn't keeps it shut.
  ///
  /// Where no server asks for a rule and none may still be in force, there is
  /// nothing to wait for, nor to keep shut.
  static Future<bool> embedReady([Uri? page]) async {
    final proxy = debugEmbedRule?.sync ?? _platformSync;
    if (proxy == null) return true;
    final router = debugEmbedRule?.router ?? TailscaleRouter.instance;
    WebViewRules? takes;
    final told = (debugEmbedRule?.takes ?? _systemTakes()).then(
      (told) => takes = told,
    );
    final limit = Completer<bool>();
    final timer = Timer(kTailscaleNodeWait, () => limit.complete(false));
    // One already in force is not set again: that could stop other embeds.
    void ask() {
      if (!proxy.isFor(router)) proxy.request(router);
    }

    bool needsNone() => !proxy.mayHoldRule && !_webViewRuleNamesHosts(router);

    try {
      ask();
      await router.waitForWebViewRule();
      ask();
      if (needsNone()) return true;
      if (await Future.any([proxy.applied, limit.future])) return true;
      // An earlier rule may have been refused meanwhile.
      if (needsNone()) return true;
      if (page == null) {
        await Future.any([told, limit.future]);
        return takes != null && !takes!.canTake(router);
      }
    } finally {
      timer.cancel();
    }
    // An address that can't be read is not known to need no rule.
    if (!page.hasScheme || page.host.isEmpty) return false;
    return router.decide(
          page,
          explicitOverride: ServerTailscaleRouting.auto,
          waited: router.switchRead,
        ) is TailscaleDirectRoute &&
        !_ruleCovers(router, tailscaleHostKey(page.host));
  }

  /// Each time the web views' rule is in force: an embed that was not
  /// [embedReady] may be by then ([OpensLater]).
  static Stream<void> get _ruleTaken =>
      (debugEmbedRule?.sync ?? _platformSync)?.taken ?? const Stream.empty();

  /// Stands in for the platform's, for embeds and for a page's own gate.
  @visibleForTesting
  static ({
    TailscaleRouter router,
    WebViewProxySync<TailscaleRouter> sync,
    Future<WebViewRules> takes,
  })?
  debugEmbedRule;

  /// The rules this system's web views take: from iOS 17, and on Android by
  /// its web view. The most when it can't be told.
  static Future<WebViewRules> _systemTakes() async {
    if (Platform.isIOS) {
      return PlatformInfo.iOSVersion >= 17
          ? WebViewRules.someHosts
          : WebViewRules.none;
    }
    try {
      return await _androidTakes();
    } catch (_) {
      return WebViewRules.someHosts;
    }
  }

  /// Web views take a rule only on iOS and Android.
  static WebViewProxySync<TailscaleRouter>? get _platformSync =>
      kIsWeb || (!Platform.isAndroid && !Platform.isIOS)
      ? null
      : _webViewProxySync;

  final Uri? _page;
  final ServerTailscaleRouting _routing;
  late final Future<bool> Function() _ready;
  late final Future<bool> Function(Uri later) _refuses;
  void Function()? _release;
  TailscaleRouter? _router;

  /// Whether a saved-server list that could not be read is why a page is not
  /// shown: this gate's own, not [ready]; the one [at], whose load failed; or
  /// [stopped], which it was not let go on to.
  bool serversUnread({Uri? at, Uri? stopped}) {
    final page = at ?? stopped ?? _page;
    if (page == null) return false;
    return _router?.webViewRefusalFor(
          page,
          routing: _routingOf(page),
          leavesOutDirect:
              at != null && defaultTargetPlatform == TargetPlatform.android,
        ) !=
        null;
  }

  /// What a page not [ready], or whose load of [at] failed, says: that
  /// ([serversUnread]), else its own words. [stops] asks it itself.
  WhyNotShown why(WhyNotShown otherwise, {Uri? at, Uri? stopped}) =>
      serversUnread(at: at, stopped: stopped)
      ? (l10n) => l10n.webPageServersUnread
      : otherwise;

  /// The page's own host is reached as its server is, any other as saved.
  ServerTailscaleRouting _routingOf(Uri page) =>
      tailscaleHostKey(page.host) == tailscaleHostKey(_page?.host ?? '')
      ? _routing
      : ServerTailscaleRouting.auto;

  /// Whether the page may load: once the saved servers are read and the
  /// rule is applied, true unless the page needs a rule not in force.
  Future<bool> ready() => _ready();

  /// Whether [action], a navigation of the page this gate opened, must be
  /// cancelled: it goes to a host that needs the rule, and the rule is not in
  /// force. When it is the page itself, [onPage] is told why first, for the
  /// window to stop and say it; a frame alone stays empty.
  ///
  /// With no rule, this is all that keeps a redirect off the ordinary
  /// network, and it hears of navigations only (#2143). iOS asks for every
  /// hop of the page and its frames; Android for the page's own GETs, not
  /// for a form it posts, a 307 or 308 after one, or a frame. Neither asks
  /// for images, scripts and requests.
  Future<bool> stops(
    NavigationAction action,
    void Function(WhyNotShown why) onPage,
  ) async {
    final url = action.request.url;
    if (url == null || !await stopsAddress(url)) return false;
    if (action.isForMainFrame) {
      onPage(why((l10n) => l10n.signInNeedsTailscale(url.host), stopped: url));
    }
    return true;
  }

  /// [stops] for a web view that is not Flutter's, which tells an address
  /// alone.
  Future<bool> stopsAddress(Uri url) async {
    if (!(url.isScheme('http') || url.isScheme('https'))) return false;
    if (url.host.isEmpty || !await _refuses(url)) return false;
    DebugLogger.warning(
      'webview-later-host-stopped',
      scope: 'tailscale/webview',
    );
    return true;
  }

  void dispose() {
    final release = _release;
    _release = null;
    release?.call();
  }
}

/// An embed that [TailscaleWebViewGate.embedReady] kept shut, and that opens
/// by itself once the rule is in force.
mixin OpensLater<T extends StatefulWidget> on State<T> {
  StreamSubscription<void>? _ruleTaken;

  /// Calls [open] once, when the rule is next in force. The embed may have
  /// been opened or changed by then: [open] looks.
  void openOnceRuleTaken(VoidCallback open) {
    unawaited(_ruleTaken?.cancel());
    _ruleTaken = TailscaleWebViewGate._ruleTaken.listen((_) {
      unawaited(_ruleTaken?.cancel());
      _ruleTaken = null;
      open();
    });
  }

  @override
  void dispose() {
    unawaited(_ruleTaken?.cancel());
    super.dispose();
  }
}

/// Whether the web view rule for [router] is for any host at all.
bool _webViewRuleNamesHosts(TailscaleRouter router) =>
    router.webViewsHeldBack || webViewRuleDomains(router).match.isNotEmpty;

/// Whether the web view rule for [router] names [host]: what it refuses
/// while the node is not ready, or sends through the node once it is, less
/// what it leaves out. For iOS a domain names its host and the hosts under
/// it; for Android as Chromium reads the rule.
bool _ruleCovers(TailscaleRouter router, String host) {
  // Held back, a page with no rule in force could go on to any host.
  if (router.webViewsHeldBack) return true;
  final rule = webViewRuleDomains(router);
  if (defaultTargetPlatform == TargetPlatform.android) {
    return chromiumRulesName(rule.androidProxied!, host);
  }
  bool names(String domain) {
    final name = domain.startsWith('*.') ? domain.substring(1) : domain;
    return name.startsWith('.')
        ? host.endsWith(name)
        : host == name || host.endsWith('.$name');
  }

  return rule.match.any(names) && !rule.excluded.any(names);
}

/// The domains the web view rule for [router] names: what goes through the
/// node once it is ready, else what is refused, for iOS ([match], less
/// [excluded]) and Android's reverse bypass ([androidProxied]), or, with
/// no list to reverse, every host but [androidBypassed]. Held back
/// ([TailscaleRouter.webViewsHeldBack]), no host is known to go direct
/// (#1864): the rule names every host (iOS matches every host when it
/// names none). Only Android leaves out a sign-in draft set to Direct only
/// ([TailscaleRouter.heldBackDirectHosts]): its bypass rule names one
/// origin, while iOS's excluded domain names every port and the hosts
/// under it too, where a server set to Always in the unread list may be.
@visibleForTesting
({
  List<String> match,
  List<String>? androidProxied,
  List<String> androidBypassed,
  List<String> excluded,
})
webViewRuleDomains(TailscaleRouter router) {
  if (router.webViewsHeldBack) {
    return (
      match: const [],
      androidProxied: null,
      androidBypassed: router.heldBackDirectHosts.toList(),
      excluded: const [],
    );
  }
  final excluded = router.webViewExcludedDomains();
  final ready = router.config.enabled && router.status.hasProxyReady;
  return ready
      ? (
          match: router.webViewMatchDomains(),
          androidProxied: router.webViewProxiedDomains(),
          androidBypassed: excluded,
          excluded: excluded,
        )
      : (
          match: router.webViewRefusedDomains(),
          androidProxied: router.webViewRefusedProxiedDomains(),
          androidBypassed: excluded,
          excluded: excluded,
        );
}

/// All that the rule for [router] is made from, to tell one from another.
Object _webViewRule(TailscaleRouter router) {
  final status = router.status;
  final rule = webViewRuleDomains(router);
  return [
    if (router.config.enabled && status.hasProxyReady) ...[
      status.proxyPort,
      status.proxyUsername,
      status.proxyPassword,
    ],
    router.webViewsHeldBack,
    rule.match,
    rule.androidProxied,
    rule.androidBypassed,
    rule.excluded,
  ];
}

/// Applies the rule for [router]; answers whether it is in force
/// ([WebViewProxySync._apply]). Each
/// platform write first asks [current]: a sync given up on (one call slow to
/// settle) may resume after a newer state was asked for, and must not undo
/// it. The platform takes these calls in the order they are made, so a write
/// made while current lands before any newer sync's.
Future<bool?> _syncWebViewProxy(
  TailscaleRouter router,
  bool Function() current,
) async {
  if (kIsWeb || (!Platform.isAndroid && !Platform.isIOS)) return false;
  try {
    final controller = ProxyController.instance();
    final status = router.status;
    final config = router.config;
    final rule = webViewRuleDomains(router);
    final heldBack = router.webViewsHeldBack;
    if (!config.enabled || !status.hasProxyReady) {
      // A server set to Always, and the tailnet while inbuilt Tailscale is
      // on, must not be reached on the ordinary network (#1860): send them
      // to a loopback port nothing listens on, so their pages fail to load.
      if (rule.match.isEmpty && !heldBack) {
        if (!current()) return false;
        await controller.clearProxyOverride();
        return Platform.isIOS ? await _ownStoresFollow(current) : true;
      }
      return await _setProxy(
        controller,
        current,
        proxyUrl:
            'http://${Platform.isAndroid ? androidProxyHost : '127.0.0.1'}'
            ':$kRefusingLoopbackPort',
        matchDomains: rule.match,
        androidProxiedDomains: rule.androidProxied,
        androidBypassedDomains: rule.androidBypassed,
        excludedDomains: rule.excluded,
        refusing: true,
      );
    }

    return await _setProxy(
      controller,
      current,
      proxyUrl:
          'http://${Platform.isAndroid ? androidProxyHost : '127.0.0.1'}'
          ':${status.proxyPort}',
      username: status.proxyUsername,
      password: status.proxyPassword,
      matchDomains: rule.match,
      androidProxiedDomains: rule.androidProxied,
      androidBypassedDomains: rule.androidBypassed,
      excludedDomains: rule.excluded,
    );
  } catch (error) {
    DebugLogger.warning(
      'webview-proxy-sync-failed',
      scope: 'tailscale/webview',
      data: {'error': error.toString()},
    );
    // Android refuses a rule before it sets any of it. On iOS the default store
    // may have it, and the app's own stores not.
    return Platform.isIOS ? null : false;
  }
}

/// The rule above is set on iOS's default store. A web view with a store of
/// its own (an incognito embed, the native embed sheet) takes it from there
/// when its store is made, and again here (`WebViewStoreProxyBridge`).
const _ownStores = MethodChannel('app.cogwheel.conduit/webview_store_proxy');

Future<bool> _ownStoresFollow(bool Function() current) async =>
    current() && (await _ownStores.invokeMethod<bool>('follow') ?? false);

/// The name Android's web views reach the loopback proxy by. Android tells
/// a challenge's host and realm and nothing else, not its port nor whether
/// a proxy asked, and any server on loopback can name the realm (the proxy
/// tells anyone who connects). Chromium resolves every `*.localhost` name
/// to loopback, so the proxy goes by one only this process knows, and only
/// a challenge from that name is the proxy's.
/// Points in-app web views at [proxyUrl] for [matchDomains] only. Every
/// domain matched must go through the node, so none falls back to the
/// ordinary network when the proxy cannot be reached. An Android web view
/// without reverse bypass cannot proxy only some domains: while [refusing],
/// it is left without a proxy rather than refuse every site, unless the
/// rule is for every host ([androidProxiedDomains] null), which it proxies
/// less [androidBypassedDomains]. Answers whether the rule is in force: false when
/// the web view cannot take it, null when only iOS's default store has it.
Future<bool?> _setProxy(
  ProxyController controller,
  bool Function() current, {
  required String proxyUrl,
  bool refusing = false,
  String? username,
  String? password,
  required List<String> matchDomains,
  required List<String>? androidProxiedDomains,
  required List<String> androidBypassedDomains,
  required List<String> excludedDomains,
}) async {
  if (Platform.isIOS) {
    if (!current()) return false;
    await controller.setProxyOverride(
      settings: ProxySettings(
        proxyRules: <ProxyRule>[
          ProxyRule(
            url: proxyUrl,
            username: username,
            password: password,
            matchDomains: matchDomains,
            excludedDomains: excludedDomains,
            allowFailover: false,
          ),
        ],
      ),
    );
    return await _ownStoresFollow(current) ? true : null;
  }
  if (!Platform.isAndroid) return false;
  final takes = await _androidTakes();
  if (takes == WebViewRules.none) return false;
  final supportsReverseBypass = takes == WebViewRules.someHosts;
  if (!current()) return false;
  final everyHost = androidProxiedDomains == null;
  if (!supportsReverseBypass && refusing && !everyHost) {
    await controller.clearProxyOverride();
    return false;
  }
  await controller.setProxyOverride(
    settings: androidProxySettings(
      proxyUrl: proxyUrl,
      reverse: supportsReverseBypass && !everyHost,
      androidProxiedDomains: androidProxiedDomains,
      androidBypassedDomains: androidBypassedDomains,
    ),
  );
  return true;
}

/// The rules a system's web views take: none, one for every host less some, or
/// one that names its hosts.
enum WebViewRules {
  none,
  everyHost,
  someHosts;

  /// Whether they can take the rule for [router], as [_setProxy] sets it: a
  /// web view with rules for every host only is left without one while that
  /// would refuse every site.
  bool canTake(TailscaleRouter router) => switch (this) {
    none => false,
    someHosts => true,
    everyHost =>
      router.config.enabled && router.status.hasProxyReady ||
          router.webViewsHeldBack ||
          webViewRuleDomains(router).match.isEmpty,
  };
}

Future<WebViewRules> _androidTakes() async {
  if (!await WebViewFeature.isFeatureSupported(WebViewFeature.PROXY_OVERRIDE)) {
    return WebViewRules.none;
  }
  return await WebViewFeature.isFeatureSupported(
        WebViewFeature.PROXY_OVERRIDE_REVERSE_BYPASS,
      )
      ? WebViewRules.someHosts
      : WebViewRules.everyHost;
}

/// Android's proxy settings for a rule: the hosts [androidProxiedDomains]
/// names through the proxy when [reverse], else every host but
/// [androidBypassedDomains]. A rule for every host ([androidProxiedDomains]
/// null: held back, #1864), refusing or through the node, also turns off
/// Chromium's implicit rules, by which localhost and link-local addresses go
/// direct: no host is known to go direct then, and only the hosts it names
/// are left out. (androidx.webkit adds the bypass rule `<-loopback>`,
/// needing no more than the proxy override itself.)
@visibleForTesting
ProxySettings androidProxySettings({
  required String proxyUrl,
  required bool reverse,
  required List<String>? androidProxiedDomains,
  required List<String> androidBypassedDomains,
}) => ProxySettings(
  proxyRules: <ProxyRule>[ProxyRule(url: proxyUrl)],
  bypassRules: reverse ? androidProxiedDomains! : androidBypassedDomains,
  reverseBypassEnabled: reverse,
  removeImplicitRules: androidProxiedDomains == null ? true : null,
);

@visibleForTesting
final String androidProxyHost = () {
  final random = Random.secure();
  final label = [
    for (var i = 0; i < 16; i++)
      random.nextInt(256).toRadixString(16).padLeft(2, '0'),
  ].join();
  return 'ts-$label.localhost';
}();

/// Answers a web view's authentication challenge with the loopback proxy's
/// credentials when the challenge is the proxy's own.
Future<HttpAuthResponse?> answerTailscaleProxyChallenge(
  InAppWebViewController controller,
  URLAuthenticationChallenge challenge,
) async => handleTailscaleWebViewProxyAuth(challenge);

/// Answers HTTP 407 proxy authentication challenges from Android/iOS WebViews
/// targeting Conduit's authenticated loopback `tsnet` proxy.
///
/// Returns null when [challenge] is not for Conduit's active loopback proxy.
@visibleForTesting
HttpAuthResponse? handleTailscaleWebViewProxyAuth(
  URLAuthenticationChallenge challenge, {
  TailscaleRouter? router,
}) {
  final space = challenge.protectionSpace;
  final ourRealm = space.realm == 'conduit-tailscale';
  final activeRouter = router ?? TailscaleRouter.instance;
  final ({String username, String password})? creds;
  if (defaultTargetPlatform == TargetPlatform.android) {
    if (!ourRealm || space.host.toLowerCase() != androidProxyHost) return null;
    creds = activeRouter.credentialsForProxy('127.0.0.1', null);
  } else {
    if (space.proxyType == null && !ourRealm) return null;
    if (space.port == null && !ourRealm) return null;
    creds = activeRouter.credentialsForProxy(space.host, space.port);
  }
  if (creds == null) return null;
  return HttpAuthResponse(
    username: creds.username,
    password: creds.password,
    action: HttpAuthResponseAction.PROCEED,
  );
}
