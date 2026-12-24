part of 'hermes_settings_pages.dart';

/// A connection's Advanced page: the gateway's access headers, each removed
/// from its menu, a row adding one; at another server the saved ones ask for
/// their values there. Whether to trust a certificate the
/// device cannot verify; and, for the Responses API, the memory key.
@visibleForTesting
NativeSheetDetailConfig buildHermesConnectionAdvancedPage(
  AppLocalizations l10n, {
  required String key,
  required HermesBackendMode mode,
  required Map<String, EditedHeader> headers,
  ({String name, String? problem})? refusedHeader,
  bool serverChanged = false,
  String sessionKey = '',
  required bool allowSelfSigned,
  ServerTailscaleRouting tailscaleRouting = ServerTailscaleRouting.auto,
  bool tailscaleInBuild = true,
  required bool sessionKeyConfigured,
  bool disabled = false,
}) {
  String row(String field, [String? extra]) =>
      hermesConnectionRowId(field, key, extra);
  return NativeSheetDetailConfig(
    id: '$hermesConnectionAdvancedPagePrefix$key',
    title: l10n.advancedSettings,
    sections: [
      NativeSheetSectionConfig(
        title: l10n.hermesGatewayAccessHeaders,
        footer: l10n.hermesGatewayAccessHeadersHelp,
        items: [
          for (final MapEntry(key: name, value: header) in headers.entries)
            NativeSheetItemConfig(
              id: header.asked
                  ? row('header-answer', name)
                  : '$hermesConnectionAdvancedPagePrefix$key-header-$name',
              title: name,
              subtitle: !header.asked
                  ? '••••••'
                  : refusedHeader?.name == name
                  ? refusedHeader?.problem
                  : null,
              sfSymbol: 'list.bullet.rectangle',
              kind: header.asked
                  ? NativeSheetItemKind.secureTextField
                  : NativeSheetItemKind.info,
              value: header.asked ? header.value : null,
              placeholder: l10n.headerValue,
              disabled: disabled,
              rowActions: [
                NativeSheetRowAction(
                  id: row('header-remove', name),
                  label: l10n.removeHeader,
                  sfSymbol: 'trash',
                  destructive: true,
                ),
              ],
            ),
          NativeSheetItemConfig(
            id: '$hermesConnectionHeaderPagePrefix$key',
            title: l10n.addHeader,
            sfSymbol: 'plus.circle',
            accent: true,
            disabled:
                disabled || headers.length >= HermesConfig.maxAccessHeaders,
          ),
        ],
      ),
      NativeSheetSectionConfig(
        items: [
          NativeSheetItemConfig(
            id: row('self-signed'),
            title: l10n.allowSelfSignedCertificates,
            subtitle: l10n.allowSelfSignedCertificatesDescription,
            sfSymbol: 'lock.open',
            kind: NativeSheetItemKind.toggle,
            value: allowSelfSigned,
            disabled: disabled,
          ),
          NativeSheetItemConfig(
            id: row('tailscale-routing'),
            title: l10n.tailscaleServerRoutingLabel,
            sfSymbol: 'network',
            kind: NativeSheetItemKind.segment,
            value: tailscaleRouting.storageValue,
            options: tailscaleServerRoutingOptions(
              l10n,
              tailscaleInBuild: tailscaleInBuild,
            ),
            disabled: disabled,
          ),
        ],
        footer: tailscaleServerRoutingFooter(
          l10n,
          routing: tailscaleRouting,
          tailscaleInBuild: tailscaleInBuild,
        ),
      ),
      if (mode == HermesBackendMode.responsesApi)
        NativeSheetSectionConfig(
          title: l10n.hermesMemoryKeyTitle,
          footer: l10n.hermesMemoryKeyDescription,
          items: [
            NativeSheetItemConfig(
              id: row('memory-key'),
              title: l10n.hermesMemoryKeyFieldLabel,
              sfSymbol: 'brain',
              kind: NativeSheetItemKind.secureTextField,
              value: sessionKey,
              placeholder: sessionKeyConfigured && !serverChanged
                  ? l10n.hermesConfiguredReplacePlaceholder
                  : l10n.hermesMemoryKeyPlaceholder,
              disabled: disabled,
            ),
          ],
        ),
    ],
  );
}
