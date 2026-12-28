/// Settings › Tailscale: the inbuilt node, its sign-in, its devices, and
/// the three fields that are saved together. What each row is, and what it
/// does.
library;

import 'dart:async';

import 'package:riverpod/riverpod.dart';

import 'package:conduit_core/features/tailscale/models/tailscale_models.dart';
import 'package:conduit_core/features/tailscale/providers/tailscale_providers.dart';
import 'package:conduit_core/l10n/core_strings.dart';
import 'package:conduit_core/providers/host_ports.dart';
import 'package:conduit_core/utils/debug_logger.dart';

import 'models/settings_page.dart';
import 'settings_page_parts.dart';

const settingsTailscalePageId = 'tailscale';

const _enabledId = 'tailscale.enabled';
const _refreshId = 'tailscale.refresh';
const _signInId = 'tailscale.sign-in';
const _copyAuthUrlId = 'tailscale.copy-auth-url';
const _hostnameId = 'tailscale.hostname';
const _controlUrlId = 'tailscale.control-url';
const _authKeyId = 'tailscale.auth-key';
const _saveId = 'tailscale.save';
const _clearAuthKeyId = 'tailscale.clear-auth-key';
const _signOutId = 'tailscale.sign-out';
const _peerPrefix = 'tailscale.peer:';

/// Stands for a key, typed or saved, which is never shown.
const _maskedKey = '••••••••••••';

/// What the last save on the page came to.
enum TailscaleSaveNotice { saved, failed }

/// What the page says about what was just done on it, for one visit.
final class TailscalePageNotices {
  const TailscalePageNotices({
    this.saving = false,
    this.authUrlCopied = false,
    this.save,
    this.copiedAddress,
  });

  /// The fields are being saved.
  final bool saving;
  final bool authUrlCopied;
  final TailscaleSaveNotice? save;

  /// The device address just copied.
  final String? copiedAddress;

  TailscalePageNotices copyWith({
    bool? saving,
    bool? authUrlCopied,
    TailscaleSaveNotice? Function()? save,
    String? Function()? copiedAddress,
  }) => TailscalePageNotices(
    saving: saving ?? this.saving,
    authUrlCopied: authUrlCopied ?? this.authUrlCopied,
    save: save == null ? this.save : save(),
    copiedAddress: copiedAddress == null ? this.copiedAddress : copiedAddress(),
  );
}

String _statusLabel(CoreStrings strings, TailscaleConnectionState state) =>
    switch (state) {
      TailscaleConnectionState.connected => strings.tailscaleStatusConnected,
      TailscaleConnectionState.starting ||
      TailscaleConnectionState.connecting ||
      TailscaleConnectionState.stopping => strings.tailscaleStatusConnecting,
      TailscaleConnectionState.needsLogin => strings.tailscaleStatusNeedsLogin,
      TailscaleConnectionState.error => strings.tailscaleStatusError,
      TailscaleConnectionState.unavailable =>
        strings.tailscaleStatusUnavailable,
      TailscaleConnectionState.disabled => strings.tailscaleStatusDisabled,
    };

String? _joined(List<String> parts) {
  final kept = [
    for (final part in parts)
      if (part.isNotEmpty) part,
  ];
  return kept.isEmpty ? null : kept.join('\n\n');
}

/// Settings › Tailscale, from the node as [snapshot] has it, what is typed
/// and not saved ([draft], by row id), and what the page says of what was
/// just done.
///
/// A typed key is never put on the page: its field is always empty, and its
/// placeholder says a key is there, typed or saved.
SettingsPage buildTailscalePage(
  CoreStrings strings, {
  required TailscaleSnapshot snapshot,
  Map<String, String> draft = const <String, String>{},
  TailscalePageNotices notices = const TailscalePageNotices(),
}) {
  final config = snapshot.config;
  final status = snapshot.status;
  final saving = notices.saving;
  final starting =
      status.state == TailscaleConnectionState.starting ||
      status.state == TailscaleConnectionState.connecting ||
      status.state == TailscaleConnectionState.stopping;
  final authUrl = status.authUrl;
  final showSignOut =
      config.enabled ||
      status.isConnected ||
      config.hasAuthKey ||
      config.hasSavedNode;
  final keyHeld =
      (draft[_authKeyId]?.trim().isNotEmpty ?? false) || config.hasAuthKey;

  // Until the node's saved settings are read, the page waits: its fields
  // would show blanks, and a Save would store them.
  if (!snapshot.initialized) {
    return settingsListPage(
      id: settingsTailscalePageId,
      title: strings.tailscaleTitle,
      rows: [settingsLoadingRow(strings, settingsTailscalePageId)],
    );
  }

  SettingsRow info(
    String id,
    String title,
    String? text,
    SettingsSymbol symbol,
  ) => SettingsRow(
    id: id,
    title: title,
    subtitle: text,
    symbol: symbol,
    kind: SettingsRowKind.info,
  );

  return SettingsPage(
    id: settingsTailscalePageId,
    title: strings.tailscaleTitle,
    sections: [
      SettingsSection(
        footer: _joined([
          status.nativeAvailable
              ? strings.tailscaleEnableDescription
              : strings.tailscaleUnavailableDescription,
          if (status.nativeAvailable) strings.tailscaleRoutingDescription,
          if (status.errorMessage case final error? when error.isNotEmpty)
            // Off, only a sign-out leaves one. On, it is the engine's own
            // words, shown as it gave them.
            config.enabled ? error : strings.tailscaleSignOutUnfinished,
        ]),
        rows: [
          SettingsRow(
            id: _enabledId,
            title: strings.tailscaleEnableLabel,
            subtitle: _statusLabel(strings, status.state),
            symbol: SettingsSymbol.network,
            kind: SettingsRowKind.toggle,
            value: SettingsValue.flag(config.enabled),
            disabled: !status.nativeAvailable,
            pending: starting,
          ),
          if (status.tailnetName case final name? when name.isNotEmpty)
            info(
              'tailscale.info.tailnet',
              strings.tailscaleTailnetLabel,
              name,
              SettingsSymbol.globe,
            ),
          if (status.selfIp case final ip? when ip.isNotEmpty)
            info(
              'tailscale.info.ip',
              strings.tailscaleIpLabel,
              ip,
              SettingsSymbol.number,
            ),
          if (status.selfDnsName case final dns? when dns.isNotEmpty)
            info(
              'tailscale.info.dns',
              strings.tailscaleHostnameLabel,
              dns,
              SettingsSymbol.display,
            ),
          if (status.isConnected ||
              status.state == TailscaleConnectionState.needsLogin ||
              status.state == TailscaleConnectionState.error)
            SettingsRow(
              id: _refreshId,
              title: strings.retry,
              symbol: SettingsSymbol.arrowClockwise,
              showsDisclosure: false,
            ),
        ],
      ),
      if (authUrl != null && authUrl.isNotEmpty)
        SettingsSection(
          title: strings.tailscaleStatusNeedsLogin,
          footer: notices.authUrlCopied ? strings.copiedToClipboard : null,
          rows: [
            SettingsRow(
              id: _signInId,
              title: strings.tailscaleSignInButton,
              symbol: SettingsSymbol.globe,
              accent: true,
              showsDisclosure: false,
            ),
            SettingsRow(
              id: _copyAuthUrlId,
              title: strings.tailscaleCopySignInUrl,
              symbol: SettingsSymbol.docOnDoc,
              showsDisclosure: false,
            ),
          ],
        ),
      SettingsSection(
        title: strings.tailscaleAuthSectionTitle,
        footer: _joined([
          strings.tailscaleControlUrlHelper,
          if (config.hasAuthKey) strings.tailscaleAuthKeySaved,
          switch (notices.save) {
            null => '',
            TailscaleSaveNotice.saved => strings.tailscaleSettingsSaved,
            TailscaleSaveNotice.failed => strings.errorMessage,
          },
          if (!showSignOut && !status.isConnected) strings.tailscalePrivacyNote,
        ]),
        rows: [
          SettingsRow(
            id: _hostnameId,
            title: strings.tailscaleHostnameLabel,
            symbol: SettingsSymbol.iphone,
            kind: SettingsRowKind.textField,
            value: SettingsValue.text(draft[_hostnameId] ?? config.hostname),
            placeholder: strings.tailscaleHostnameHint,
            disabled: saving,
          ),
          SettingsRow(
            id: _controlUrlId,
            title: strings.tailscaleControlUrlLabel,
            symbol: SettingsSymbol.link,
            kind: SettingsRowKind.textField,
            value: SettingsValue.text(
              draft[_controlUrlId] ?? config.controlUrl,
            ),
            placeholder: strings.tailscaleControlUrlHint,
            keyboard: SettingsKeyboard.url,
            disabled: saving,
          ),
          SettingsRow(
            id: _authKeyId,
            title: strings.tailscaleAuthKeyLabel,
            symbol: SettingsSymbol.key,
            kind: SettingsRowKind.secureTextField,
            value: const SettingsValue.text(''),
            placeholder: keyHeld ? _maskedKey : strings.tailscaleAuthKeyHint,
            disabled: saving,
          ),
          SettingsRow(
            id: _saveId,
            title: strings.tailscaleSaveSettings,
            symbol: SettingsSymbol.checkmarkCircle,
            accent: true,
            showsDisclosure: false,
            disabled: saving,
            pending: saving,
          ),
          if (config.hasAuthKey)
            SettingsRow(
              id: _clearAuthKeyId,
              title: strings.tailscaleClearAuthKey,
              symbol: SettingsSymbol.trash,
              destructive: true,
              showsDisclosure: false,
              disabled: saving,
            ),
        ],
      ),
      if (status.isConnected)
        SettingsSection(
          title: strings.tailscaleDevicesSectionTitle,
          footer: _joined([
            if (notices.copiedAddress case final address?)
              '${strings.tailscaleAddressCopied} ($address)',
            if (!showSignOut) strings.tailscalePrivacyNote,
          ]),
          rows: status.peers.isEmpty
              ? [
                  info(
                    'tailscale.peers.empty',
                    strings.tailscaleDevicesEmpty,
                    null,
                    SettingsSymbol.display,
                  ),
                ]
              : [
                  // A device's names are its tailnet's, shown as written.
                  for (final peer in status.peers)
                    SettingsRow(
                      id: '$_peerPrefix${Uri.encodeComponent(peer.id)}',
                      title: peer.displayName,
                      subtitle: [
                        if (peer.dnsName.isNotEmpty) peer.dnsName,
                        ?peer.primaryIp,
                        peer.online
                            ? strings.tailscaleDeviceOnline
                            : strings.tailscaleDeviceOffline,
                      ].join(' · '),
                      symbol: peer.online
                          ? SettingsSymbol.circleFill
                          : SettingsSymbol.circle,
                      symbolTint: peer.online
                          ? SettingsSymbolTint.positive
                          : null,
                      showsDisclosure: false,
                      disabled: peer.preferredServerUrl == null,
                    ),
                ],
        ),
      if (showSignOut)
        SettingsSection(
          footer: strings.tailscalePrivacyNote,
          rows: [
            SettingsRow(
              id: _signOutId,
              title: strings.tailscaleSignOutButton,
              symbol: SettingsSymbol.rectanglePortraitAndArrowRight,
              destructive: true,
              showsDisclosure: false,
              confirmMessage: strings.tailscaleSignOutConfirmMessage,
            ),
          ],
        ),
    ],
  );
}

/// What the page says of what was just done on it, for one visit.
final _noticesProvider = NotifierProvider.autoDispose
    .family<_Notices, TailscalePageNotices, SettingsWindowVisit?>(_Notices.new);

final class _Notices extends Notifier<TailscalePageNotices> {
  _Notices(this.window);
  final SettingsWindowVisit? window;

  @override
  TailscalePageNotices build() {
    if (window == null) {
      ref.watch(settingsPageOpensProvider(settingsTailscalePageId));
    }
    return const TailscalePageNotices();
  }

  void update(TailscalePageNotices Function(TailscalePageNotices) change) =>
      state = change(state);
}

/// Whether [pageId] is Settings › Tailscale.
bool isTailscaleSettingsPage(String pageId) =>
    pageId == settingsTailscalePageId;

/// Drops any pending auth-key draft for [window] whenever a saved key is
/// cleared or Tailscale completes a Sign Out & Reset. Kept separate from
/// [tailscaleSettingsPage] so status transitions like `stopping` never tear
/// down its listeners mid-reset.
final _authKeyDraftGuardProvider = Provider.autoDispose
    .family<void, SettingsWindowVisit?>((ref, window) {
      final draft = settingsDraftProvider((settingsTailscalePageId, window));
      ref.listen(
        tailscaleControllerProvider.select((it) => it.config.hasAuthKey),
        (had, has) {
          if (had == true && !has) ref.read(draft.notifier).remove(_authKeyId);
        },
      );
      ref.listen(tailscaleResetEpochProvider, (_, _) {
        ref.read(draft.notifier).remove(_authKeyId);
      });
    });

/// Settings › Tailscale, read from the providers; null for any other page.
SettingsPage? tailscaleSettingsPage(
  Ref ref,
  String pageId,
  CoreStrings strings, {
  SettingsWindowVisit? window,
}) {
  if (!isTailscaleSettingsPage(pageId)) return null;
  final draft = settingsDraftProvider((settingsTailscalePageId, window));
  ref.watch(_authKeyDraftGuardProvider(window));
  return buildTailscalePage(
    strings,
    snapshot: ref.watch(tailscaleControllerProvider),
    draft: ref.watch(draft),
    notices: ref.watch(_noticesProvider(window)),
  );
}

/// Tells the page it has come on screen: the node's saved settings are read,
/// and it starts if it was on.
void openedTailscaleSettingsPage(Ref ref, String pageId) {
  if (!isTailscaleSettingsPage(pageId)) return;
  unawaited(ref.read(tailscaleControllerProvider.notifier).bootstrap());
}

/// The visit of the page now (`settingsPageOpensProvider`).
int _visitNow(Ref ref) =>
    ref.read(settingsPageOpensProvider(settingsTailscalePageId));

/// Does what [rowId] of Settings › Tailscale does with [value], sent on
/// [visit] of the page. A row it lacks, or a value of the wrong kind,
/// changes nothing.
///
/// What was typed, a Save, and a copy belong to the visit they were sent
/// on: one still waiting its turn when the page is opened again is dropped,
/// so text left behind, a key above all, is never saved on another.
Future<void> actOnTailscaleSettingsPage(
  Ref ref,
  String rowId,
  SettingsValue? value, {
  required int visit,
  SettingsWindowVisit? window,
}) async {
  final node = ref.read(tailscaleControllerProvider.notifier);
  final draft = settingsDraftProvider((settingsTailscalePageId, window));
  final text = value is SettingsText ? value.text : null;
  bool sameVisit() =>
      ref.mounted && (window?.active ?? (_visitNow(ref) == visit));
  void notices(TailscalePageNotices Function(TailscalePageNotices) change) {
    if (sameVisit()) ref.read(_noticesProvider(window).notifier).update(change);
  }

  if (!sameVisit() &&
      (rowId == _hostnameId ||
          rowId == _controlUrlId ||
          rowId == _authKeyId ||
          rowId == _saveId ||
          rowId == _copyAuthUrlId ||
          rowId.startsWith(_peerPrefix))) {
    return;
  }

  switch (rowId) {
    case _enabledId:
      if (value is! SettingsFlag) return;
      notices((it) => it.copyWith(save: () => null));
      await node.updateConfig(enabled: value.on);
    case _refreshId:
      await node.refreshStatus();
    case _signInId:
      await _openSignIn(ref);
    case _copyAuthUrlId:
      final url = ref.read(tailscaleControllerProvider).status.authUrl;
      if (url == null || url.isEmpty) return;
      await ref.read(clipboardPortProvider).writeText(url);
      notices((it) => it.copyWith(authUrlCopied: true));
    case _hostnameId || _controlUrlId || _authKeyId:
      if (text == null) return;
      ref.read(draft.notifier).set(rowId, text);
      notices((it) => it.copyWith(save: () => null));
    case _saveId:
      await _save(ref, visit, window);
    case _clearAuthKeyId:
      await _saving(ref, _visitNow(ref), window, () async {
        await node.updateConfig(clearAuthKey: true);
        ref.read(draft.notifier).remove(_authKeyId);
      });
    case _signOutId:
      await node.logout();
      // A local reset that failed keeps what was typed, and says so in the
      // status.
      if (ref.read(tailscaleControllerProvider).status.state !=
          TailscaleConnectionState.error) {
        ref.read(draft.notifier).clear();
      }
      notices((_) => const TailscalePageNotices());
    default:
      if (!rowId.startsWith(_peerPrefix)) return;
      final String peerId;
      try {
        peerId = Uri.decodeComponent(rowId.substring(_peerPrefix.length));
      } on ArgumentError {
        return;
      }
      final url = ref
          .read(tailscaleControllerProvider)
          .status
          .peers
          .where((peer) => peer.id == peerId)
          .firstOrNull
          ?.preferredServerUrl;
      if (url == null || url.isEmpty) return;
      await ref.read(clipboardPortProvider).writeText(url);
      notices((it) => it.copyWith(copiedAddress: () => url));
  }
}

/// Opens the node's sign-in link in the browser, only when it is a web
/// link: it is the control server's text, and a control server of one's own
/// may be plain `http`.
Future<void> _openSignIn(Ref ref) async {
  final link = ref.read(tailscaleControllerProvider).status.authUrl;
  if (link == null || link.isEmpty) return;
  final url = Uri.tryParse(link);
  if (url == null ||
      (url.scheme != 'https' && url.scheme != 'http') ||
      url.host.isEmpty) {
    // Its scheme alone: the rest of a sign-in link can be a credential.
    DebugLogger.warning(
      'sign-in-refused',
      scope: 'settings/tailscale',
      data: {'scheme': url?.scheme ?? 'unparsed'},
    );
    return;
  }
  await ref.read(openExternalUrlProvider).open(url);
}

/// Saves the three fields as typed, trimmed, as one change.
Future<void> _save(Ref ref, int visit, SettingsWindowVisit? window) async {
  final draft = ref.read(
    settingsDraftProvider((settingsTailscalePageId, window)),
  );
  final key = draft[_authKeyId]?.trim() ?? '';
  await _saving(ref, visit, window, () async {
    final node = ref.read(tailscaleControllerProvider.notifier);
    // A field left as it is keeps what is saved, which is only known once
    // it has been read: saving the defaults instead would write blanks.
    await node.bootstrap();
    final config = ref.read(tailscaleControllerProvider).config;
    await node.updateConfig(
      hostname: (draft[_hostnameId] ?? config.hostname).trim(),
      controlUrl: (draft[_controlUrlId] ?? config.controlUrl).trim(),
      authKey: key.isEmpty ? null : key,
    );
    ref
        .read(settingsDraftProvider((settingsTailscalePageId, window)).notifier)
        .clear();
  });
}

/// Runs [change] with the page saying it saves, then saying how it went,
/// on the visit it was asked on. What was typed stays when it fails.
Future<void> _saving(
  Ref ref,
  int visit,
  SettingsWindowVisit? window,
  Future<void> Function() change,
) async {
  final notices = ref.read(_noticesProvider(window).notifier);
  if (ref.read(_noticesProvider(window)).saving) return;
  // Kept while it saves, with the draft, so the answer has somewhere to land.
  final holding = [
    ref.listen(_noticesProvider(window), (_, _) {}),
    ref.listen(
      settingsDraftProvider((settingsTailscalePageId, window)),
      (_, _) {},
    ),
  ];
  bool current() =>
      ref.mounted && (window?.active ?? (_visitNow(ref) == visit));
  notices.update((it) => it.copyWith(saving: true, save: () => null));
  try {
    TailscaleSaveNotice outcome;
    try {
      await change();
      outcome = TailscaleSaveNotice.saved;
    } catch (error) {
      // Its kind alone: what failed may hold what was typed.
      DebugLogger.error(
        'settings-save-failed',
        scope: 'settings/tailscale',
        data: {'errorType': error.runtimeType.toString()},
      );
      outcome = TailscaleSaveNotice.failed;
    }
    if (current()) {
      notices.update((it) => it.copyWith(saving: false, save: () => outcome));
    }
  } finally {
    for (final hold in holding) {
      hold.close();
    }
  }
}
