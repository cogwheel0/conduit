import 'package:conduit_core/models/server_memory.dart';

import '../../l10n/app_localizations.dart';
import '../services/native_sheet_bridge.dart';
import 'native_sheet_utils.dart';

/// Ids of the Add memory page with Advanced on: its fields, which wait for
/// Done, and Done itself, which adds the memory with all three.
const nativeMemoryNewContentId = 'memory-new-content';
const nativeMemoryNewTypeId = 'memory-new-type';
const nativeMemoryNewPathId = 'memory-new-path';
const nativeMemoryNewSaveId = 'memory-new-save';

/// Prefixes of the Advanced rows of one memory's page, which save its type
/// and path as they change; the memory id follows, URI-encoded.
const nativeMemoryTypePrefix = 'memory-type:';
const nativeMemoryPathPrefix = 'memory-path:';

/// The Add memory row. It opens the Add memory page.
NativeSheetItemConfig buildNativeMemoryAddItem(AppLocalizations l10n) {
  return NativeSheetItemConfig(
    id: 'memory-add',
    title: l10n.addMemory,
    subtitle: l10n.manageMemoriesDescription,
    sfSymbol: 'plus.circle',
  );
}

/// The Type choice of a memory: User or Context. A type this app does not
/// know is kept, and listed, until another is chosen.
NativeSheetItemConfig _nativeMemoryTypeItem(
  AppLocalizations l10n, {
  required String id,
  required String? type,
}) {
  final known =
      type == ServerMemory.userType || type == ServerMemory.contextType;
  return NativeSheetItemConfig(
    id: id,
    title: l10n.memoryTypeLabel,
    subtitle: switch (type) {
      ServerMemory.contextType =>
        l10n.personalizationMemoryTypeContextDescription,
      _ when !known && type != null => l10n.personalizationMemoryTypeUnknown,
      _ => l10n.personalizationMemoryTypeUserDescription,
    },
    sfSymbol: 'tag',
    kind: NativeSheetItemKind.segment,
    value: type ?? ServerMemory.userType,
    options: [
      NativeSheetOptionConfig(
        id: ServerMemory.userType,
        label: l10n.memoryTypeUser,
      ),
      NativeSheetOptionConfig(
        id: ServerMemory.contextType,
        label: l10n.memoryTypeContext,
      ),
      if (!known && type != null)
        NativeSheetOptionConfig(id: type, label: type, enabled: false),
    ],
  );
}

NativeSheetItemConfig _nativeMemoryPathItem(
  AppLocalizations l10n, {
  required String id,
  required String? path,
}) => NativeSheetItemConfig(
  id: id,
  title: l10n.memoryPathLabel,
  sfSymbol: 'text.alignleft',
  kind: NativeSheetItemKind.textField,
  value: path ?? '',
  placeholder: l10n.memoryPathHint,
);

/// Why a memory page's action did not run, shown at the top of the page.
NativeSheetItemConfig _nativeMemoryNotice(String pageId, String notice) =>
    NativeSheetItemConfig(
      id: '$pageId-notice',
      title: notice,
      sfSymbol: 'exclamationmark.triangle',
      kind: NativeSheetItemKind.info,
    );

/// The row of the Add memory page that sends its text again after adding it
/// failed.
const nativeMemoryAddRetryId = 'memory-add-retry';

/// Prefix of the row of a memory's page that saves its text again after a
/// save failed; the memory's URI-encoded id follows.
const nativeMemorySaveRetryPrefix = 'memory-save-retry:';

/// Sends again the text its page last failed to send. The row holds no
/// text of its own: the Settings controller keeps the attempt, so a Retry
/// never sends text older than what was typed since.
NativeSheetItemConfig _nativeMemoryRetry(AppLocalizations l10n, String id) =>
    NativeSheetItemConfig(
      id: id,
      title: l10n.retry,
      sfSymbol: 'arrow.clockwise',
      accent: true,
    );

/// The Add memory page. The text alone is added as soon as it is done;
/// with [advanced] the page also has the type and path, and Done adds the
/// memory with all three. [content], [type] and [path] are what the page
/// holds, and [notice] why adding it did not go through; with [canRetry],
/// the text alone has a row that sends it again.
NativeSheetDetailConfig buildNativeMemoryAddDetail(
  AppLocalizations l10n, {
  bool advanced = false,
  String content = '',
  String type = ServerMemory.userType,
  String? path,
  String? notice,
  bool canRetry = false,
}) {
  const pageId = 'memory-add';
  if (!advanced) {
    return NativeSheetDetailConfig(
      id: pageId,
      title: l10n.addMemory,
      subtitle: l10n.memoryEditorDescription,
      discardPrompt: nativeDiscardPrompt(l10n),
      items: [
        if (notice != null) _nativeMemoryNotice(pageId, notice),
        if (notice != null && canRetry && content.trim().isNotEmpty)
          _nativeMemoryRetry(l10n, nativeMemoryAddRetryId),
        NativeSheetItemConfig(
          id: 'memory-add-content',
          title: l10n.addMemory,
          sfSymbol: 'plus.circle',
          kind: NativeSheetItemKind.multilineTextField,
          value: content,
          placeholder: l10n.memoryHint,
        ),
      ],
    );
  }
  return NativeSheetDetailConfig(
    id: pageId,
    title: l10n.addMemory,
    discardPrompt: nativeDiscardPrompt(l10n),
    confirmActionId: nativeMemoryNewSaveId,
    confirmActionLabel: l10n.save,
    sections: [
      if (notice != null)
        NativeSheetSectionConfig(items: [_nativeMemoryNotice(pageId, notice)]),
      NativeSheetSectionConfig(
        footer: l10n.memoryEditorDescription,
        items: [
          NativeSheetItemConfig(
            id: nativeMemoryNewContentId,
            title: l10n.addMemory,
            sfSymbol: 'quote.bubble',
            kind: NativeSheetItemKind.multilineTextField,
            value: content,
            placeholder: l10n.memoryHint,
          ),
        ],
      ),
      NativeSheetSectionConfig(
        items: [
          _nativeMemoryTypeItem(l10n, id: nativeMemoryNewTypeId, type: type),
          _nativeMemoryPathItem(l10n, id: nativeMemoryNewPathId, path: path),
        ],
      ),
    ],
  );
}

/// What the Advanced row of a memory shows: its type and path.
String nativeSheetMemoryClassification(
  AppLocalizations l10n,
  ServerMemory memory,
) {
  final type = switch (memory.type) {
    ServerMemory.userType => l10n.memoryTypeUser,
    ServerMemory.contextType => l10n.memoryTypeContext,
    final other? => other,
    null => l10n.notSet,
  };
  final path = memory.path;
  return path == null || path.isEmpty ? type : '$type · $path';
}

/// The page of each memory: its text, with [advanced] its type and path,
/// each saved as it changes, then Delete.
List<NativeSheetDetailConfig> buildNativeMemoryEditDetails(
  AppLocalizations l10n,
  List<ServerMemory> memories, {
  bool advanced = false,
}) => [
  for (final memory in memories)
    buildNativeMemoryEditDetail(l10n, memory, advanced: advanced),
];

/// The page of [memory]. [content] is the text the page holds, when it is
/// not yet the memory's, and [notice] why a change to it did not go
/// through; with [canRetry], the text has a row that saves it again.
NativeSheetDetailConfig buildNativeMemoryEditDetail(
  AppLocalizations l10n,
  ServerMemory memory, {
  bool advanced = false,
  String? content,
  String? notice,
  bool canRetry = false,
}) {
  final encoded = Uri.encodeComponent(memory.id);
  final pageId = 'memory-edit:$encoded';
  return NativeSheetDetailConfig(
    id: pageId,
    title: l10n.editMemory,
    discardPrompt: nativeDiscardPrompt(l10n),
    sections: [
      if (notice != null)
        NativeSheetSectionConfig(
          items: [
            _nativeMemoryNotice(pageId, notice),
            if (canRetry && content != null)
              _nativeMemoryRetry(l10n, '$nativeMemorySaveRetryPrefix$encoded'),
          ],
        ),
      NativeSheetSectionConfig(
        footer: l10n.memoryEditorDescription,
        items: [
          NativeSheetItemConfig(
            id: 'memory-save:$encoded',
            title: l10n.editMemory,
            sfSymbol: 'quote.bubble',
            kind: NativeSheetItemKind.multilineTextField,
            value: content ?? memory.content,
            placeholder: l10n.memoryHint,
          ),
        ],
      ),
      if (advanced)
        NativeSheetSectionConfig(
          items: [
            _nativeMemoryTypeItem(
              l10n,
              id: '$nativeMemoryTypePrefix$encoded',
              type: memory.type,
            ),
            _nativeMemoryPathItem(
              l10n,
              id: '$nativeMemoryPathPrefix$encoded',
              path: memory.path,
            ),
          ],
        ),
      NativeSheetSectionConfig(
        items: [
          NativeSheetItemConfig(
            id: 'memory-delete:$encoded',
            title: l10n.deleteMemory,
            subtitle: l10n.deleteMemoryConfirm,
            sfSymbol: 'trash',
            destructive: true,
          ),
        ],
      ),
    ],
  );
}
