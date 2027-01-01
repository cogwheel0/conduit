import 'dart:async';
import 'dart:convert';

import 'package:conduit_core/features/terminal/controllers/computer_viewer.dart';

import 'package:conduit_core/features/terminal/models/computer_models.dart';
import 'package:conduit_core/features/terminal/services/computer_socket_relay.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';

import '../../../shared/widgets/held_web_view.dart';

/// Starts the viewer page with its configuration once the bundled viewer
/// is ready, with the page's latest visibility rather than the one the start
/// was sent with: a hide that came before the viewer was ready must keep it
/// from connecting. The app runs it as `(script)(json)`;
/// `tool/computer_viewer/surface_bridge.test.js` runs this exact text.
@visibleForTesting
const computerViewerStartScript = r'''(config) => {
  const start = () => window.computer.start(
    {...config, visible: window.conduitComputerVisible ?? config.visible});
  if (window.computer) start();
  else window.addEventListener('computerReady', start, {once: true});
}''';

/// Keeps the page's latest visibility, which a start still waiting for the
/// viewer reads, and hands it to the viewer once it is ready.
@visibleForTesting
const computerViewerVisibilityScript = r'''(visible) => {
  window.conduitComputerVisible = visible;
  window.computer?.visibility(visible);
}''';

/// Commands are scoped to one mounted viewer; no credentials or pixels persist.
class ComputerSurfaceController {
  InAppWebViewController? _web;
  bool _visible = true;
  bool _desktopSite = false;
  ComputerViewport? _viewport;

  Map<String, Object> _resolvedViewport() {
    final size = _viewport;
    if (size != null && !_desktopSite) return size.toJson();
    return computerViewport(
      width: size?.width.toDouble() ?? 1024,
      height: size?.height.toDouble() ?? 768,
      desktopSite: true,
    ).toJson();
  }

  Future<void> _call(String name, Object? value) async {
    final web = _web;
    if (web == null) return;
    await web.evaluateJavascript(
      source: 'window.computer?.$name(${jsonEncode(value)})',
    );
  }

  Future<void> control(bool enabled) => _call('control', enabled);

  /// Sends a `type` command: `paste` with `text`, `shortcut` with `key`,
  /// `navigate` with `url`, or `back`, `forward` and `reload`. Trackpad mode
  /// also accepts `click`, `rightClick`, `doubleClick`, `startDrag`, `endDrag`.
  /// The viewer gates input on control, connection and visibility. Commands
  /// are not queued when no WebView is mounted.
  Future<void> command(Map<String, Object?> command) =>
      _call('command', command);
  Future<void> zoom(bool enabled) => _call('zoom', enabled);

  /// Retains visibility for startup, even before a WebView is mounted.
  /// Hiding closes streaming connections; showing reconnects in Watch.
  Future<void> visibility(bool visible) async {
    _visible = visible;
    final web = _web;
    if (web == null) return;
    await web.evaluateJavascript(
      source: '($computerViewerVisibilityScript)(${jsonEncode(visible)})',
    );
  }

  Future<void> reconnect() => _call('reconnect', null);
  Future<void> audio(bool enabled) => _call('audio', enabled);
  Future<void> trackpad(bool enabled) => _call('trackpad', enabled);
  Future<void> display(String quality, bool desktopSite) {
    _desktopSite = desktopSite;
    return _call('display', {
      'quality': quality,
      'viewport': _resolvedViewport(),
    });
  }
}

class ComputerSurfaceView extends StatefulWidget {
  const ComputerSurfaceView({
    super.key,
    required this.connection,
    required this.controller,
    required this.onState,
    this.holdViewport = false,
  });

  final ComputerConnection connection;
  final ComputerSurfaceController controller;
  final ValueChanged<Map<String, dynamic>> onState;

  /// Keeps the remote browser's viewport while the view is briefly smaller,
  /// as under the keyboard. The page scales down instead of reflowing.
  final bool holdViewport;

  @override
  State<ComputerSurfaceView> createState() => _ComputerSurfaceViewState();
}

class _ComputerSurfaceViewState extends State<ComputerSurfaceView> {
  static const _origin = ComputerSocketRelay.viewerOrigin;
  ComputerSocketRelay? _relay;
  late final Future<String> _document = _load();
  bool _started = false;

  InAppWebViewController? _web;

  Future<String> _load() async {
    final script = await rootBundle.loadString('assets/computer/viewer.js');
    return '''<!doctype html><html><head>
<meta name="viewport" content="width=device-width,initial-scale=1,maximum-scale=3">
<meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; img-src blob: data:; media-src blob:; connect-src ws://127.0.0.1:* data:; base-uri 'none'; form-action 'none'">
<style>
html,body{margin:0;width:100%;height:100%;background:transparent;overflow:auto;overscroll-behavior:none;-webkit-user-select:none;user-select:none;-webkit-touch-callout:none}
#surface{width:100%;height:100%;display:flex;align-items:center;justify-content:center;overflow:auto}
#surface.zoomed{align-items:flex-start;justify-content:flex-start}
#frame{display:block;max-width:100%;max-height:100%;object-fit:contain;flex-shrink:0}
#frame.zoomed{max-width:none;max-height:none;width:200%;align-self:flex-start}
</style></head><body><div id="surface"><canvas id="frame" width="1" height="1"></canvas></div>
<script>
(async () => {${script.replaceAll('</script', '<\\/script')} })();</script></body></html>''';
  }

  @override
  void dispose() {
    unawaited(_relay?.close());
    final web = _web;
    if (identical(widget.controller._web, web)) widget.controller._web = null;
    web?.removeJavaScriptHandler(handlerName: 'computer');
    if (web != null) {
      unawaited(
        web
            .evaluateJavascript(source: 'window.computer?.dispose()')
            .catchError((_) => null),
      );
    }
    super.dispose();
  }

  /// The viewer's steps, for a stream that never shows: names and states
  /// only, never an address, a ticket or what the page shows.
  void _log(String step, [Map<String, Object?>? data]) => DebugLogger.log(
    step,
    scope: 'computer/surface',
    data: {'surface': widget.connection.surface.name, ...?data},
  );

  /// What the viewer page reports of its stream, by the statuses it has:
  /// page states (titles and addresses), pointer and audio reports, and
  /// anything else the page might send, are left out.
  void _logStatus(Map<String, dynamic> message) {
    final status = message['status'];
    if (!const {
      'connecting',
      'live',
      'reconnecting',
      'lost',
      'unavailable',
    }.contains(status)) {
      return;
    }
    _log('viewer-$status', {
      if (message['code'] is int) 'code': message['code'],
      if (message['attempt'] is int) 'attempt': message['attempt'],
    });
  }

  void _sendViewport(Size size) {
    final controller = widget.controller;
    if (!identical(_web, controller._web)) return;
    final next = nextComputerViewport(
      sent: controller._viewport,
      held: widget.holdViewport,
      width: size.width,
      height: size.height,
    );
    if (next == null) return;
    controller._viewport = next;
    unawaited(controller._call('viewport', controller._resolvedViewport()));
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      final size = constraints.biggest;
      if (_started) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && _started) _sendViewport(size);
        });
      }
      return FutureBuilder<String>(
        future: _document,
        builder: (context, snapshot) {
          if (!snapshot.hasData) return const SizedBox.expand();
          return HeldWebViewTurn(
            builder: (_, loading) => InAppWebView(
              onLoadStart: (_, _) => loading(),
              // Remote drags must not reach the chat's sidebar swipe recognizer.
              gestureRecognizers: {
                Factory<OneSequenceGestureRecognizer>(EagerGestureRecognizer.new),
              },
              initialData: InAppWebViewInitialData(
                data: snapshot.requireData,
                baseUrl: WebUri('$_origin/index.html'),
              ),
              initialSettings: InAppWebViewSettings(
                javaScriptEnabled: true,
                // Android incognito clears the process-wide cookie store. The relay
                // keeps authentication outside WebView cookies on every platform.
                incognito: defaultTargetPlatform != TargetPlatform.android,
                cacheEnabled: false,
                domStorageEnabled: false,
                databaseEnabled: false,
                sharedCookiesEnabled: false,
                thirdPartyCookiesEnabled: false,
                allowContentAccess: false,
                allowFileAccess: false,
                allowFileAccessFromFileURLs: false,
                allowUniversalAccessFromFileURLs: false,
                useShouldOverrideUrlLoading: true,
                supportMultipleWindows: false,
                javaScriptCanOpenWindowsAutomatically: false,
                disableContextMenu: true,
                allowsLinkPreview: false,
                isInspectable: false,
                transparentBackground: true,
                contentBlockers: shutContentBlockers(),
                allowsInlineMediaPlayback: true,
                mediaPlaybackRequiresUserGesture: false,
                javaScriptHandlersForMainFrameOnly: true,
                javaScriptHandlersOriginAllowList: {_origin},
              ),
              onWebViewCreated: (web) {
                _web = web;
                widget.controller._web = web;
                web.addJavaScriptHandler(
                  handlerName: 'computer',
                  callback: (JavaScriptHandlerFunctionData data) {
                    if (!mounted ||
                        !identical(web, widget.controller._web) ||
                        !data.isMainFrame ||
                        data.origin.toString() != _origin ||
                        data.args.length != 1 ||
                        data.args.first is! Map) {
                      return null;
                    }
                    final message = Map<String, dynamic>.from(
                      data.args.first as Map,
                    );
                    _logStatus(message);
                    if (message['status'] == 'lost') {
                      final code = message['code'];
                      final attempt = message['attempt'];
                      if (code is! int || attempt is! int) return null;
                      return {
                        'delayMs': computerRetryDelay(
                          code,
                          attempt,
                        )?.inMilliseconds,
                      };
                    }
                    widget.onState(message);
                    return null;
                  },
                );
              },
              // The view is the one [onWebViewCreated] gave: on iOS each
              // callback is handed its own wrapper of it, so the one given
              // here never matches the controller's by identity.
              onLoadStop: (_, _) async {
                _log('viewer-loaded', {'started': _started, 'mounted': mounted});
                final web = _web;
                if (_started || !mounted || web == null) return;
                _started = true;
                try {
                  final relay = await ComputerSocketRelay.start(
                    widget.connection,
                  );
                  if (!mounted ||
                      !context.mounted ||
                      !identical(web, widget.controller._web)) {
                    _log('relay-unused', {
                      'mounted': mounted,
                      'current': identical(web, widget.controller._web),
                    });
                    await relay.close();
                    return;
                  }
                  _log('relay-started');
                  _relay = relay;
                  final size = context.size;
                  final config = widget.connection.toViewerConfig()
                    ..['url'] = relay.streamUri.toString()
                    ..['visible'] = widget.controller._visible
                    ..['connectTimeoutMs'] =
                        ComputerViewer.connectTimeout.inMilliseconds;
                  if (size != null) {
                    widget.controller._viewport =
                        nextComputerViewport(
                          sent: widget.controller._viewport,
                          held: widget.holdViewport,
                          width: size.width,
                          height: size.height,
                        ) ??
                        widget.controller._viewport;
                  }
                  config['viewport'] = widget.controller._resolvedViewport();
                  await web.evaluateJavascript(
                    source: '($computerViewerStartScript)(${jsonEncode(config)})',
                  );
                  _log('viewer-start-sent', {'visible': config['visible']});
                } catch (error) {
                  _log('viewer-start-failed', {
                    'errorType': error.runtimeType.toString(),
                  });
                  if (mounted) widget.onState({'status': 'unavailable'});
                }
              },
              shouldOverrideUrlLoading: (_, action) async =>
                  !_started &&
                      action.request.url?.toString() == '$_origin/index.html'
                  ? NavigationActionPolicy.ALLOW
                  : NavigationActionPolicy.CANCEL,
              onCreateWindow: (_, _) async => false,
              onPermissionRequest: (_, _) async =>
                  PermissionResponse(action: PermissionResponseAction.DENY),
            ),
          );
        },
      );
    },
  );
}
