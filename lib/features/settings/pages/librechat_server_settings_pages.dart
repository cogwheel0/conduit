import 'dart:async';

import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit_core/features/librechat/models/librechat_account.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart';
import 'package:conduit_core/features/librechat/providers/librechat_server_routing.dart';
import 'package:conduit_core/features/tailscale/models/tailscale_models.dart';
import 'package:conduit_core/features/tailscale/providers/tailscale_providers.dart'
    show tailscaleControllerProvider;
import 'package:conduit_core/features/tailscale/services/tailscale_route_refused.dart'
    show whenAlwaysRefused;
import 'package:conduit_core/models/server_names.dart' show libreChatServerName;
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/services/native_sheet_bridge.dart';
import '../../../core/utils/native_librechat_server_pages.dart';
import '../settings_controller.dart';
import '../settings_page_module.dart';
import '../settings_pages.dart';
import 'tailscale_routing_options.dart';

/// Row ids of a LibreChat server's page: `librechat-server.<field>:<address>`,
/// the address URI-encoded.
String libreChatServerRowId(String field, String baseUrl) =>
    'librechat-server.$field:${Uri.encodeComponent(baseUrl)}';

/// The page of the LibreChat server [account] is on: its address, and whether
/// inbuilt Tailscale carries it. [routing] is the one shown, while [busy] the
/// one being checked.
@visibleForTesting
NativeSheetDetailConfig buildLibreChatServerPage(
  AppLocalizations l10n, {
  required LibreChatAccount account,
  required ServerTailscaleRouting routing,
  String? serverName,
  bool tailscaleInBuild = true,
  bool busy = false,
  String? notice,
}) {
  final baseUrl = account.server.baseUrl;
  final id = nativeLibreChatServerPageId(baseUrl);
  return NativeSheetDetailConfig(
    id: id,
    title: serverName ?? account.serverTitle ?? account.host,
    announcement: busy ? l10n.connecting : notice,
    sections: [
      if (busy || notice != null)
        NativeSheetSectionConfig(
          items: [
            if (busy)
              NativeSheetItemConfig(
                id: '$id-checking',
                title: l10n.connecting,
                sfSymbol: 'network',
                kind: NativeSheetItemKind.info,
                pending: true,
              )
            else
              NativeSheetItemConfig(
                id: '$id-notice',
                title: notice!,
                sfSymbol: 'exclamationmark.triangle',
                kind: NativeSheetItemKind.info,
              ),
          ],
        ),
      NativeSheetSectionConfig(
        items: [
          NativeSheetItemConfig(
            id: libreChatServerRowId('address', baseUrl),
            title: l10n.authFieldServer,
            subtitle: baseUrl,
            sfSymbol: 'link',
            kind: NativeSheetItemKind.info,
          ),
          NativeSheetItemConfig(
            id: libreChatServerRowId('tailscale-routing', baseUrl),
            title: l10n.tailscaleServerRoutingLabel,
            sfSymbol: 'network',
            kind: NativeSheetItemKind.segment,
            value: routing.storageValue,
            disabled: busy,
            options: tailscaleServerRoutingOptions(
              l10n,
              tailscaleInBuild: tailscaleInBuild,
            ),
          ),
        ],
        footer: tailscaleServerRoutingFooter(
          l10n,
          routing: routing,
          tailscaleInBuild: tailscaleInBuild,
        ),
      ),
    ],
  );
}

/// One visit to a server's page. The first [queuedBefore] row changes were
/// sent before it, though one may still wait its turn.
class _Visit {
  _Visit(this.queuedBefore);
  final int queuedBefore;
}

/// The pages of the LibreChat servers accounts here are on. A routing chosen
/// is checked, and saved once the server has answered that way.
class LibreChatServerSettingsPages extends SettingsPageModule {
  LibreChatServerSettingsPages(this._ref);

  final Ref _ref;

  /// The routing being checked, by server.
  final Map<String, ServerTailscaleRouting> _checking = {};

  /// The visit to each open page: a routing chosen in an earlier one, or
  /// whose page was left, saves nothing.
  final Map<String, _Visit> _visits = {};

  Future<void>? _work;

  @visibleForTesting
  Future<void>? get work => _work;

  SettingsSurface get _surface => _ref.read(settingsSurfaceProvider);

  @override
  bool ownsPage(String detailId) =>
      detailId.startsWith(nativeLibreChatServerPagePrefix);

  static String _baseUrlOf(String encoded) => Uri.decodeComponent(encoded);

  @override
  Future<void> hydrate(String detailId, AppLocalizations l10n) async {
    final baseUrl = _baseUrlOf(
      detailId.substring(nativeLibreChatServerPagePrefix.length),
    );
    _visits.putIfAbsent(
      baseUrl,
      () => _Visit(_ref.read(settingsControllerProvider).controlsQueued),
    );
    await _apply(l10n, baseUrl);
  }

  @override
  void pageLeft(String detailId) {
    if (!ownsPage(detailId)) return;
    final baseUrl = _baseUrlOf(
      detailId.substring(nativeLibreChatServerPagePrefix.length),
    );
    _visits.remove(baseUrl);
    _checking.remove(baseUrl);
  }

  @override
  void settingsClosed() {
    _visits.clear();
    _checking.clear();
  }

  Future<List<LibreChatAccount>> _accounts() async =>
      (await _ref.read(libreChatRegistryProvider.future)).accounts;

  Future<LibreChatAccount?> _accountOn(String baseUrl) async =>
      (await _accounts())
          .where((account) => account.server.baseUrl == baseUrl)
          .firstOrNull;

  Future<void> _apply(
    AppLocalizations l10n,
    String baseUrl, {
    String? notice,
  }) async {
    final visit = _visits[baseUrl];
    final accounts = await _accounts();
    final account = accounts
        .where((account) => account.server.baseUrl == baseUrl)
        .firstOrNull;
    if (visit == null || !identical(_visits[baseUrl], visit)) return;
    if (account == null) {
      // Gone with its last account: its page goes too.
      await _surface.closeDetail(nativeLibreChatServerPageId(baseUrl));
      return;
    }
    final checking = _checking[baseUrl];
    await _surface.applyDetail(
      buildLibreChatServerPage(
        l10n,
        account: account,
        serverName: libreChatServerName(account, accounts: accounts),
        routing: checking ?? account.server.tailscaleRouting,
        tailscaleInBuild: _ref
            .read(tailscaleControllerProvider)
            .status
            .nativeAvailable,
        busy: checking != null,
        notice: notice,
      ),
    );
  }

  @override
  Future<bool> handleChange(
    String id,
    Object? value,
    AppLocalizations l10n,
  ) async {
    const prefix = 'librechat-server.tailscale-routing:';
    if (!id.startsWith(prefix)) return false;
    final baseUrl = _baseUrlOf(id.substring(prefix.length));
    final visit = _visits[baseUrl];
    final handled = _ref.read(settingsControllerProvider).controlHandled;
    if (value is! String ||
        visit == null ||
        (handled != null && handled <= visit.queuedBefore) ||
        _checking.containsKey(baseUrl)) {
      return true;
    }
    final routing = ServerTailscaleRouting.fromStorage(value);
    _checking[baseUrl] = routing;
    // On its own: Settings's other changes do not wait behind a slow server.
    unawaited(_work = _save(l10n, baseUrl, routing, visit));
    return true;
  }

  Future<void> _save(
    AppLocalizations l10n,
    String baseUrl,
    ServerTailscaleRouting routing,
    _Visit visit,
  ) async {
    bool open() => identical(_visits[baseUrl], visit);
    String? notice;
    try {
      await _apply(l10n, baseUrl);
      final account = await _accountOn(baseUrl);
      if (account != null) {
        Future<LibreChatRoutingOutcome> save({bool stopReplies = false}) =>
            saveLibreChatRouting(
              _ref.container,
              accountId: account.id,
              routing: routing,
              stopReplies: stopReplies,
              stillWanted: open,
            );
        var outcome = await save();
        if (outcome == LibreChatRoutingOutcome.replyRunning &&
            open() &&
            await _mayStopReply(l10n)) {
          outcome = await save(stopReplies: true);
        }
        notice = switch (outcome) {
          LibreChatRoutingOutcome.unreachable =>
            l10n.libreChatRoutingNotSavedUnreachable,
          LibreChatRoutingOutcome.notLibreChat =>
            l10n.libreChatRoutingNotSavedNotLibreChat,
          LibreChatRoutingOutcome.saved ||
          LibreChatRoutingOutcome.replyRunning ||
          LibreChatRoutingOutcome.left ||
          LibreChatRoutingOutcome.accountGone => null,
        };
      }
    } catch (error, stackTrace) {
      notice = whenAlwaysRefused(
        error,
        notConnected: l10n.tailscaleAlwaysNotSavedNotConnected,
        notInBuild: l10n.tailscaleAlwaysNotSavedNotInBuild,
        noRoute: l10n.tailscaleAlwaysNotSavedNoRoute,
        notAllowed: l10n.tailscaleNotAllowed,
        listUnread: l10n.savedServersUnread,
      );
      if (notice == null) {
        DebugLogger.error(
          'librechat-routing-save-failed',
          scope: 'settings/librechat',
          error: error,
          stackTrace: stackTrace,
        );
        notice = l10n.errorMessage;
      }
    }
    if (!open()) return;
    _checking.remove(baseUrl);
    await _apply(l10n, baseUrl, notice: notice);
  }

  Future<bool> _mayStopReply(AppLocalizations l10n) async =>
      await _surface.ask(
        title: l10n.accountsReplyInProgressTitle,
        message: l10n.libreChatConnectionChangeStopsReply,
        actions: [
          NativeSheetAlertAction(
            'cancel',
            l10n.cancel,
            style: NativeSheetAlertStyle.cancel,
          ),
          NativeSheetAlertAction(
            'change',
            l10n.accountsAddressChangeAnyway,
            style: NativeSheetAlertStyle.destructive,
          ),
        ],
      ) ==
      'change';
}
