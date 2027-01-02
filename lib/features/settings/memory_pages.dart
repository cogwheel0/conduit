import 'dart:async';

import 'package:conduit_core/models/server_memory.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/settings_service.dart'
    show appSettingsProvider;
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/services/native_sheet_bridge.dart';
import '../../core/services/native_sheet_hydration_service.dart';
import '../../core/utils/current_localizations.dart';
import '../../core/utils/native_sheet_utils.dart';
import '../../l10n/app_localizations.dart';
import 'settings_pages.dart';

const memoryListPageId = 'memory-manage';
const _addPageId = 'memory-add';

String _editPageId(String memoryId) =>
    'memory-edit:${Uri.encodeComponent(memoryId)}';

/// What the pages of the account's memories do. A change shows in their list at once,
/// and its page closes; when the server refuses it, it is said, the list is as it was,
/// and the words are on their page again.
class MemoryPages {
  MemoryPages({required this.ref, required this.owner, required this.say});

  /// The app root's, read at each use: it can be another by then.
  final WidgetRef Function() ref;

  /// The account the pages are of.
  final Object Function() owner;
  final void Function(String message) say;

  UnsavedMemories get _unsaved => ref().read(unsavedMemoriesProvider);
  UserMemories get _memories => ref().read(userMemoriesProvider.notifier);
  SettingsSurface get _surface => ref().read(settingsSurfaceProvider);

  /// The pages open now, each with the refused words it shows.
  final _open = <String, UnsavedMemory?>{};

  /// Whether the list has been opened since Settings was.
  bool _listShown = false;

  /// The last save of each memory's words, and how many there were.
  final _saves = <String, int>{};
  int _saved = 0;

  /// The Add memory page's fields with Advanced on, kept until Done adds
  /// the memory with all three, or until the page is left without it.
  String? _newContent;
  String? _newType;
  String? _newPath;

  /// Counts the Add Memory visits: a field change queued on one that has
  /// since been left is not put into the next one's draft.
  int get visit => _visit;
  int _visit = 0;

  void _clearDraft() {
    _newContent = _newType = _newPath = null;
    _visit++;
  }

  /// Another account's pages, from now on.
  void forget() {
    closed();
    _unsaved.clear();
  }

  /// Settings closed.
  void closed() {
    _listShown = false;
    _clearDraft();
    _open.clear();
  }

  /// A page appeared. Back on the memory list, an Add Memory page left without Done
  /// is gone: the next one starts empty, as it is drawn.
  void appeared(String pageId) {
    if (pageId == memoryListPageId) {
      _listShown = true;
      _clearDraft();
      _open.clear();
    } else if (pageId == _addPageId) {
      _open[pageId] = _unsaved.adds.firstOrNull;
    } else if (_memoryIdOf(pageId) case final memoryId?) {
      _open[pageId] = _editsOf(memoryId);
    }
  }

  /// A page was left. With refused words on it, it has asked before whether they may
  /// go.
  void left(String pageId) {
    final shown = _open.remove(pageId);
    if (shown != null) _unsaved.letGo(shown);
  }

  /// The refused words of [memoryId], which may have got another id since.
  UnsavedMemory? _editsOf(String memoryId) =>
      _unsaved.edits[_memories.currentId(memoryId)];

  static String? _memoryIdOf(String pageId) =>
      pageId.startsWith('memory-edit:')
      ? Uri.decodeComponent(pageId.substring('memory-edit:'.length))
      : null;

  /// Handles a change of one of their rows. Returns whether [id] was one. It doesn't
  /// wait for the server: neither do the changes behind it.
  bool handle(String id, Object? value, {int? visit}) {
    final stale = visit != null && visit != _visit;
    switch (id) {
      case 'memory-add-content':
        if (value is String) _addTyped(value);
      case nativeMemoryAddRetryId:
        if (_unsaved.adds.firstOrNull case final words?) {
          unawaited(_add(words, instead: words));
        }
      case nativeMemoryNewContentId ||
              nativeMemoryNewTypeId ||
              nativeMemoryNewPathId ||
              nativeMemoryNewSaveId
          when stale:
        break;
      case nativeMemoryNewContentId:
        if (value is String) _newContent = value;
      case nativeMemoryNewTypeId:
        if (value is String) _newType = value;
      case nativeMemoryNewPathId:
        if (value is String) _newPath = value;
      case nativeMemoryNewSaveId:
        final before = _unsaved.adds.firstOrNull;
        final path = (_newPath ?? before?.path)?.trim() ?? '';
        _addTyped(
          _newContent ?? before?.content ?? '',
          type: _newType ?? before?.type ?? ServerMemory.userType,
          path: path.isEmpty ? null : path,
        );
      case 'memory-clear-all':
        unawaited(_clearAll());
      case _ when id.startsWith(nativeMemorySaveRetryPrefix):
        final memoryId = _decoded(id, nativeMemorySaveRetryPrefix);
        final words = _editsOf(memoryId);
        if (words != null) unawaited(_save(memoryId, words.content));
      case _ when id.startsWith('memory-save:'):
        if (value is String) {
          unawaited(_save(_decoded(id, 'memory-save:'), value));
        }
      case _ when id.startsWith('memory-delete:'):
        unawaited(_delete(_decoded(id, 'memory-delete:')));
      case _ when id.startsWith(nativeMemoryTypePrefix):
        if (value is String) {
          unawaited(
            _classify(_decoded(id, nativeMemoryTypePrefix), type: value),
          );
        }
      case _ when id.startsWith(nativeMemoryPathPrefix):
        if (value is String) {
          unawaited(
            _classify(_decoded(id, nativeMemoryPathPrefix), path: value.trim()),
          );
        }
      case _:
        return false;
    }
    return true;
  }

  static String _decoded(String id, String prefix) =>
      Uri.decodeComponent(id.substring(prefix.length));

  /// Words sent from the Add page, in place of the refused ones it showed.
  void _addTyped(String typed, {String? type, String? path}) {
    final shown = _unsaved.adds.firstOrNull;
    final content = typed.trim();
    if (content.isEmpty) {
      if (shown != null) _unsaved.letGo(shown);
      return;
    }
    unawaited(
      _add(UnsavedMemory(content, type: type, path: path), instead: shown),
    );
  }

  Future<void> _add(UnsavedMemory words, {UnsavedMemory? instead}) async {
    final listOwner = _listOwner;
    if (listOwner == null) return _drawAdd(words, _accountChanged);
    if (instead != null) _unsaved.letGo(instead);
    _open.remove(_addPageId);
    _clearDraft();
    final asked = owner();
    final refused = _refusalOf(
      _memories.add(
        words.content,
        type: words.type ?? ServerMemory.userType,
        path: words.path,
        owner: listOwner,
      ),
    );
    // First, and not once the list is drawn: the page can be another one by then.
    final closed = _surface.closeDetail(_addPageId);
    await _drawList();
    await closed;
    if (await refused == null || asked != owner()) return;
    _unsaved.adds.add(words);
    await _sayRefused((l10n) => l10n.addMemory);
  }

  Future<void> _save(String memoryId, String content) async {
    final pageId = _editPageId(memoryId);
    final listOwner = _listOwner;
    if (listOwner == null) {
      return _drawEdit(memoryId, _accountChanged, content: content);
    }
    final hadRefused =
        _unsaved.edits.remove(_memories.currentId(memoryId)) != null;
    final save = _saves[memoryId] = ++_saved;
    if (_open.containsKey(pageId)) _open[pageId] = null;
    final asked = owner();
    final refused = await _refusalOf(
      _memories.updateItem(memoryId, content, owner: listOwner),
    );
    if (asked != owner()) return;
    if (refused == null) {
      // The page no longer says why an earlier one was refused.
      if (hadRefused) await _drawEdit(memoryId, null);
      return;
    }
    final words = UnsavedMemory(content);
    if (_memoryOf(memoryId) == null) {
      // Gone meanwhile: its words can still be a memory of their own.
      _unsaved.adds.add(words);
      await _sayRefused((l10n) => l10n.editMemory);
      return;
    }
    // Saved once more meanwhile: that one says how it ended.
    final id = _memories.currentId(memoryId);
    if (_saves[memoryId] != save || (_saves[id] ?? 0) > save) return;
    _unsaved.edits[id] = words;
    if (_open.containsKey(pageId)) {
      _open[pageId] = words;
      await _drawEdit(memoryId, _refusedText, content: content, retry: true);
    } else {
      await _sayRefused((l10n) => l10n.editMemory);
    }
  }

  Future<void> _delete(String memoryId) async {
    final listOwner = _listOwner;
    if (listOwner == null) return _drawEdit(memoryId, _accountChanged);
    final asked = owner();
    final refused = _refusalOf(
      _memories.deleteItem(memoryId, owner: listOwner),
    );
    _open.remove(_editPageId(memoryId));
    final closed = _surface.closeDetail(_editPageId(memoryId));
    await _drawList();
    await closed;
    if (await refused != null && asked == owner()) {
      await _sayRefused((l10n) => l10n.deleteMemory);
    }
  }

  Future<void> _clearAll() async {
    final listOwner = _listOwner;
    if (listOwner == null) return;
    final asked = owner();
    final refused = _refusalOf(_memories.clearAll(owner: listOwner));
    await _drawList();
    if (await refused != null && asked == owner()) {
      await _sayRefused((l10n) => l10n.clearAllMemories);
    }
  }

  /// A memory's type or path, saved with the text that the server has.
  Future<void> _classify(String memoryId, {String? type, String? path}) async {
    final listOwner = _listOwner;
    if (listOwner == null) return _drawEdit(memoryId, _accountChanged);
    if (_memoryOf(memoryId) == null) {
      return _drawEdit(
        memoryId,
        currentAppLocalizations().personalizationMemoryGone,
      );
    }
    final asked = owner();
    final refused = await _refusalOf(
      _memories.updateItem(
        memoryId,
        null,
        type: type,
        path: path,
        owner: listOwner,
      ),
    );
    if (refused == null || asked != owner()) return;
    // Text whose save failed stays on the page, with its Retry.
    final words = _editsOf(memoryId)?.content;
    if (_open.containsKey(_editPageId(memoryId))) {
      await _drawEdit(
        memoryId,
        _refusedText,
        content: words,
        retry: words != null,
      );
    } else {
      await _sayRefused((l10n) => l10n.editMemory);
    }
  }

  // -- What they show ------------------------------------------------------

  String get _refusedText => currentAppLocalizations().errorMessage;
  String get _accountChanged =>
      currentAppLocalizations().personalizationMemoryAccountChanged;

  /// The account the list was drawn for, while it is the one signed in: null once
  /// nothing may be sent from its pages any more.
  MemoryOwner? get _listOwner {
    final owner = ref().read(nativeSheetHydrationServiceProvider).memoryOwner;
    return owner != null && _memories.isCurrentOwner(owner) ? owner : null;
  }

  ServerMemory? _memoryOf(String memoryId) {
    final id = _memories.currentId(memoryId);
    return ref()
        .read(userMemoriesProvider)
        .asData
        ?.value
        .where((memory) => memory.id == memoryId || memory.id == id)
        .firstOrNull;
  }

  /// Why [change] did not go through; null once it has.
  Future<Object?> _refusalOf(Future<void> change) async {
    try {
      await change;
      return null;
    } catch (error, stackTrace) {
      DebugLogger.error(
        'native-memory-action-failed',
        scope: 'native/sheet',
        error: error,
        stackTrace: stackTrace,
      );
      return error;
    }
  }

  bool get _advanced =>
      ref().read(appSettingsProvider).advancedFeaturesEnabled;

  /// The list as it is again, with the pages it leads to. An Add page that is open
  /// keeps what is typed there: the list is drawn as it appears again.
  Future<void> _drawList() async {
    if (!_listShown || _open.containsKey(_addPageId)) return;
    await ref()
        .read(nativeSheetHydrationServiceProvider)
        .hydrateDetail(memoryListPageId);
  }

  /// The page is left or gone: names what was [pressed].
  Future<void> _sayRefused(
    String Function(AppLocalizations l10n) pressed,
  ) async {
    final l10n = currentAppLocalizations();
    say(l10n.namedActionFailed(pressed(l10n)));
    await _drawList();
  }

  Future<void> _drawAdd(UnsavedMemory words, String notice) => _surface.applyDetail(
    buildNativeMemoryAddDetail(
      currentAppLocalizations(),
      advanced: _advanced && words.type != null,
      content: words.content,
      type: words.type ?? ServerMemory.userType,
      path: words.path,
      notice: notice,
    ),
  );

  Future<void> _drawEdit(
    String memoryId,
    String? notice, {
    String? content,
    bool retry = false,
  }) async {
    final memory = _memoryOf(memoryId);
    final pageId = _editPageId(memoryId);
    if (memory == null) {
      if (notice == null) return;
      // Not in the list read now, so there is nothing left to edit: the
      // page only says why.
      await _surface.applyDetailPatch(
        detailId: pageId,
        items: [
          NativeSheetItemConfig(
            id: '$pageId-notice',
            title: notice,
            sfSymbol: 'exclamationmark.triangle',
            kind: NativeSheetItemKind.info,
          ),
        ],
      );
      return;
    }
    await _surface.applyDetail(
      buildNativeMemoryEditDetail(
        currentAppLocalizations(),
        memory,
        pageOf: memoryId,
        advanced: _advanced,
        content: content,
        notice: notice,
        canRetry: retry,
      ),
    );
  }
}
