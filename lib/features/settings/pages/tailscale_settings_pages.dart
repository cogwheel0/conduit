import 'dart:async';

import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit_core/features/tailscale/models/tailscale_models.dart';
import 'package:conduit_core/features/tailscale/providers/tailscale_providers.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter/services.dart' show Clipboard, ClipboardData;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/services/native_sheet_bridge.dart';
import '../settings_controller.dart';
import '../settings_page_module.dart';
import '../settings_pages.dart';

const tailscaleEnabledRowId = 'tailscale.enabled';
const tailscaleRefreshRowId = 'tailscale.refresh';
const tailscaleSignInRowId = 'tailscale.sign-in';
const tailscaleCopyAuthUrlRowId = 'tailscale.copy-auth-url';
const tailscaleHostnameRowId = 'tailscale.hostname';
const tailscaleControlUrlRowId = 'tailscale.control-url';
const tailscaleAuthKeyRowId = 'tailscale.auth-key';
const tailscaleSaveRowId = 'tailscale.save';
const tailscaleClearAuthKeyRowId = 'tailscale.clear-auth-key';
const tailscaleSignOutRowId = 'tailscale.sign-out';
const tailscalePeerRowPrefix = 'tailscale.peer:';

String _statusLabel(AppLocalizations l10n, TailscaleConnectionState state) =>
    switch (state) {
      TailscaleConnectionState.connected => l10n.tailscaleStatusConnected,
      TailscaleConnectionState.starting ||
      TailscaleConnectionState.connecting ||
      TailscaleConnectionState.stopping => l10n.tailscaleStatusConnecting,
      TailscaleConnectionState.needsLogin => l10n.tailscaleStatusNeedsLogin,
      TailscaleConnectionState.error => l10n.tailscaleStatusError,
      TailscaleConnectionState.unavailable => l10n.tailscaleStatusUnavailable,
      TailscaleConnectionState.disabled => l10n.tailscaleStatusDisabled,
    };

/// Reusable per-server Tailscale routing options (`Automatic` / `Always` /
/// `Direct only`) for native Settings sheets (Open WebUI, Direct, Hermes).
List<NativeSheetOptionConfig> tailscaleServerRoutingOptions(
  AppLocalizations l10n,
) => [
  NativeSheetOptionConfig(
    id: ServerTailscaleRouting.auto.storageValue,
    label: l10n.tailscaleServerRoutingAuto,
  ),
  NativeSheetOptionConfig(
    id: ServerTailscaleRouting.always.storageValue,
    label: l10n.tailscaleServerRoutingAlways,
  ),
  NativeSheetOptionConfig(
    id: ServerTailscaleRouting.never.storageValue,
    label: l10n.tailscaleServerRoutingNever,
  ),
];

/// Builds the native Settings sheet page for inbuilt Tailscale.
@visibleForTesting
NativeSheetDetailConfig buildTailscaleSettingsPage(
  AppLocalizations l10n,
  TailscaleSnapshot snapshot, {
  required String hostnameDraft,
  required String controlUrlDraft,
  required String authKeyDraft,
  bool saving = false,
  String? authUrlNotice,
  String? saveNotice,
  String? peerNotice,
}) {
  final config = snapshot.config;
  final status = snapshot.status;
  final busy =
      status.state == TailscaleConnectionState.starting ||
      status.state == TailscaleConnectionState.connecting ||
      status.state == TailscaleConnectionState.stopping;
  final hasAuthUrl = status.authUrl != null && status.authUrl!.isNotEmpty;
  final showSignOut =
      config.enabled ||
      status.isConnected ||
      config.hasAuthKey ||
      config.hasSavedNode;

  final statusFooterParts = <String>[
    status.nativeAvailable
        ? l10n.tailscaleEnableDescription
        : l10n.tailscaleUnavailableDescription,
    if (status.nativeAvailable) l10n.tailscaleRoutingDescription,
    if (status.errorMessage != null && status.errorMessage!.isNotEmpty)
      status.errorMessage!,
  ];

  final nodeFooterParts = <String>[
    l10n.tailscaleControlUrlHelper,
    if (config.hasAuthKey) l10n.tailscaleAuthKeySaved,
    if (saveNotice != null && saveNotice.isNotEmpty) saveNotice,
    if (!showSignOut && !status.isConnected) l10n.tailscalePrivacyNote,
  ];

  return NativeSheetDetailConfig(
    id: NativeSheetRoutes.tailscale,
    title: l10n.tailscaleTitle,
    sections: [
      NativeSheetSectionConfig(
        footer: statusFooterParts.join('\n\n'),
        items: [
          NativeSheetItemConfig(
            id: tailscaleEnabledRowId,
            title: l10n.tailscaleEnableLabel,
            subtitle: _statusLabel(l10n, status.state),
            sfSymbol: 'network',
            kind: NativeSheetItemKind.toggle,
            value: config.enabled,
            disabled: !status.nativeAvailable,
            pending: busy,
          ),
          if (status.tailnetName != null && status.tailnetName!.isNotEmpty)
            NativeSheetItemConfig(
              id: 'tailscale.info.tailnet',
              title: l10n.tailscaleTailnetLabel,
              subtitle: status.tailnetName,
              sfSymbol: 'globe',
              kind: NativeSheetItemKind.info,
            ),
          if (status.selfIp != null && status.selfIp!.isNotEmpty)
            NativeSheetItemConfig(
              id: 'tailscale.info.ip',
              title: l10n.tailscaleIpLabel,
              subtitle: status.selfIp,
              sfSymbol: 'number',
              kind: NativeSheetItemKind.info,
            ),
          if (status.selfDnsName != null && status.selfDnsName!.isNotEmpty)
            NativeSheetItemConfig(
              id: 'tailscale.info.dns',
              title: l10n.tailscaleHostnameLabel,
              subtitle: status.selfDnsName,
              sfSymbol: 'display',
              kind: NativeSheetItemKind.info,
            ),
          if (status.isConnected ||
              status.state == TailscaleConnectionState.needsLogin ||
              status.state == TailscaleConnectionState.error)
            NativeSheetItemConfig(
              id: tailscaleRefreshRowId,
              title: l10n.retry,
              sfSymbol: 'arrow.clockwise',
              showsDisclosure: false,
            ),
        ],
      ),
      if (hasAuthUrl)
        NativeSheetSectionConfig(
          title: l10n.tailscaleStatusNeedsLogin,
          footer: authUrlNotice,
          items: [
            NativeSheetItemConfig(
              id: tailscaleSignInRowId,
              title: l10n.tailscaleSignInButton,
              sfSymbol: 'globe',
              accent: true,
              url: status.authUrl,
              showsDisclosure: false,
            ),
            NativeSheetItemConfig(
              id: tailscaleCopyAuthUrlRowId,
              title: l10n.tailscaleCopySignInUrl,
              sfSymbol: 'doc.on.doc',
              showsDisclosure: false,
            ),
          ],
        ),
      NativeSheetSectionConfig(
        title: l10n.tailscaleAuthSectionTitle,
        footer: nodeFooterParts.join('\n\n'),
        items: [
          NativeSheetItemConfig(
            id: tailscaleHostnameRowId,
            title: l10n.tailscaleHostnameLabel,
            sfSymbol: 'iphone',
            kind: NativeSheetItemKind.textField,
            value: hostnameDraft,
            placeholder: l10n.tailscaleHostnameHint,
            disabled: saving,
          ),
          NativeSheetItemConfig(
            id: tailscaleControlUrlRowId,
            title: l10n.tailscaleControlUrlLabel,
            sfSymbol: 'link',
            kind: NativeSheetItemKind.textField,
            value: controlUrlDraft,
            placeholder: l10n.tailscaleControlUrlHint,
            keyboard: NativeSheetKeyboard.url,
            disabled: saving,
          ),
          NativeSheetItemConfig(
            id: tailscaleAuthKeyRowId,
            title: l10n.tailscaleAuthKeyLabel,
            sfSymbol: 'key',
            kind: NativeSheetItemKind.secureTextField,
            value: authKeyDraft,
            placeholder: config.hasAuthKey
                ? '••••••••••••'
                : l10n.tailscaleAuthKeyHint,
            disabled: saving,
          ),
          NativeSheetItemConfig(
            id: tailscaleSaveRowId,
            title: l10n.tailscaleSaveSettings,
            sfSymbol: 'checkmark.circle',
            accent: true,
            showsDisclosure: false,
            disabled: saving,
            pending: saving,
          ),
          if (config.hasAuthKey)
            NativeSheetItemConfig(
              id: tailscaleClearAuthKeyRowId,
              title: l10n.tailscaleClearAuthKey,
              sfSymbol: 'trash',
              destructive: true,
              showsDisclosure: false,
              disabled: saving,
            ),
        ],
      ),
      if (status.isConnected)
        NativeSheetSectionConfig(
          title: l10n.tailscaleDevicesSectionTitle,
          footer: [
            if (peerNotice != null && peerNotice.isNotEmpty) peerNotice,
            if (!showSignOut) l10n.tailscalePrivacyNote,
          ].where((s) => s.isNotEmpty).join('\n\n').nilIfEmpty,
          items: status.peers.isEmpty
              ? [
                  NativeSheetItemConfig(
                    id: 'tailscale.peers.empty',
                    title: l10n.tailscaleDevicesEmpty,
                    sfSymbol: 'display',
                    kind: NativeSheetItemKind.info,
                  ),
                ]
              : [
                  for (final peer in status.peers)
                    NativeSheetItemConfig(
                      id: '$tailscalePeerRowPrefix${Uri.encodeComponent(peer.id)}',
                      title: peer.displayName,
                      subtitle: [
                        if (peer.dnsName.isNotEmpty) peer.dnsName,
                        if (peer.primaryIp != null) peer.primaryIp!,
                        peer.online
                            ? l10n.tailscaleDeviceOnline
                            : l10n.tailscaleDeviceOffline,
                      ].join(' · '),
                      sfSymbol: peer.online ? 'circle.fill' : 'circle',
                      symbolColor: peer.online ? 0xFF34C759 : null,
                      showsDisclosure: false,
                      disabled: peer.preferredServerUrl == null,
                    ),
                ],
        ),
      if (showSignOut)
        NativeSheetSectionConfig(
          footer: l10n.tailscalePrivacyNote,
          items: [
            NativeSheetItemConfig(
              id: tailscaleSignOutRowId,
              title: l10n.tailscaleSignOutButton,
              sfSymbol: 'rectangle.portrait.and.arrow.right',
              destructive: true,
              showsDisclosure: false,
              confirmMessage: l10n.tailscaleSignOutConfirmMessage,
            ),
          ],
        ),
    ],
  );
}

extension on String {
  String? get nilIfEmpty => isEmpty ? null : this;
}

/// Manages the native Tailscale Settings sheet page (both inside iOS native
/// Settings and Flutter Settings on Android).
class TailscaleSettingsPages extends SettingsPageModule {
  TailscaleSettingsPages(this._ref);

  final Ref _ref;

  ProviderSubscription<TailscaleSnapshot>? _subscription;
  AppLocalizations? _l10n;
  bool _open = false;
  bool _redrawQueued = false;

  /// Bumped as each visit ends: a hydration still starting Tailscale then
  /// neither follows nor draws the page left.
  int _visit = 0;

  /// The row changes queued before this visit began
  /// ([SettingsController.controlsQueued]): a draft edit among them was made
  /// on an earlier visit, and is not this one's.
  int _queuedBeforeVisit = 0;

  static const _draftRows = {
    tailscaleHostnameRowId,
    tailscaleControlUrlRowId,
    tailscaleAuthKeyRowId,
    tailscaleSaveRowId,
  };

  String _hostnameDraft = '';
  String _controlUrlDraft = '';
  String _authKeyDraft = '';
  bool _draftsDirty = false;
  bool _saving = false;
  String? _authUrlNotice;
  String? _saveNotice;
  String? _peerNotice;

  SettingsSurface get _surface => _ref.read(settingsSurfaceProvider);

  @override
  bool ownsPage(String detailId) => detailId == NativeSheetRoutes.tailscale;

  @override
  Future<void> hydrate(String detailId, AppLocalizations l10n) async {
    _l10n = l10n;
    if (!_open) {
      _queuedBeforeVisit = _ref.read(settingsControllerProvider).controlsQueued;
    }
    _open = true;
    final visit = _visit;
    await _ref.read(tailscaleControllerProvider.notifier).bootstrap();
    if (visit != _visit) return;
    final snapshot = _ref.read(tailscaleControllerProvider);
    if (!_draftsDirty) {
      _syncDrafts(snapshot.config);
    }
    _follow();
    await _apply(l10n);
  }

  @override
  void pageLeft(String detailId) {
    if (detailId != NativeSheetRoutes.tailscale) return;
    _resetSession();
  }

  @override
  void settingsClosed() {
    _resetSession();
  }

  void _resetSession() {
    _visit++;
    _open = false;
    _subscription?.close();
    _subscription = null;
    _draftsDirty = false;
    _authKeyDraft = '';
    _saving = false;
    _authUrlNotice = null;
    _saveNotice = null;
    _peerNotice = null;
  }

  void _syncDrafts(TailscaleConfig config) {
    _hostnameDraft = config.hostname;
    _controlUrlDraft = config.controlUrl;
    _authKeyDraft = '';
  }

  void _follow() {
    if (_subscription != null) return;
    _subscription = _ref.container.listen<TailscaleSnapshot>(
      tailscaleControllerProvider,
      (_, next) {
        if (!_draftsDirty) {
          _syncDrafts(next.config);
        }
        _queueRedraw();
      },
    );
  }

  void _queueRedraw() {
    if (_redrawQueued || !_open) return;
    _redrawQueued = true;
    scheduleMicrotask(() {
      _redrawQueued = false;
      final l10n = _l10n;
      if (!_open || l10n == null) return;
      unawaited(_apply(l10n));
    });
  }

  Future<void> _apply(AppLocalizations l10n) async {
    final snapshot = _ref.read(tailscaleControllerProvider);
    await _surface.applyDetail(
      buildTailscaleSettingsPage(
        l10n,
        snapshot,
        hostnameDraft: _hostnameDraft,
        controlUrlDraft: _controlUrlDraft,
        authKeyDraft: _authKeyDraft,
        saving: _saving,
        authUrlNotice: _authUrlNotice,
        saveNotice: _saveNotice,
        peerNotice: _peerNotice,
      ),
    );
  }

  @override
  Future<bool> handleChange(
    String id,
    Object? value,
    AppLocalizations l10n,
  ) async {
    _l10n = l10n;
    final notifier = _ref.read(tailscaleControllerProvider.notifier);
    // A draft edit, or a Save of the drafts, made on an earlier visit: its
    // drafts went with it.
    final handled = _ref.read(settingsControllerProvider).controlHandled;
    if (handled != null &&
        handled <= _queuedBeforeVisit &&
        _draftRows.contains(id)) {
      return true;
    }

    switch (id) {
      case tailscaleEnabledRowId:
        if (value is! bool) return true;
        _saveNotice = null;
        await notifier.updateConfig(enabled: value);
        await _apply(l10n);
        return true;

      case tailscaleRefreshRowId:
        await notifier.refreshStatus();
        await _apply(l10n);
        return true;

      case tailscaleCopyAuthUrlRowId:
        final authUrl = _ref.read(tailscaleControllerProvider).status.authUrl;
        if (authUrl != null && authUrl.isNotEmpty) {
          await Clipboard.setData(ClipboardData(text: authUrl));
          _authUrlNotice = l10n.copiedToClipboard;
          await _apply(l10n);
        }
        return true;

      case tailscaleHostnameRowId:
        if (value is String) {
          _hostnameDraft = value;
          _draftsDirty = true;
          _saveNotice = null;
        }
        return true;

      case tailscaleControlUrlRowId:
        if (value is String) {
          _controlUrlDraft = value;
          _draftsDirty = true;
          _saveNotice = null;
        }
        return true;

      case tailscaleAuthKeyRowId:
        if (value is String) {
          _authKeyDraft = value;
          _draftsDirty = true;
          _saveNotice = null;
        }
        return true;

      case tailscaleSaveRowId:
        if (_saving) return true;
        _saving = true;
        _saveNotice = null;
        // What was typed when Save was tapped, for the visit it was tapped
        // on: leaving while the page redraws empties the fields.
        final savedVisit = _visit;
        final hostname = _hostnameDraft.trim();
        final controlUrl = _controlUrlDraft.trim();
        final typedKey = _authKeyDraft.trim();
        await _apply(l10n);
        try {
          await notifier.updateConfig(
            hostname: hostname,
            controlUrl: controlUrl,
            authKey: typedKey.isNotEmpty ? typedKey : null,
          );
          if (savedVisit == _visit) {
            _draftsDirty = false;
            _syncDrafts(_ref.read(tailscaleControllerProvider).config);
            _saveNotice = l10n.tailscaleSettingsSaved;
          }
        } catch (error) {
          // The drafts stay for another try.
          if (savedVisit == _visit) _saveNotice = _saveFailed(l10n, error);
        } finally {
          if (savedVisit == _visit) {
            _saving = false;
            await _apply(l10n);
          }
        }
        return true;

      case tailscaleClearAuthKeyRowId:
        if (_saving) return true;
        _saving = true;
        await _apply(l10n);
        try {
          await notifier.updateConfig(clearAuthKey: true);
          _authKeyDraft = '';
          _saveNotice = l10n.tailscaleSettingsSaved;
        } catch (error) {
          _saveNotice = _saveFailed(l10n, error);
        } finally {
          _saving = false;
          await _apply(l10n);
        }
        return true;

      case tailscaleSignOutRowId:
        await notifier.logout();
        final after = _ref.read(tailscaleControllerProvider);
        // A local reset that failed keeps what was typed, and says so in
        // the status.
        if (after.status.state != TailscaleConnectionState.error) {
          _draftsDirty = false;
          _syncDrafts(after.config);
        }
        _authUrlNotice = null;
        _saveNotice = null;
        _peerNotice = null;
        await _apply(l10n);
        return true;
    }

    if (id.startsWith(tailscalePeerRowPrefix)) {
      final peerId = Uri.decodeComponent(
        id.substring(tailscalePeerRowPrefix.length),
      );
      final peers = _ref.read(tailscaleControllerProvider).status.peers;
      final peer = peers.cast<TailscalePeer?>().firstWhere(
        (p) => p?.id == peerId,
        orElse: () => null,
      );
      final url = peer?.preferredServerUrl;
      if (url != null && url.isNotEmpty) {
        await Clipboard.setData(ClipboardData(text: url));
        _peerNotice = '${l10n.tailscaleAddressCopied} ($url)';
        await _apply(l10n);
      }
      return true;
    }

    return false;
  }

  /// What the page says when the device could not store a change. Not that
  /// nothing changed: the auth key may have been stored before it failed.
  static String _saveFailed(AppLocalizations l10n, Object error) {
    DebugLogger.error(
      'settings-save-failed',
      scope: 'tailscale/settings',
      data: {'errorType': error.runtimeType.toString()},
    );
    return l10n.errorMessage;
  }
}
