import 'dart:convert';

import 'package:conduit_core/features/visualizations/visualization_frame.dart';
import 'package:conduit_core/features/visualizations/visualization_libraries.dart';
import 'package:conduit_core/features/web_embed/page_scripts.dart';
import 'package:conduit_core/features/web_embed/web_embed_document.dart';
import 'package:conduit_core/features/web_embed/web_view_host_rules.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:riverpod/riverpod.dart';

/// How a page reaches the web view that shows it, and takes its messages.
const String pageToHost =
    '(m) => window.webkit.messageHandlers.conduitHost.postMessage(m)';
const String pageDeliverName = 'conduitDeliver';

/// `embeds.visualization` and `embeds.visualizationLibrary`: what a window draws
/// an answer's visualization in. The core keeps the scripts for the account in
/// use ([visualizationLibrariesProvider]); nothing else is kept.
final class VisualizationPages {
  const VisualizationPages(this._container, this._serverRule);

  final ProviderContainer _container;

  /// The rule of the server's admin that the page is under, once it is known.
  final Future<String> Function() _serverRule;

  Future<VisualizationPage> page(VisualizationPageQuery request) =>
      _forOneAccount(
        () async => VisualizationPage(
          html: visualizationHostPage(
            title: request.title,
            bridge: pageToHost,
            deliverName: pageDeliverName,
            serverRule: await _serverRule(),
          ),
          purifier: await _read(VisualizationLibrary.purifier),
          frameScripts:
              '$webEmbedBlockedNetworkScript\n$pageScriptNoncesScript',
          contentRules: jsonEncode(webViewHostRules()),
        ),
      );

  Future<VisualizationLibrarySource> library(
    VisualizationLibraryQuery request,
  ) async {
    if (request.library != VisualizationLibrary.chartjs.name) {
      throw RpcError(
        code: ConduitErrorCodes.invalidParams,
        debugMessage: 'no library ${request.library}',
      );
    }
    return VisualizationLibrarySource(
      source: await _forOneAccount(() => _read(VisualizationLibrary.chartjs)),
    );
  }

  Future<String> _read(VisualizationLibrary library) async {
    try {
      return await _container
          .read(visualizationLibrariesProvider)
          .load(library);
    } on VisualizationLibraryUnavailable catch (error) {
      DebugLogger.warning(
        'libraries-unavailable',
        scope: 'daemon/visualizations',
        data: <String, Object?>{'library': error.library.name},
      );
      throw const RpcError(
        code: ConduitErrorCodes.serverError,
        retryable: true,
        args: <String, String>{'reason': 'librariesUnavailable'},
        debugMessage: 'the server gave no library for a visualization',
      );
    }
  }

  /// What [read] gives, refused once another account is in charge.
  Future<T> _forOneAccount<T>(Future<T> Function() read) async {
    final api = _container.read(apiServiceProvider);
    final session = _container.read(openWebUiAuthSessionEpochProvider);
    final result = await read();
    if (!identical(api, _container.read(apiServiceProvider)) ||
        !identical(
          session,
          _container.read(openWebUiAuthSessionEpochProvider),
        )) {
      throw const RpcError(
        code: ConduitErrorCodes.sessionExpired,
        debugMessage: 'the account changed while a page was made',
      );
    }
    return result;
  }
}
