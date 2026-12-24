part of 'direct_connection_settings_page_builders.dart';

/// A provider's Advanced page: which completion API it speaks, the headers
/// sent with every request, each removed from its menu, how its models are
/// named and tagged, and models it lists by hand.
NativeSheetDetailConfig buildDirectConnectionAdvancedPage(
  AppLocalizations l10n, {
  required String editorKey,
  required DirectConnectionEditorForm form,
  bool tailscaleInBuild = true,
}) {
  final pageId = '$directConnectionAdvancedPagePrefix$editorKey';
  final apiDescription = form.isOpenRouter
      ? l10n.directOpenRouterChatCompletionsDescription
      : form.openAiApiMode == DirectOpenAiApiMode.responses
      ? l10n.directResponsesDescription
      : l10n.directChatCompletionsDescription;
  return NativeSheetDetailConfig(
    id: pageId,
    title: l10n.advancedSettings,
    sections: [
      // Ollama speaks its own API.
      if (!form.isOllama)
        NativeSheetSectionConfig(
          footer: form.isOpenRouter
              ? apiDescription
              : '$apiDescription\n\n${l10n.directApiVersionDescription}',
          items: [
            if (form.isOpenRouter)
              NativeSheetItemConfig(
                id: directConnectionRowId('api-mode', editorKey),
                title: l10n.directCompletionApi,
                subtitle: l10n.directChatCompletions,
                sfSymbol: 'text.bubble',
                kind: NativeSheetItemKind.info,
              )
            else ...[
              NativeSheetItemConfig(
                id: directConnectionRowId('api-mode', editorKey),
                title: l10n.directCompletionApi,
                sfSymbol: 'text.bubble',
                kind: NativeSheetItemKind.segment,
                value: form.openAiApiMode.name,
                options: [
                  NativeSheetOptionConfig(
                    id: DirectOpenAiApiMode.chatCompletions.name,
                    label: l10n.directChatCompletions,
                  ),
                  NativeSheetOptionConfig(
                    id: DirectOpenAiApiMode.responses.name,
                    label: l10n.directResponses,
                  ),
                ],
              ),
              NativeSheetItemConfig(
                id: directConnectionRowId('api-version', editorKey),
                title: l10n.directApiVersion,
                sfSymbol: 'number',
                kind: NativeSheetItemKind.textField,
                value: form.apiVersion.text,
                placeholder: '2024-10-21',
              ),
            ],
          ],
        ),
      // Open WebUI keeps only its own fields for the connections it stores.
      if (!form.mode.isOpenWebUi)
        NativeSheetSectionConfig(
          items: [
            NativeSheetItemConfig(
              id: directConnectionRowId('tailscale-routing', editorKey),
              title: l10n.tailscaleServerRoutingLabel,
              sfSymbol: 'network',
              kind: NativeSheetItemKind.segment,
              value: form.tailscaleRouting.storageValue,
              options: tailscaleServerRoutingOptions(
                l10n,
                tailscaleInBuild: tailscaleInBuild,
              ),
            ),
          ],
          footer: tailscaleServerRoutingFooter(
            l10n,
            routing: form.tailscaleRouting,
            tailscaleInBuild: tailscaleInBuild,
          ),
        ),
      NativeSheetSectionConfig(
        title: l10n.directCustomHeaders,
        footer: l10n.customHeadersDescription,
        items: [
          for (final header in form.headers.edited.rows.entries)
            NativeSheetItemConfig(
              id: directConnectionRowId(
                form.asksHeader(header.key) ? 'header-answer' : 'header',
                editorKey,
                header.key,
              ),
              title: header.key,
              subtitle: form.asksHeader(header.key)
                  ? null
                  : form.customHeaders[header.key],
              sfSymbol: 'list.bullet.rectangle',
              kind: form.asksHeader(header.key)
                  ? NativeSheetItemKind.secureTextField
                  : NativeSheetItemKind.info,
              value: form.asksHeader(header.key)
                  ? header.value.typed ?? ''
                  : null,
              placeholder: l10n.headerValue,
              rowActions: [
                NativeSheetRowAction(
                  id: directConnectionRowId(
                    'header-remove',
                    editorKey,
                    header.key,
                  ),
                  label: l10n.removeHeader,
                  sfSymbol: 'trash',
                  destructive: true,
                ),
              ],
            ),
          _addRow(
            '$directConnectionHeaderPagePrefix$editorKey',
            l10n.addHeader,
          ),
        ],
      ),
      NativeSheetSectionConfig(
        footer:
            '${l10n.directModelIdPrefixDescription}\n\n'
            '${l10n.directModelTagsDescription}',
        items: [
          NativeSheetItemConfig(
            id: directConnectionRowId('prefix', editorKey),
            title: l10n.directModelIdPrefix,
            sfSymbol: 'textformat',
            kind: NativeSheetItemKind.textField,
            value: form.modelIdPrefix.text,
            placeholder: 'studio',
          ),
          NativeSheetItemConfig(
            id: directConnectionRowId('tags', editorKey),
            title: l10n.directModelTags,
            sfSymbol: 'tag',
            kind: NativeSheetItemKind.textField,
            value: form.tags.text,
            placeholder: 'local, private',
          ),
        ],
      ),
      NativeSheetSectionConfig(
        title: l10n.directManualModelIds,
        footer: l10n.directManualModelIdsDescription,
        items: [
          NativeSheetItemConfig(
            id: directConnectionRowId('models', editorKey),
            title: l10n.directManualModelIds,
            sfSymbol: 'cube.box',
            kind: NativeSheetItemKind.multilineTextField,
            value: form.models.text,
            placeholder: 'model-a\nmodel-b',
          ),
        ],
      ),
    ],
  );
}
