import 'dart:convert';

import 'package:conduit_core/features/visualizations/visualization_frame.dart';
import 'package:conduit_core/features/visualizations/visualization_libraries.dart';
import 'package:conduit_core/features/web_embed/page_scripts.dart';
import 'package:conduit_core/features/web_embed/web_embed_document.dart';
import 'package:conduit_core/features/web_embed/web_view_host_rules.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:riverpod/riverpod.dart';

import 'account_scope.dart';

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

  Future<VisualizationPage> page(VisualizationPageQuery request) async {
    final account = AccountScope.capture(_container);
    final rule = await _serverRule();
    // Before the next is read, which would be another account's.
    await _stillFor(account);
    final purifier = await _read(VisualizationLibrary.purifier);
    await _stillFor(account);
    return VisualizationPage(
      html: visualizationHostPage(
        title: request.title,
        bridge: pageToHost,
        deliverName: pageDeliverName,
        serverRule: rule,
      ),
      purifier: purifier,
      frameScripts: '$webEmbedBlockedNetworkScript\n$pageScriptNoncesScript',
      contentRules: jsonEncode(webViewHostRules()),
    );
  }

  Future<VisualizationLibrarySource> library(
    VisualizationLibraryQuery request,
  ) async {
    if (request.library != VisualizationLibrary.chartjs.name) {
      throw RpcError(
        code: ConduitErrorCodes.invalidParams,
        debugMessage: 'no library ${request.library}',
      );
    }
    final account = AccountScope.capture(_container);
    final source = await _read(VisualizationLibrary.chartjs);
    await _stillFor(account);
    return VisualizationLibrarySource(source: source);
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

  /// Refuses what was read once another account than [account] is in charge. Its
  /// own sign-in renewed is no other.
  Future<void> _stillFor(AccountScope account) async {
    if (await account.sameAccountOnceKnown()) return;
    throw const RpcError(
      code: ConduitErrorCodes.sessionExpired,
      debugMessage: 'the account changed while a page was made',
    );
  }
}
