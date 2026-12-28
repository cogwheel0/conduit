import 'dart:async';
import 'dart:typed_data';

import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/database_manager.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/chat/attachments/attachment_routing.dart'
    show AttachmentDestination;
import 'package:conduit_core/features/chat/composer/composer_draft_context.dart';
import 'package:conduit_core/features/chat/composer/stored_composer_item.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart'
    show libreChatDatabaseProvider;
import 'package:conduit_core/services/share_staging_cleanup.dart';
import 'package:conduit_core/services/stored_file_names.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:riverpod/riverpod.dart';

import 'account_scope.dart';
import 'composer_wire.dart';

/// What the windows' unsent messages hold beside their words, stored with
/// their drafts, and the copies of their files. The phone's own interface does
/// this itself (the core's `DraftItems`), so its host has none of these.
///
/// A copy belongs to the draft that names it, and goes with it: when that is
/// saved without it, or its chat is deleted, or its account signs out.
final class DraftItemsService {
  DraftItemsService(this._container) {
    _deletions = DatabaseManager.deletions.listen((_) => unawaited(sweep()));
  }

  final ProviderContainer _container;
  late final StreamSubscription<void> _deletions;
  final _began = DateTime.now();

  /// The copies made in this run that no draft has named yet, each with the
  /// account it was made under.
  final _made = <String, AccountScope>{};

  /// The copies that drafts named in this run.
  final _named = <String>{};

  void dispose() => unawaited(_deletions.cancel());

  /// The databases that hold drafts of the account in charge.
  List<AppDatabase> get _inCharge => [
    ?_container.read(appDatabaseProvider),
    ?_container.read(libreChatDatabaseProvider),
    ?_container.read(directLocalDatabaseProvider),
  ];

  /// The copies that any draft of the account in charge names.
  Future<Set<String>> _inDrafts() async => {
    for (final database in _inCharge)
      for (final payload in await database.composerItemsDao.everyPayload())
        ?_keptIn(payload),
  };

  static String? _keptIn(String payload) =>
      switch (StoredComposerItem.decode(payload)) {
        StoredComposerFile(:final kept) => kept,
        _ => null,
      };

  /// Null from a draft that is kept nowhere.
  Future<List<DraftItemDto>?> read(ComposerDraftContext draft) async {
    final stored = await draft.store?.readItems(draft.scope, draft.chatId);
    if (stored == null) return null;
    _named.addAll([for (final payload in stored) ?_keptIn(payload)]);
    return [
      for (final payload in stored)
        ?switch (StoredComposerItem.decode(payload)) {
          final StoredComposerFile file => DraftItemDto(
            file: DraftFileDto(
              name: file.name,
              size: file.size,
              kept: file.kept,
              fileId: file.fileId,
              destination: file.destination?.name,
              account: file.account,
              failed: file.failed,
              error: file.error,
            ),
          ),
          StoredComposerContext(:final attachment) => DraftItemDto(
            context: contextToDto(attachment),
          ),
          null => null,
        },
    ];
  }

  /// [draft] holds exactly [items] from now on. A copy that is not this
  /// account's is not named.
  Future<void> save(
    ComposerDraftContext draft,
    List<DraftItemDto> items,
  ) async {
    final store = draft.store!;
    final before = await store.readItems(draft.scope, draft.chatId);
    final known = {
      ...await _inDrafts(),
      for (final MapEntry(:key, :value) in _made.entries)
        if (value.isCurrent) key,
    };
    final after = [
      for (final item in items) ?_stored(item, known)?.encode(),
      // Those a later version of the app stored: no window has seen them.
      for (final payload in before)
        if (StoredComposerItem.decode(payload) == null) payload,
    ];
    final names = {for (final payload in after) ?_keptIn(payload)};
    await store.saveItems(draft.scope, draft.chatId, after);
    // Not before: a sweep meanwhile would find it named and not stored.
    _named.addAll(names);
    _made.removeWhere((name, _) => names.contains(name));
    await _drop({for (final payload in before) ?_keptIn(payload), ...names});
  }

  static StoredComposerItem? _stored(DraftItemDto item, Set<String> known) {
    if (item.context case final context?) {
      return StoredComposerContext(contextFromDto(context));
    }
    final file = item.file;
    if (file == null) return null;
    final kept = known.contains(file.kept) ? file.kept : null;
    if (kept == null && file.fileId == null) return null;
    return StoredComposerFile(
      name: file.name,
      size: file.size,
      kept: kept,
      fileId: file.fileId,
      destination: AttachmentDestination.values.asNameMap()[file.destination],
      account: file.account,
      failed: file.failed,
      error: file.error,
    );
  }

  /// Keeps a copy of [bytes], a file called [name], for a draft of the account
  /// in charge, and gives the copy's name.
  Future<String> keep(String name, Stream<List<int>> bytes) async {
    final account = AccountScope.capture(_container);
    final kept = await keepBytes(name, bytes);
    if (kept == null) {
      throw const RpcError(
        code: ConduitErrorCodes.unsupported,
        debugMessage: 'no copies are kept here',
      );
    }
    _made[kept] = account;
    if (!account.isCurrent) {
      await letGo([kept]);
      throw const RpcError(
        code: ConduitErrorCodes.sessionExpired,
        debugMessage: 'the account changed',
      );
    }
    return kept;
  }

  /// The copy that [draft] names [name].
  Future<Uint8List> bytes(ComposerDraftContext draft, String name) async {
    final stored = await draft.store?.readItems(draft.scope, draft.chatId);
    if (stored != null && stored.any((payload) => _keptIn(payload) == name)) {
      final file = await keptFile(name);
      if (file != null && await file.exists()) return file.readAsBytes();
    }
    throw const RpcError(
      code: ConduitErrorCodes.notFound,
      debugMessage: 'no such file in this draft',
    );
  }

  /// `files.releaseHeld`, of copies that no draft has named: the window took
  /// their files out before it knew the names. Others are none of its [names].
  Future<void> letGo(Iterable<String> names) =>
      _drop({...names.where((name) => _made.remove(name) != null)});

  /// Deletes the copies [names] that no draft needs any more.
  Future<void> _drop(Set<String> names) async {
    if (names.isEmpty) return;
    try {
      final needed = await _inDrafts();
      for (final name in names.difference(needed)) {
        final file = await keptFile(name);
        if (file != null && await file.exists()) await file.delete();
      }
    } on Object catch (error) {
      // The next start's sweep takes them.
      DebugLogger.warning(
        'draft-files-not-deleted',
        scope: 'daemon/drafts',
        data: {'errorType': error.runtimeType.toString()},
      );
    }
  }

  /// Deletes the copies that no draft or upload of any account names: what an
  /// earlier run left, a deleted chat's, and those of an account signed out.
  Future<void> sweep() => sweepStagedFiles(
    runBegan: _began,
    named: _named,
    storedNames: _container.read(storedFileNamesProvider),
  );
}
