import 'package:conduit/shared/utils/server_said_text.dart';

import 'dart:async';

import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit_core/features/librechat/models/librechat_capabilities.dart';
import 'package:conduit_core/features/librechat/models/librechat_prompts.dart';
import 'package:conduit_core/features/librechat/providers/librechat_memories_providers.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart';
import 'package:conduit_core/providers/refused_drafts.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart'
    show PrimaryAccountKind, primaryAccountKindProvider;
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/services/native_sheet_bridge.dart';
import '../../../core/utils/native_sheet_utils.dart';
import '../settings_page_module.dart';
import '../settings_pages.dart';

/// Id of the page with the LibreChat account's memories, which the root's
/// Personalization row opens while LibreChat is in charge.
const libreChatMemoriesPageId = nativeLibreChatPersonalizationActionId;

/// Id of the page adding a memory.
const libreChatMemoryNewPageId = 'librechat-memory-new';

/// Prefix of the page of one memory; its key follows, URI-encoded.
const libreChatMemoryPagePrefix = 'librechat-memory:';

/// Row ids of a memory page: `librechat.<field>:<page id>`.
String libreChatMemoryRowId(String field, String pageId) =>
    'librechat.$field:$pageId';

/// The memory switch of the memories page.
const libreChatMemoriesEnabledId = 'librechat.enabled';

/// The row that reads the memories again after a failed read.
const libreChatMemoriesRetryId = 'librechat.retry';

/// What the memories page shows: the switch, the budget, the memories.
/// [capabilities] and [state] are null until they are read; a read that
/// failed leaves them null with a [notice], and the page offers Retry.
@visibleForTesting
NativeSheetDetailConfig buildLibreChatMemoriesPage(
  AppLocalizations l10n, {
  required LibreChatMemoryState? state,
  required LibreChatCapabilities? capabilities,
  String? notice,
}) {
  final memories = state?.memories;
  final limit = memories?.tokenLimit;
  return NativeSheetDetailConfig(
    id: libreChatMemoriesPageId,
    title: l10n.personalization,
    announcement: notice,
    sections: [
      if (notice != null)
        NativeSheetSectionConfig(
          items: [
            NativeSheetItemConfig(
              id: '$libreChatMemoriesPageId-notice',
              title: notice,
              sfSymbol: 'exclamationmark.triangle',
              kind: NativeSheetItemKind.info,
            ),
          ],
        ),
      // This server's interface keeps no memories, or not for this role.
      if (capabilities != null && !capabilities.memories)
        NativeSheetSectionConfig(
          items: [
            NativeSheetItemConfig(
              id: '$libreChatMemoriesPageId-unavailable',
              title: l10n.nativeSheetOptionUnavailable,
              sfSymbol: 'exclamationmark.triangle',
              kind: NativeSheetItemKind.info,
            ),
          ],
        )
      else if (state == null || capabilities == null)
        NativeSheetSectionConfig(
          items: [
            // Not read yet; or the read failed, as the notice says.
            if (notice == null)
              buildNativeLoadingItem(l10n)
            else
              NativeSheetItemConfig(
                id: libreChatMemoriesRetryId,
                title: l10n.retry,
                sfSymbol: 'arrow.clockwise',
                accent: true,
              ),
          ],
        )
      else ...[
        NativeSheetSectionConfig(
          footer: state.enabled
              ? l10n.memoryEnabledDescription
              : l10n.memoryDisabledDescription,
          items: [
            NativeSheetItemConfig(
              id: libreChatMemoriesEnabledId,
              title: l10n.memoryTitle,
              subtitle: capabilities.memoryActions.toggle
                  ? null
                  : state.enabled
                  ? l10n.enabled
                  : l10n.disabled,
              sfSymbol: 'bookmark',
              // The server decides whether this account may switch it.
              kind: capabilities.memoryActions.toggle
                  ? NativeSheetItemKind.toggle
                  : NativeSheetItemKind.info,
              value: state.enabled,
            ),
          ],
        ),
        NativeSheetSectionConfig(
          title: l10n.manageMemories,
          footer: limit == null
              ? l10n.savedMemoriesCount(memories!.memories.length)
              : l10n.libreChatMemoryUsage(memories!.totalTokens, limit),
          items: [
            if (capabilities.memoryActions.create)
              NativeSheetItemConfig(
                id: libreChatMemoryNewPageId,
                title: l10n.addMemory,
                subtitle: l10n.manageMemoriesDescription,
                sfSymbol: 'plus.circle',
                accent: true,
              ),
            if (memories.memories.isEmpty)
              NativeSheetItemConfig(
                id: '$libreChatMemoriesPageId-empty',
                title: l10n.noMemoriesSaved,
                sfSymbol: 'note.text',
                kind: NativeSheetItemKind.info,
              )
            else
              for (final memory in memories.memories)
                NativeSheetItemConfig(
                  id: _memoryPageId(memory.key),
                  title: memory.key,
                  subtitle: truncateNativeSheetMemory(memory.value),
                  sfSymbol: 'quote.bubble',
                  // Without leave to change memories, a row only reads.
                  kind: capabilities.memoryActions.edit
                      ? NativeSheetItemKind.navigation
                      : NativeSheetItemKind.info,
                ),
          ],
        ),
      ],
    ],
  );
}

String _memoryPageId(String key) =>
    '$libreChatMemoryPagePrefix${Uri.encodeComponent(key)}';

/// A memory's page, or the page adding one when [memory] is null: its key
/// and text wait as a draft until Done.
@visibleForTesting
NativeSheetDetailConfig buildLibreChatMemoryPage(
  AppLocalizations l10n, {
  required String pageId,
  required LibreChatMemory? memory,
  required ({String key, String value}) draft,
  required bool canDelete,
  String? notice,
}) {
  String row(String field) => libreChatMemoryRowId(field, pageId);
  return NativeSheetDetailConfig(
    id: pageId,
    title: memory == null ? l10n.addMemory : l10n.editMemory,
    confirmActionId: row('save'),
    confirmActionLabel: l10n.save,
    discardPrompt: nativeDiscardPrompt(l10n),
    announcement: notice,
    sections: [
      if (notice != null)
        NativeSheetSectionConfig(
          items: [
            NativeSheetItemConfig(
              id: row('notice'),
              title: notice,
              sfSymbol: 'exclamationmark.triangle',
              kind: NativeSheetItemKind.info,
            ),
          ],
        ),
      NativeSheetSectionConfig(
        footer: l10n.libreChatMemoryKeyHint,
        items: [
          NativeSheetItemConfig(
            id: row('key'),
            title: l10n.libreChatMemoryKeyLabel,
            sfSymbol: 'tag',
            kind: NativeSheetItemKind.textField,
            value: draft.key,
            placeholder: l10n.libreChatMemoryKeyLabel,
          ),
        ],
      ),
      NativeSheetSectionConfig(
        footer: l10n.memoryEditorDescription,
        items: [
          NativeSheetItemConfig(
            id: row('value'),
            title: memory == null ? l10n.addMemory : l10n.editMemory,
            sfSymbol: 'quote.bubble',
            kind: NativeSheetItemKind.multilineTextField,
            value: draft.value,
            placeholder: l10n.memoryHint,
          ),
        ],
      ),
      if (memory != null && canDelete)
        NativeSheetSectionConfig(
          items: [
            NativeSheetItemConfig(
              id: row('delete'),
              title: l10n.deleteMemory,
              sfSymbol: 'trash',
              destructive: true,
              confirmMessage: l10n.deleteMemoryConfirm,
            ),
          ],
        ),
    ],
  );
}

/// What was typed for the memory [original], or for one that is added, and why it was
/// refused.
typedef _Unsaved = ({
  String? original,
  ({String key, String value}) draft,
  String reason,
});

/// The LibreChat account's memories: the page listing them, each memory's
/// page, and the page adding one. Every change goes to the account the list
/// was opened for, and is read back from its server.
class LibreChatMemorySettingsPages extends SettingsPageModule {
  LibreChatMemorySettingsPages(this._ref);

  final Ref _ref;

  /// The account the list was read for.
  String? _accountId;

  /// What the server lets this account do with memories; null until read.
  LibreChatCapabilities? _capabilities;
  final Map<String, ({String key, String value})> _drafts = {};
  final Map<String, String> _notices = {};

  /// What was typed on a page and refused once that had closed, with the reason:
  /// the page has it again when it is opened next, or the one that adds a memory where
  /// this one is gone by then.
  var _unsaved = _nothingUnsaved();
  String? _unsavedOf;

  static RefusedDrafts<String, _Unsaved> _nothingUnsaved() => RefusedDrafts();
  String? _listNotice;

  SettingsSurface get _surface => _ref.read(settingsSurfaceProvider);
  LibreChatMemoriesController get _memories =>
      _ref.read(libreChatMemoriesProvider.notifier);

  /// The memories as last read. Looking does not read them: a server that
  /// keeps none for this account is never asked.
  LibreChatMemoryState? get _state =>
      _ref.read(libreChatMemoriesProvider.exists)
      ? _ref.read(libreChatMemoriesProvider).asData?.value
      : null;

  LibreChatMemory? _memory(String pageId) {
    if (!_sameAccount || !pageId.startsWith(libreChatMemoryPagePrefix)) {
      return null;
    }
    final key = Uri.decodeComponent(
      pageId.substring(libreChatMemoryPagePrefix.length),
    );
    return _state?.memories.memories
        .where((memory) => memory.key == key)
        .firstOrNull;
  }

  /// Counts the times the list was drawn afresh: a memory page's answer
  /// arriving after that belongs to a visit since left.
  int _session = 0;

  /// Whether the account the list was read for is still the one in charge:
  /// still LibreChat's active account, with LibreChat, not Open WebUI, the
  /// primary account.
  bool get _sameAccount => ownsLibreChatMemories(
    openedFor: _accountId,
    active: _ref.read(activeLibreChatAccountProvider)?.id,
    primary:
        _ref.read(primaryAccountKindProvider) == PrimaryAccountKind.libreChat,
  );

  @override
  bool ownsPage(String detailId) =>
      detailId == libreChatMemoriesPageId ||
      detailId == libreChatMemoryNewPageId ||
      detailId.startsWith(libreChatMemoryPagePrefix);

  @override
  Future<void> hydrate(String detailId, AppLocalizations l10n) async {
    if (detailId == libreChatMemoriesPageId) {
      await _hydrateList(l10n);
      return;
    }
    final memory = _memory(detailId);
    if (_sameAccount && !_drafts.containsKey(detailId)) {
      bool isThisPages(_Unsaved unsaved) {
        final original = unsaved.original;
        final page = original == null ? null : _memoryPageId(original);
        return page == detailId ||
            detailId == libreChatMemoryNewPageId &&
                (page == null || _memory(page) == null);
      }

      if (_unsaved.take(isThisPages) case final unsaved?) {
        _drafts[detailId] = unsaved.draft;
        _notices[detailId] = unsaved.reason;
      }
    }
    final draft = _drafts.putIfAbsent(
      detailId,
      () => (key: memory?.key ?? '', value: memory?.value ?? ''),
    );
    await _applyPage(l10n, detailId, memory, draft);
  }

  Future<void> _hydrateList(AppLocalizations l10n) async {
    _drafts.clear();
    _notices.clear();
    final session = ++_session;
    _capabilities = null;
    _accountId =
        _ref.read(primaryAccountKindProvider) == PrimaryAccountKind.libreChat
        ? _ref.read(activeLibreChatAccountProvider)?.id
        : null;
    if (_unsavedOf != _accountId) {
      _unsaved = _nothingUnsaved();
      _unsavedOf = _accountId;
    }
    await _applyList(l10n);
    if (session != _session || !_sameAccount) return;
    LibreChatMemoryState? state;
    // Listened to while they load, so they rebuild as what they watch
    // arrives rather than leave a read waiting on a replaced build.
    final capabilities = _ref.listen(libreChatCapabilitiesProvider, (_, _) {});
    ProviderSubscription<Object?>? memories;
    try {
      const patience = Duration(seconds: 15);
      final allowed = await _ref
          .read(libreChatCapabilitiesProvider.future)
          .timeout(patience);
      if (session != _session) return;
      if (!_sameAccount) {
        await _applyList(l10n);
        return;
      }
      _capabilities = allowed;
      // Without leave to read memories the server refuses the list, so it
      // is not asked; the page says memories are not available.
      if (allowed.memories) {
        memories = _ref.listen(libreChatMemoriesProvider, (_, _) {});
        state = await _ref
            .read(libreChatMemoriesProvider.future)
            .timeout(patience);
      }
    } catch (error, stackTrace) {
      if (session != _session) return;
      if (!_sameAccount) return _applyList(l10n);
      DebugLogger.error(
        'librechat-memories-load-failed',
        scope: 'settings/librechat',
        error: error,
        stackTrace: stackTrace,
      );
      _listNotice = l10n.errorMessage;
    } finally {
      capabilities.close();
      memories?.close();
    }
    if (session != _session) return;
    if (!_sameAccount) return _applyList(l10n);
    await _surface.applyDetail(
      buildLibreChatMemoriesPage(
        l10n,
        state: state,
        capabilities: _capabilities,
        notice: _listNotice,
      ),
      detailSheets: [
        buildNativeLoadingDetail(
          l10n: l10n,
          id: libreChatMemoryNewPageId,
          title: l10n.addMemory,
        ),
        for (final memory in state?.memories.memories ?? const [])
          buildNativeLoadingDetail(
            l10n: l10n,
            id: _memoryPageId(memory.key),
            title: l10n.editMemory,
          ),
      ],
    );
    _listNotice = null;
  }

  Future<void> _applyList(AppLocalizations l10n) {
    final current = _sameAccount;
    return _surface.applyDetail(
      buildLibreChatMemoriesPage(
        l10n,
        state: current ? _state : null,
        capabilities: current ? _capabilities : null,
        notice: current
            ? _listNotice
            : l10n.personalizationMemoryAccountChanged,
      ),
    );
  }

  Future<void> _applyPage(
    AppLocalizations l10n,
    String pageId,
    LibreChatMemory? memory,
    ({String key, String value}) draft,
  ) => _surface.applyDetail(
    buildLibreChatMemoryPage(
      l10n,
      pageId: pageId,
      memory: memory,
      draft: draft,
      canDelete: _capabilities?.memoryActions.edit ?? false,
      notice: _notices[pageId],
    ),
  );

  @override
  Future<bool> handleChange(
    String id,
    Object? value,
    AppLocalizations l10n,
  ) async {
    if (id == libreChatMemoriesEnabledId) {
      // Not awaited: Settings hands over the next press once this is done.
      if (value is bool) unawaited(_setEnabled(l10n, value));
      return true;
    }
    if (id == libreChatMemoriesRetryId) {
      // Read again away from the row queue, so a slow server holds up no
      // other row of Settings.
      unawaited(_retry(l10n));
      return true;
    }
    if (!id.startsWith('librechat.')) return false;
    final separator = id.indexOf(':');
    if (separator < 0) return true;
    final field = id.substring('librechat.'.length, separator);
    final pageId = id.substring(separator + 1);
    // A row of a page already closed (a second Done on its way) does
    // nothing.
    final draft = _drafts[pageId];
    if (draft == null) return true;
    if ((field == 'save' || field == 'delete') && !_sameAccount) {
      _notices[pageId] = l10n.personalizationMemoryAccountChanged;
      await _applyPage(l10n, pageId, null, draft);
      return true;
    }
    final memory = _memory(pageId);
    switch (field) {
      case 'key' when value is String:
        _drafts[pageId] = (key: value, value: draft.value);
      case 'value' when value is String:
        _drafts[pageId] = (key: draft.key, value: value);
      case 'save':
        await _save(l10n, pageId, memory, draft);
      case 'delete'
          when memory != null && _capabilities?.memoryActions.edit == true:
        unawaited(_delete(l10n, pageId, memory.key));
    }
    return true;
  }

  Future<void> _setEnabled(AppLocalizations l10n, bool enabled) async {
    if (_capabilities?.memoryActions.toggle != true) return;
    if (!_sameAccount) return _applyList(l10n);
    final session = _session;
    final saved = _memories.setEnabled(enabled);
    saved.ignore();
    _listNotice = null;
    await _applyList(l10n);
    try {
      if (!await saved) return;
    } catch (error) {
      if (session != _session) return;
      _listNotice = libreChatRefusalSentence(
        l10n,
        l10n.artifactSaveFailed,
        error,
        aMessage: false,
      );
    }
    if (session != _session) return;
    await _applyList(l10n);
    _listNotice = null;
  }

  Future<void> _save(
    AppLocalizations l10n,
    String pageId,
    LibreChatMemory? memory,
    ({String key, String value}) draft,
  ) async {
    final rights = _capabilities?.memoryActions;
    if (pageId == libreChatMemoryNewPageId) {
      if (rights?.create != true) return;
    } else if (memory == null || rights?.edit != true) {
      // A missing row must never turn an edit into a create.
      return;
    }
    final edit = LibreChatMemoryDraft(
      originalKey: memory?.key,
      key: draft.key,
      value: draft.value,
    );
    if (edit.missingKey) {
      _notices[pageId] = l10n.libreChatMemoryKeyRequired;
      await _applyPage(l10n, pageId, memory, draft);
      return;
    }
    // Under a key that is taken it is another thing than the memory that has it.
    final shown = _ref.read(libreChatMemoriesProvider).value?.memories;
    final keep = shown?.canSave(edit) ?? false
        ? _unsaved.ask(edit.originalKey ?? edit.key, becomes: edit.key)
        : _unsaved.ask(edit.originalKey ?? '+${edit.key}');
    // An empty value goes to the server too, which says whether it takes it.
    unawaited(
      _sent(
        l10n,
        pageId,
        _memories.save(
          originalKey: edit.originalKey,
          key: edit.key,
          value: edit.value,
        ),
        keep,
        otherwise: l10n.artifactSaveFailed,
        typed: (original: edit.originalKey, draft: draft),
      ),
    );
  }

  /// The memory and its page are gone at once; refused, it is in the list again.
  Future<void> _delete(AppLocalizations l10n, String pageId, String key) =>
      _sent(
        l10n,
        pageId,
        _memories.delete(key),
        _unsaved.ask(key),
        otherwise: l10n.deleteRefused(key),
      );

  /// Closes the page while the change it asked for is [sent]. Refused, the list is
  /// as it was, the reason is told, and what was [typed] is on the page again.
  Future<void> _sent(
    AppLocalizations l10n,
    String pageId,
    Future<void> sent,
    bool Function(_Unsaved unsaved) keep, {
    required String otherwise,
    ({String? original, ({String key, String value}) draft})? typed,
  }) async {
    final account = _accountId;
    // The list may have been opened for another account since.
    bool stillIn() => _sameAccount && _accountId == account;
    sent.ignore();
    _drafts.remove(pageId);
    _notices.remove(pageId);
    await _surface.closeDetail(pageId);
    try {
      await sent;
    } catch (error) {
      if (!stillIn()) return;
      final reason = libreChatRefusalSentence(
        l10n,
        otherwise,
        error,
        aMessage: false,
      );
      if (typed case (:final original, :final draft)) {
        keep((original: original, draft: draft, reason: reason));
      }
      await _applyList(l10n);
      await _surface.say(l10n, reason, isError: true, whileMeant: stillIn);
    }
  }

  /// Reads the memories again after a failed read, then the list.
  Future<void> _retry(AppLocalizations l10n) async {
    if (_ref.read(libreChatCapabilitiesProvider).hasError) {
      _ref.invalidate(libreChatCapabilitiesProvider);
    }
    _ref.invalidate(libreChatMemoriesProvider);
    try {
      await _hydrateList(l10n);
    } catch (error, stackTrace) {
      DebugLogger.error(
        'librechat-memories-retry-failed',
        scope: 'settings/librechat',
        error: error,
        stackTrace: stackTrace,
      );
    }
  }
}
