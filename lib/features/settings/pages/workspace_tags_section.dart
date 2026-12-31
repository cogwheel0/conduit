import 'package:conduit/core/services/native_sheet_bridge.dart';
import 'package:conduit/l10n/app_localizations.dart';

import 'workspace_page_ids.dart';

/// An item's tags, each with Delete, and the field that adds one. The field
/// stays where it is while the page is [busy].
NativeSheetSectionConfig workspaceTagsSection(
  AppLocalizations l10n, {
  required String pageId,
  required String kind,
  required String editorKey,
  required String title,
  required String add,
  required List<String> tags,
  required bool readOnly,
  required bool busy,
}) => NativeSheetSectionConfig(
  title: title,
  items: [
    for (final tag in tags)
      NativeSheetItemConfig(
        id: '$pageId-tag-${Uri.encodeComponent(tag)}',
        title: tag,
        sfSymbol: 'tag',
        kind: NativeSheetItemKind.info,
        rowActions: [
          if (!readOnly && !busy)
            NativeSheetRowAction(
              id: workspaceRowId('$kind-tag-remove', editorKey, tag),
              label: l10n.delete,
              sfSymbol: 'trash',
              destructive: true,
            ),
        ],
      ),
    if (!readOnly)
      NativeSheetItemConfig(
        id: workspaceRowId('$kind-tag-add', editorKey),
        title: add,
        sfSymbol: 'plus.circle',
        kind: NativeSheetItemKind.textField,
        value: '',
        placeholder: add,
        disabled: busy,
      ),
  ],
);
