import 'dart:async';
import 'dart:convert';

import 'package:conduit_core/features/artifacts/artifact_opener.dart';
import 'package:conduit_core/features/artifacts/artifact_page.dart';
import 'package:conduit_core/features/artifacts/artifact_saving.dart';
import 'package:conduit_core/features/artifacts/made_artifact.dart';
import 'package:conduit_core/features/mcp_apps/mcp_app_host.dart';
import 'package:conduit_core/features/mcp_apps/mcp_app_host_page.dart';
import 'package:conduit_core/features/mcp_apps/openwebui_mcp_app.dart';
import 'package:conduit_core/features/web_embed/web_embed_server_rule.dart';
import 'package:conduit_core/features/web_embed/web_embed_document.dart';
import 'package:conduit_core/features/web_embed/web_view_host_rules.dart';
import 'package:conduit_core/features/tailscale/providers/tailscale_providers.dart'
    show tailscaleRouterProvider;
import 'package:conduit_core/features/tailscale/services/tailscale_page_script.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart'
    show workerManagerProvider;
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:riverpod/riverpod.dart';
import 'package:uuid/uuid.dart';

import 'event_bus.dart';
import 'html_file_pages.dart';
import 'open_artifact_page.dart';
import 'ui_requests_service.dart';
import 'visualization_pages.dart';

/// MCP Apps in Open WebUI chats, hosted here with the core's [McpAppHost],
/// as the mobile app hosts them (`McpAppEmbed`); the window only draws the
/// page in a sealed web view and passes its messages along.
///
/// `mcpApps.open` reads the app's page through the server's app RPC, which
/// accepts only the binding it signed for the server and tool, and starts a
/// host for it. The page's messages come in with `mcpApps.message`; the
/// host's go out as `mcpApps.event`, scoped to the chat, with the page's
/// height and its start. Every tool the app calls, and every page it asks
/// to open, is put to the user first (`ui.request`); an app that has not
/// started within [startTimeout] is closed. An app the server sends no
/// security policy for is refused, as on mobile.
///
/// The HTML and web pages beside them have no host: `embeds.document` gives
/// the page each is shown as, by the core's rule ([webEmbedPage]), and
/// `embeds.htmlFile` that of a file ([htmlFileDocument]).
final class McpAppsService {
  McpAppsService(
    this._container,
    this._events, {
    UiRequestsService? uiRequests,
    this.ruleWait = const Duration(minutes: 1),
    this.startTimeout = const Duration(seconds: 30),
    this.embedNetwork = WebEmbedNetwork.blocked,
    this.embedReady,
  }) : _uiRequests = uiRequests {
    // Another account's apps are not this one's to run: a new client, or
    // a new sign-in on the same one.
    _session = _container.listen<ApiService?>(apiServiceProvider, (
      previous,
      next,
    ) {
      // An open artifact stays: the client changes with the server's address
      // too, and [ArtifactSaving] goes by the account.
      if (!identical(previous, next)) _closeApps();
    });
    _epoch = _container.listen<Object>(openWebUiAuthSessionEpochProvider, (
      previous,
      next,
    ) {
      if (!identical(previous, next)) closeAll();
    });
  }

  final ProviderContainer _container;
  final EventBus _events;
  final UiRequestsService? _uiRequests;

  /// How long an app has to finish its handshake.
  final Duration startTimeout;

  /// How long a page waits for the rule in one request.
  final Duration ruleWait;

  /// Whether an embed's page may reach the network
  /// ([ProtocolHostPorts.embedNetwork]).
  final WebEmbedNetwork embedNetwork;

  /// [ProtocolHostPorts.embedReady].
  final Future<bool> Function([Uri? page])? embedReady;

  late final ProviderSubscription<ApiService?> _session;
  late final ProviderSubscription<Object> _epoch;
  final Map<String, _Running> _running = <String, _Running>{};

  final Map<String, ({String window, OpenArtifactPage page})> _artifacts = {};

  /// `embeds.visualization*`.
  late final visualizations = VisualizationPages(_container, _serverRule);

  static const Uuid _uuid = Uuid();

  /// How many pages one window has open: its next takes the place of its
  /// oldest, and of no other window's.
  static const int _maxArtifacts = 20;

  /// The most an app's page may ask to be, in points.
  static const double maxHeight = 1600;

  /// `mcpApps.open`.
  Future<McpAppSession> open(McpAppOpen request) async {
    // The account the app runs for, before any await.
    final session = _container.read(openWebUiAuthSessionEpochProvider);
    final api = _container.read(apiServiceProvider);
    bool current() =>
        identical(api, _container.read(apiServiceProvider)) &&
        identical(session, _container.read(openWebUiAuthSessionEpochProvider));
    if (api == null) {
      throw const RpcError(
        code: ConduitErrorCodes.unauthenticated,
        debugMessage: 'MCP Apps need an Open WebUI account',
      );
    }
    final app = OpenWebUiMcpApp(
      serverId: request.app.serverId,
      toolName: request.app.toolName,
      binding: request.app.binding,
      arguments: _object(request.app.arguments),
      result: _object(request.app.result),
    );
    final OpenWebUiMcpAppResource resource;
    try {
      resource = OpenWebUiMcpAppResource.fromJson(
        await api.runMcpAppRequest(app, method: 'ui/resource'),
      );
    } on McpAppRpcException catch (error) {
      // The server's own reason ("Invalid app binding. Run the tool
      // again."), for the card to show.
      throw RpcError(
        code: ConduitErrorCodes.serverError,
        args: <String, String>{'detail': error.message},
        debugMessage: error.message,
      );
    }
    // Read under one account, it is never started under the next: that
    // account's apps were closed when it changed.
    if (!current()) {
      throw const RpcError(
        code: ConduitErrorCodes.sessionExpired,
        debugMessage: 'the account changed while the app was read',
      );
    }
    final appId = _uuid.v4();
    final running = _Running(
      chatId: request.chatId,
      theme: request.theme,
      locale: request.locale,
      width: request.width,
    );
    running.host = McpAppHost(
      app: app,
      resource: resource,
      runRequest: (method, params) =>
          api.runMcpAppRequest(app, method: method, params: params),
      confirmToolCall: (name, arguments) async =>
          await _uiRequests?.askMcpAppToolCall(
            serverName: app.serverId,
            toolName: name,
            argumentsJson: const JsonEncoder.withIndent(
              '  ',
            ).convert(arguments),
            chatId: request.chatId,
            until: running.stopped.future,
          ) ??
          false,
      openLink: (url) async {
        final asked =
            await _uiRequests?.askMcpAppOpenLink(
              url: url.toString(),
              chatId: request.chatId,
              until: running.stopped.future,
            ) ??
            false;
        // Allowed after the app closed or the account changed: nothing
        // opens.
        final allowed =
            asked && identical(_running[appId], running) && current();
        if (allowed) {
          _events.emit(
            ConduitEventSpecs.openUrl,
            OpenUrl(url: url.toString()),
          );
        }
        return allowed;
      },
      send: (message) =>
          _emit(appId, McpAppEventKind.deliver, message: message),
      hostContext: () => <String, dynamic>{
        'theme': running.theme,
        'platform': 'desktop',
        'displayMode': 'inline',
        'availableDisplayModes': const <String>['inline'],
        'locale': running.locale,
        'deviceCapabilities': const <String, bool>{
          'touch': false,
          'hover': true,
        },
        'containerDimensions': <String, double>{
          if (running.width > 0) 'width': running.width,
          'maxHeight': maxHeight,
        },
      },
      onSizeChanged: (height) => _emit(
        appId,
        McpAppEventKind.resize,
        height: height.clamp(0, maxHeight).toDouble(),
      ),
      onInitialized: () {
        running.startTimer?.cancel();
        _emit(appId, McpAppEventKind.started);
      },
      hostName: 'Conduit',
    );
    _running[appId] = running;
    running.startTimer = Timer(startTimeout, () {
      final host = running.host;
      if (host == null || host.initialized) return;
      _emit(appId, McpAppEventKind.closed);
      _stop(appId);
    });
    return McpAppSession(
      appId: appId,
      document: hostPage(app, resource, dark: request.theme == 'dark'),
      connectDomains: resource.declaredDomains('connectDomains'),
      resourceDomains: resource.declaredDomains('resourceDomains'),
      frameDomains: resource.declaredDomains('frameDomains'),
    );
  }

  /// The page the window loads. It posts the app's messages to the web view's
  /// message handler `conduitHost`, from its main frame, and takes the host's
  /// with `conduitDeliver`: the names the window uses too
  /// (`test/fixtures/mcp_apps/desktop_page.json` in the core).
  static String hostPage(
    OpenWebUiMcpApp app,
    OpenWebUiMcpAppResource resource, {
    required bool dark,
  }) => mcpAppHostPage(
    resource,
    title: app.toolName,
    bridge: pageToHost,
    deliverName: pageDeliverName,
    dark: dark,
  );

  /// `mcpApps.message`: one message the page posted.
  Future<OkResult> message(McpAppMessage request) async {
    final host = _running[request.appId]?.host;
    if (host == null) return const OkResult(ok: false);
    try {
      await host.receive(request.payload);
    } on Object catch (error, stackTrace) {
      DebugLogger.error(
        'mcp-app-message-failed',
        scope: 'daemon/mcp-apps',
        error: error,
        stackTrace: stackTrace,
      );
    }
    return const OkResult(ok: true);
  }

  /// `mcpApps.context`: the window's appearance or the page's width.
  OkResult context(McpAppContext request) {
    final running = _running[request.appId];
    final host = running?.host;
    if (running == null || host == null) return const OkResult(ok: false);
    final changes = <String, dynamic>{};
    if (request.theme case final theme? when theme != running.theme) {
      running.theme = theme;
      changes['theme'] = theme;
    }
    if (request.width case final width? when width != running.width) {
      running.width = width;
      changes['containerDimensions'] = <String, double>{
        'width': width,
        'maxHeight': maxHeight,
      };
    }
    host.hostContextChanged(changes);
    return const OkResult(ok: true);
  }

  /// `embeds.document`: the page an HTML or web page embed is shown as, once
  /// it may load ([embedReady]).
  Future<EmbedDocument> embedDocument(EmbedDocumentQuery request) async {
    final embed = request.embed;
    final source = embed.source ?? '';
    final remotePage = isRemoteWebEmbedSource(source);
    final page = switch (embed.kind) {
      EmbedKind.html when source.trim().isNotEmpty && !remotePage => source,
      EmbedKind.url when remotePage => source,
      _ => null,
    };
    final html = page == null
        ? null
        : webEmbedPage(
            page,
            argsText: remotePage ? '' : embed.argsText,
            serverRule: remotePage || !request.underServerRule
                ? ''
                : await _serverRule(),
            network: embedNetwork,
            fillAvailableHeight: true,
            toHost: request.reportsHeight ? pageToHost : null,
            asksToSend: request.asksToSend
                ? "(text) => ($pageToHost)(JSON.stringify({type: 'sendMessage', text}))"
                : null,
          );
    if (html == null) {
      throw RpcError(
        code: ConduitErrorCodes.invalidParams,
        debugMessage: 'a ${embed.kind.name} embed with no page to show',
      );
    }
    final remote = remotePage ? resolveRemoteWebEmbedUri(source) : null;
    if (!(await embedReady?.call(remote) ?? true)) {
      throw const RpcError(
        code: ConduitErrorCodes.connectionFailed,
        debugMessage: 'the web views have no Tailscale rule for this embed',
      );
    }
    final blocked = embedNetwork == WebEmbedNetwork.blocked;
    return EmbedDocument(
      html: html,
      baseUrl: webEmbedBaseUrl(source),
      frameScripts: webEmbedFrameScripts(
        source,
        network: embedNetwork,
        reportsHeight: request.reportsHeight,
      ),
      contentRules: blocked && !remotePage
          ? jsonEncode(webViewHostRules())
          : null,
      pageScript: [
        // A tapped link asks for a window: only the browser knows of the touch.
        webEmbedLinksScript(
          held: blocked && !remotePage,
          android: false,
          tellsParts: request.reportsHeight,
        ),
        tailscalePageScript(
          _container.read(tailscaleRouterProvider),
          page: remote,
        ),
      ].where((script) => script.isNotEmpty).join('\n;'),
    );
  }

  /// The rule the server's admin set for embedded pages. No page is made while it
  /// isn't known: whoever asks for one waits, for [ruleWait] at most, and is the
  /// page that waits ([webEmbedServerRuleWaitProvider]). A window whose page still
  /// waits then asks again. What another server says meanwhile is no rule for it.
  Future<String> _serverRule() async {
    if (_container.read(webEmbedServerRuleProvider) case final rule?) {
      return rule;
    }
    String? server() =>
        settledServerAnswer(_container.read(activeServerProvider))?.id;
    var asked = server();
    final said = Completer<String?>();
    final heard = _container.listen<String?>(webEmbedServerRuleProvider, (
      _,
      rule,
    ) {
      final now = server();
      asked ??= now;
      if (rule == null || said.isCompleted) return;
      said.complete(now == asked ? rule : null);
    });
    final limit = Timer(ruleWait, () {
      if (!said.isCompleted) said.complete(null);
    });
    final release = _container.read(webEmbedServerRuleWaitProvider).begin();
    try {
      if (await said.future case final rule?) return rule;
    } finally {
      release();
      limit.cancel();
      heard.close();
    }
    throw const RpcError(
      code: ConduitErrorCodes.connectionFailed,
      debugMessage: "the server's rule for this page isn't known",
      retryable: true,
    );
  }

  /// `embeds.htmlFile`.
  Future<HtmlFileDocument> htmlFile(HtmlFileQuery request) async =>
      htmlFileDocument(
        request,
        _container.read(workerManagerProvider),
        serverRule: _serverRule,
      );

  /// `embeds.artifact`: the page of an artifact the server keeps, opened for
  /// the account in use. It is [window]'s alone, and goes with it
  /// ([forgetWindow]).
  Future<ArtifactDocument> openArtifact(
    ArtifactDocumentQuery request, {
    required String window,
  }) async {
    final api = _container.read(apiServiceProvider);
    final session = _container.read(openWebUiAuthSessionEpochProvider);
    try {
      final page = await _container.read(openArtifactProvider)(
        MadeArtifact(id: request.artifact.id, title: request.artifact.title),
        dark: request.theme == 'dark',
        language: request.locale,
        bridge: request.saves
            ? const ArtifactBridge(
                toHost: pageToHost,
                deliverName: pageDeliverName,
              )
            : null,
      );
      final ready = embedReady ?? ([_]) async => true;
      if (!await ready(Uri.parse(page.hosts.single))) {
        throw const ArtifactRefusedException(ArtifactRefusal.offline);
      }
      // One that may load from any site may also ask for a host the rule is for.
      // Not asked alone: where no rule can be set, that is no reason to refuse.
      if (page.anySite && !await ready()) {
        throw const ArtifactRefusedException(ArtifactRefusal.failed);
      }
      if (!identical(api, _container.read(apiServiceProvider)) ||
          !identical(
            session,
            _container.read(openWebUiAuthSessionEpochProvider),
          )) {
        throw const ArtifactRefusedException(ArtifactRefusal.signedOut);
      }
      final pageId = _uuid.v4();
      // A page the window took away without a word stays here.
      final own = [
        for (final MapEntry(:key, :value) in _artifacts.entries)
          if (value.window == window) key,
      ];
      if (own.length >= _maxArtifacts) _closeArtifact(own.first);
      _artifacts[pageId] = (
        window: window,
        page: OpenArtifactPage(
          page,
          request.saves ? _container.read(artifactSavingProvider) : null,
        ),
      );
      return ArtifactDocument(
        html: page.document,
        baseUrl: page.baseUrl,
        hosts: page.hosts,
        anySite: page.anySite,
        // A page held to its own files is without WebRTC anyway.
        frameScripts: [
          if (page.anySite)
            tailscalePageScript(
              _container.read(tailscaleRouterProvider),
              page: Uri.parse(page.hosts.single),
            ),
          page.frameScripts,
        ].join('\n'),
        contentRules: page.contentRules,
        loadsOtherSites: page.loadsOtherSites,
        webAddress: '${page.webAddress}',
        pageId: pageId,
      );
    } on ArtifactRefusedException catch (refused) {
      throw RpcError(
        code: switch (refused.reason) {
          ArtifactRefusal.offline => ConduitErrorCodes.offline,
          ArtifactRefusal.signedOut => ConduitErrorCodes.unauthenticated,
          ArtifactRefusal.gone => ConduitErrorCodes.notFound,
          _ => ConduitErrorCodes.serverError,
        },
        args: <String, String>{
          'reason': refused.reason.name,
          if (api != null && isArtifactId(request.artifact.id))
            'webAddress':
                '${artifactWebAddress(Uri.parse(api.serverConfig.url), request.artifact.id)}',
        },
        debugMessage: 'the artifact was not opened',
      );
    }
  }

  /// `embeds.artifactMessage`: a message of an open artifact page, the user's
  /// answer to its question, or its end.
  Future<ArtifactPageAnswer> artifactMessage(
    ArtifactPageMessage request, {
    required String window,
  }) async {
    final open = _artifacts[request.pageId];
    final page = open?.window == window ? open!.page : null;
    if (request.closed) {
      if (page != null) _closeArtifact(request.pageId);
      return const ArtifactPageAnswer();
    }
    if (page == null) return const ArtifactPageAnswer(closed: true);
    if (request.allow case final allow?) return page.answered(allow);
    if (request.link case final link?) return page.link(link);
    return page.message(request.payload ?? '');
  }

  /// `mcpApps.close`: the app hears it is going, then its host stops.
  OkResult close(McpAppRef request) {
    final known = _running.containsKey(request.appId);
    _stop(request.appId);
    return OkResult(ok: known);
  }

  /// Stops every app: the account changed, or the daemon is going.
  void closeAll() {
    _closeApps();
    _closeArtifacts();
  }

  void _closeApps() {
    for (final appId in _running.keys.toList()) {
      _emit(appId, McpAppEventKind.closed);
      _stop(appId);
    }
  }

  /// The window is gone: what its pages still wanted to save is not sent.
  void forgetWindow(String window) => [
    for (final MapEntry(:key, :value) in _artifacts.entries)
      if (value.window == window) key,
  ].forEach(_closeArtifact);

  void _closeArtifact(String pageId) => _artifacts.remove(pageId)?.page.close();

  void _closeArtifacts() => _artifacts.keys.toList().forEach(_closeArtifact);

  void dispose() {
    _session.close();
    _epoch.close();
    for (final appId in _running.keys.toList()) {
      _stop(appId);
    }
    _closeArtifacts();
  }

  void _stop(String appId) {
    final running = _running[appId];
    if (running == null) return;
    running.startTimer?.cancel();
    // A question it asked (Open Link?) goes with it.
    if (!running.stopped.isCompleted) running.stopped.complete();
    // Torn down while still listed, so its teardown notice finds its chat.
    running.host?.teardown();
    _running.remove(appId);
  }

  void _emit(
    String appId,
    McpAppEventKind kind, {
    String? message,
    double? height,
  }) {
    final chatId = _running[appId]?.chatId;
    if (chatId == null) return;
    _events.emit(
      ConduitEventSpecs.mcpAppsEvent,
      McpAppEvent(appId: appId, kind: kind, message: message, height: height),
      scope: chatId,
    );
  }

  static Map<String, dynamic> _object(String json) {
    try {
      final decoded = jsonDecode(json);
      if (decoded is Map) {
        return <String, dynamic>{
          for (final entry in decoded.entries)
            entry.key.toString(): entry.value,
        };
      }
    } on FormatException {
      // An unreadable record carries nothing.
    }
    return const <String, dynamic>{};
  }
}

final class _Running {
  _Running({
    required this.chatId,
    required this.theme,
    required this.locale,
    required this.width,
  });

  final String chatId;
  String theme;
  final String locale;
  double width;
  McpAppHost? host;
  Timer? startTimer;

  /// Completes when the app is stopped.
  final Completer<void> stopped = Completer<void>();
}
