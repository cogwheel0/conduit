import 'dart:async';
import 'dart:io' show File;
import 'dart:typed_data';

import 'package:collection/collection.dart' show ListEquality;
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/composer_drafts_dao.dart'
    show ComposerDraftsDao;
import 'package:conduit_core/database/database_manager.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/chat/attachments/attachment_routing.dart'
    show AttachmentDestination;
import 'package:conduit_core/features/chat/composer/composer_draft_context.dart';
import 'package:conduit_core/features/chat/composer/composer_draft_store.dart';
import 'package:conduit_core/features/chat/composer/stored_composer_item.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart'
    show libreChatDatabaseProvider;
import 'package:conduit_core/providers/backend_mode_providers.dart'
    show PrimaryAccountKind, primaryAccountKindProvider;
import 'package:conduit_core/services/share_staging_cleanup.dart';
import 'package:conduit_core/services/stored_file_names.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:drift/drift.dart' show TableUpdateQuery;
import 'package:riverpod/misc.dart' show ProviderListenable;
import 'package:riverpod/riverpod.dart';
import 'package:uuid/uuid.dart';

import 'account_scope.dart';
import 'composer_wire.dart';
import 'draft_mentions.dart';

/// A save under way, for [account]: the [names] of the copies that it is about
/// to store, and of those [free] for it though no draft names them.
typedef _Save = ({AccountScope account, Set<String> names, Set<String> free});

final _storeProvider = Provider.autoDispose
    .family<ComposerDraftStore, AppDatabase>(composerDraftStoreOf);

/// Of a save on its way, what its draft held as it began, or was given by another
/// save since: anything else in it came back with a message, and stays.
final class SeenInDraft {
  SeenInDraft._(ComposerDraftContext draft)
    : _store = draft.store!,
      _scope = draft.scope,
      _chatId = draft.chatId {
    _looked = _look()..ignore();
  }

  final ComposerDraftStore _store;
  final String _scope;
  final String _chatId;
  final _items = <String>{};
  List<String> _before = const [];

  /// Asked of the storage before anything that the save writes, which need not wait
  /// for it: that comes after.
  late final Future<void> _looked;

  Future<void> _look() async {
    _before = await _store.itemsThere(_scope, _chatId);
    // What was picked in its words is theirs: it stays as it is by the write.
    _items.addAll(DraftMentions.without(_before));
  }
}

/// What the windows' unsent messages hold beside their words, stored with
/// their drafts, and the copies of their files. The phone's own interface does
/// this itself (the core's `DraftItems`), so its host has none of these.
///
/// A copy goes when no stored draft names it and nobody is about to name it
/// ([sweep]). That is looked at whenever a stored item goes or changes, for
/// whatever reason, and when the account does: nothing that deletes a chat, a
/// draft or an account's storage has to say so.
final class DraftItemsService {
  DraftItemsService(this._container) {
    for (final provider in <ProviderListenable<AppDatabase?>>[
      appDatabaseProvider,
      libreChatDatabaseProvider,
      directLocalDatabaseProvider,
    ]) {
      StreamSubscription<void>? rows;
      _watches
        ..add(
          _container.listen(provider, (_, database) {
            unawaited(rows?.cancel());
            rows = database
                ?.tableUpdates(TableUpdateQuery.onTable(database.composerItems))
                .listen((_) => _look());
            _look();
          }, fireImmediately: true).close,
        )
        ..add(() => unawaited(rows?.cancel()));
    }
    _watches
      ..add(
        _container.listen(accountSwitchCountProvider, (_, _) => _look()).close,
      )
      ..add(DatabaseManager.deletions.listen((_) => _look()).cancel);
  }

  final ProviderContainer _container;
  final _watches = <void Function()>[];
  bool _disposed = false;

  /// The copies being written.
  final _making = <String>{};

  /// The copies that no draft has named yet, each with the account it was made
  /// under: only a window of that one can name it.
  final _made = <String, AccountScope>{};

  final _saving = <_Save>[];

  final _seen = <SeenInDraft>[];

  /// The copies that a draft was given while a sweep read who names them.
  final _named = <String>{};

  void dispose() {
    _disposed = true;
    for (final close in _watches) {
      close();
    }
  }

  /// The open databases that hold drafts, a parked account's too.
  List<AppDatabase> get _open => [
    ?_container.read(appDatabaseProvider),
    ?_container.read(libreChatDatabaseProvider),
    _container.read(directLocalDatabaseProvider),
  ];

  /// Those whose drafts the account in charge has: its own, and this
  /// computer's, which are nobody's.
  List<AppDatabase> get _inCharge => [
    ?ofAccount,
    _container.read(directLocalDatabaseProvider),
  ];

  /// The storage of the account in charge.
  AppDatabase? get ofAccount => storageOfAccount(_container);

  static AppDatabase? storageOfAccount(ProviderContainer container) =>
      container.read(
        container.read(primaryAccountKindProvider) ==
                PrimaryAccountKind.libreChat
            ? libreChatDatabaseProvider
            : appDatabaseProvider,
      );

  /// [Draft.keptIn]: an id that is stored with the drafts in [database], and goes with
  /// them. Null where it can't be read, as while that is closed.
  static Future<String?> idOf(AppDatabase? database) async {
    const key = 'stored_drafts_id';
    try {
      return await database?.transaction(() async {
        final there = await database.syncMetaDao.getValue(key);
        if (there != null) return there;
        final id = const Uuid().v4();
        await database.syncMetaDao.setValue(key, id);
        return id;
      });
    } on Object catch (error) {
      DebugLogger.warning(
        'stored-drafts-id-unread',
        scope: 'daemon/drafts',
        data: {'errorType': error.runtimeType.toString()},
      );
      return null;
    }
  }

  /// [text] is [draft]'s from now on, with what was [picked] in it
  /// ([DraftMentions.encode]). All else beside it stays, as it is at the moment of
  /// the write: not all that changes it waits for its turn. A message that never
  /// went out is left for the next read, too: [ComposerDraftStore.readItems] would
  /// put it into the words that go here. [wordsFor], the model they are for goes
  /// along ([ComposerDraftStore.saveModel]): neither stands there without the other.
  /// So it is with what [along] writes.
  Future<void> saveWords(
    ComposerDraftContext draft,
    String text,
    String? picked, {
    List<String> returned = const [],
    ({StoredComposerModel? model})? wordsFor,
    Future<void> Function(ComposerDraftsDao drafts)? along,
  }) {
    final ComposerDraftContext(:scope, :chatId) = draft;
    final database = _open.firstWhere(
      (database) =>
          identical(_container.read(_storeProvider(database)), draft.store),
    );
    return draft.store!.inTurn(
      () => database.transaction(() async {
        if (returned.isNotEmpty) {
          await draft.store!.hasReturned(
            scope,
            chatId,
            returned,
            atOnce: true,
          );
        }
        final items = database.composerItemsDao;
        final there = await items.read(scope, chatId);
        var beside = DraftMentions.without(there);
        final own = beside;
        if (wordsFor != null) {
          beside = ComposerDraftStore.withModel(
            beside,
            wordsFor.model,
            picked: false,
          );
        }
        if (picked != null ||
            own.length != there.length ||
            !const ListEquality<String>().equals(own, beside)) {
          await items.replace(scope, chatId, [...beside, ?picked]);
        }
        await database.composerDraftsDao.saveDraft(
          scope: scope,
          chatId: chatId,
          content: text,
          updatedAt: DateTime.now().millisecondsSinceEpoch,
        );
        await along?.call(database.composerDraftsDao);
      }),
    );
  }

  /// The copies that the drafts in [databases] name, in whatever version's way.
  static Future<Set<String>> _namedIn(List<AppDatabase> databases) async => {
    for (final database in databases)
      for (final payload in await database.composerItemsDao.everyPayload())
        ?StoredComposerItem.keptName(payload),
  };

  bool _isAwaited(String name) =>
      _making.contains(name) ||
      _saving.any((save) => save.names.contains(name)) ||
      (_made[name]?.isSameAccount ?? false);

  /// What a draft holds that is [stored] so.
  static List<DraftItemDto> told(List<String> stored) {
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

  /// [draft] holds exactly [items] from now on. A copy that is not this account's
  /// is not named. The answer is [items] as they are stored: null for a deleted
  /// chat's, which holds nothing. Nothing is written when [atWrite] throws.
  /// [seen]: from [beforeSave], where the save began before this.
  Future<List<String>?> save(
    ComposerDraftContext draft,
    List<DraftItemDto> items, {
    required void Function() atWrite,
    SeenInDraft? seen,
  }) async {
    final save = _begin(items);
    final own = seen == null ? _seeing(draft) : null;
    List<String>? stored;
    try {
      return stored = await _save(
        draft,
        items,
        save,
        seen ?? own!,
        atWrite: atWrite,
      );
    } finally {
      _seen.remove(own);
      _saving.removeWhere((other) => identical(other.names, save.names));
      if (stored == null) _look();
    }
  }

  /// Whatever lets go of the copies in [items] until the save is over, as another
  /// window can, they stay, and are free for it.
  _Save _begin(List<DraftItemDto> items) {
    final names = {for (final item in items) ?item.file?.kept};
    final save = (
      account: AccountScope.capture(_container),
      names: names,
      free: {
        for (final MapEntry(:key, :value) in _made.entries)
          if (value.isSameAccount) key,
        for (final other in _saving)
          if (other.account.isSameAccount) ...other.free.where(names.contains),
      },
    );
    _saving.add(save);
    return save;
  }

  SeenInDraft _seeing(ComposerDraftContext draft) {
    final seen = SeenInDraft._(draft);
    _seen.add(seen);
    return seen;
  }

  /// Runs [work], which waits its turn to [save] these [items] in [draft].
  Future<T> beforeSave<T>(
    ComposerDraftContext draft,
    List<DraftItemDto> items,
    Future<T> Function(SeenInDraft seen) work,
  ) async {
    final save = _begin(items);
    final seen = _seeing(draft);
    void end() {
      _seen.remove(seen);
      _saving.removeWhere((other) => identical(other.names, save.names));
    }

    try {
      final result = await work(seen);
      end();
      return result;
    } on Object {
      end();
      // It may never have come to the save.
      _look();
      rethrow;
    }
  }

  Future<List<String>?> _save(
    ComposerDraftContext draft,
    List<DraftItemDto> items,
    _Save save,
    SeenInDraft seen, {
    required void Function() atWrite,
  }) async {
    final store = draft.store!;
    await seen._looked;
    final before = seen._before;
    Set<String> had() => {
      for (final payload in seen._items) ?StoredComposerItem.keptName(payload),
    };
    final known = {...had(), ...await _namedIn(_inCharge), ...save.free};
    final after = [
      for (final item in items) ?_stored(item, known)?.encode(),
      // Those a later version of the app stored: no window has seen them.
      for (final payload in DraftMentions.without(before))
        if (StoredComposerItem.decode(payload) == null) payload,
    ];
    atWrite();
    final gone = had();
    for (final other in _seen) {
      if (other._scope == draft.scope && other._chatId == draft.chatId) {
        other._items.addAll(after);
      }
    }
    if (!await store.saveItems(
      draft.scope,
      draft.chatId,
      after,
      seen: seen._items,
    )) {
      return null;
    }
    final names = {
      for (final payload in after) ?StoredComposerItem.keptName(payload),
    };
    for (final other in _saving) {
      // Another account can be in charge by now: what this one let go of is not
      // that one's.
      if (!save.account.isSameAccount || !other.account.isSameAccount) continue;
      other.free.addAll(gone.difference(names).where(other.names.contains));
    }
    // A sweep can have read this draft before, and the one a file comes from
    // after.
    _named.addAll(names);
    // Not before they are stored: nobody would need them meanwhile.
    _made.removeWhere((name, _) => names.contains(name));
    return after;
  }

  static StoredComposerItem? _stored(DraftItemDto item, Set<String> known) {
    if (item.context case final context?) {
      return StoredComposerContext(contextFromDto(context));
    }
    final file = item.file;
    if (file == null) return null;
    final kept = known.contains(file.kept) ? file.kept : null;
    // Neither here nor on a server: it is stored as gone, so that the next
    // start says so.
    final gone = kept == null && file.fileId == null;
    return StoredComposerFile(
      name: file.name,
      size: file.size,
      kept: kept,
      fileId: file.fileId,
      destination: AttachmentDestination.values.asNameMap()[file.destination],
      account: file.account,
      failed: file.failed || gone,
      error: file.error,
    );
  }

  /// Keeps a copy of [bytes], a file called [name], for a draft of the account
  /// in charge, and gives the copy's name.
  Future<String> keep(String name, Stream<List<int>> bytes) async {
    final account = AccountScope.capture(_container);
    String? making;
    final String? kept;
    try {
      kept = await keepBytes(
        name,
        bytes,
        begins: (own) {
          _making.add(making = own);
        },
      );
      if (kept != null) _made[kept] = account;
    } finally {
      _making.remove(making);
    }
    if (kept == null) {
      throw const RpcError(
        code: ConduitErrorCodes.unsupported,
        debugMessage: 'no copies are kept here',
      );
    }
    if (!account.isSameAccount) {
      await sweep();
      throw const RpcError(
        code: ConduitErrorCodes.sessionExpired,
        debugMessage: 'the account changed',
      );
    }
    return kept;
  }

  /// The copy that [draft] names [name].
  Future<Uint8List> bytes(ComposerDraftContext draft, String name) async {
    final stored = await draft.store?.show(draft.scope, draft.chatId);
    if (stored != null &&
        stored.unsent.items.any((payload) => StoredComposerItem.keptName(payload) == name)) {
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
  Future<void> letGo(Iterable<String> names) async {
    var any = false;
    for (final name in names) {
      any |= _made.remove(name) != null;
    }
    if (any) await sweep();
  }

  void _look() {
    if (!_disposed) unawaited(outsideTransaction(sweep));
  }

  Future<void> _sweeps = Future<void>.value();
  Future<void>? _next;

  /// Deletes every copy that no draft or upload of any account names, and that
  /// is not awaited by one: what an earlier run left, too. Asked for again
  /// before it begins, it is done once.
  Future<void> sweep() => _next ??= _sweeps = _sweeps.then((_) {
    _next = null;
    return _disposed ? null : _sweep();
  });

  Future<void> _sweep() async {
    try {
      _named.clear();
      // Most often they say it all, and no closed storage has to be read.
      final needed = await _namedIn(_open).onError((_, _) => const {});
      await sweepStagedFiles(
        // All that is there is this service's.
        runBegan: DateTime.now().add(const Duration(days: 1)),
        inUse: (path) {
          final name = File(path).uri.pathSegments.last;
          return _isAwaited(name) ||
              needed.contains(name) ||
              _named.contains(name);
        },
        storedNames: _container.read(storedFileNamesProvider),
      );
    } on Object catch (error) {
      // As its storage closes, or the disk fails: the next one takes them.
      DebugLogger.warning(
        'draft-files-not-deleted',
        scope: 'daemon/drafts',
        data: {'errorType': error.runtimeType.toString()},
      );
    }
  }
}
