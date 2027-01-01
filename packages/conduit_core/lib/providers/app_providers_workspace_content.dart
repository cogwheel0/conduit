part of 'app_providers.dart';

/// The account, server and database a project editor opened under.
///
/// The [Folders] notifier outlives an account switch and rebuilds for the next
/// account, so reaching it says nothing about whose folder a later Save would
/// change. The editor captures this before its first await and hands it back
/// for every read and write; once the API, sign-in session or database no
/// longer match, both refuse before sending or writing anything.
@immutable
final class FolderProjectOwner {
  const FolderProjectOwner._(
    this._api,
    this._auth,
    this._ownership,
    this._database,
  );

  final ApiService _api;
  final ApiAuthSnapshot _auth;
  final OpenWebUiCacheOwnershipSnapshot _ownership;
  final AppDatabase _database;
}

// Folders provider — Drift-backed read path (CDT-RFC-001 Phase 1). Renders
// from `FoldersDao.watchFolders()`; server-confirmed mutations land in memory
// and in the database in the same call so the next emission agrees.
// `foldersFeatureEnabledProvider` is now set by the SyncEngine from
// PullResult.
@Riverpod(keepAlive: true)
class Folders extends _$Folders {
  /// As they are stored; [state] has the changes on their way as well.
  List<Folder>? _stored;

  List<Folder>? get _known => _stored ?? state.asData?.value;

  @override
  Future<List<Folder>> build() async {
    _stored = null;
    if (!ref.watch(isAuthenticatedProvider2)) {
      DebugLogger.log('skip-unauthed', scope: 'folders');
      return const [];
    }

    final db = ref.watch(appDatabaseProvider);
    if (db == null) {
      return const [];
    }

    final completer = Completer<List<Folder>>();
    final subscription = db.foldersDao.watchFolders().listen(
      (rows) {
        final stored = _stored = [for (final row in rows) folderFromRow(row)];
        final folders = _sort(_foldersAsAsked(db, stored));
        if (!completer.isCompleted) {
          completer.complete(folders);
          return;
        }
        // Every sync cycle rewrites the folders table inside a transaction
        // (replaceServerFolders), which invalidates this watcher even when
        // nothing changed. Folder is freezed (structural ==) — drop
        // value-identical emissions so the drawer's folder sections don't
        // rebuild once per background pull.
        if (const ListEquality<Object?>().equals(
          state.asData?.value,
          folders,
        )) {
          return;
        }
        if (ref.mounted) {
          state = AsyncData<List<Folder>>(folders);
        }
      },
      onError: (Object error, StackTrace stackTrace) {
        DebugLogger.error(
          'watch-failed',
          scope: 'folders',
          error: error,
          stackTrace: stackTrace,
        );
        if (!completer.isCompleted) {
          completer.complete(const <Folder>[]);
        }
      },
    );
    ref.onDispose(subscription.cancel);
    return completer.future;
  }

  Future<void> refresh({bool forceFresh = false}) async {
    await ref
        .read(syncEngineProvider.notifier)
        .requestPull(reason: 'folders-refresh');
  }

  Future<void> warmIfNeeded() async {
    await ref
        .read(syncEngineProvider.notifier)
        .requestPull(reason: 'folders-warm');
  }

  void upsertFolder(Folder folder) {
    _replaceState(
      _upsertItemById(
        _known ?? const <Folder>[],
        folder,
        idOf: (item) => item.id,
      ),
    );
    _persistFolder(folder);
  }

  /// Applies a server-confirmed folder upsert.
  void upsertFolderFromRemote(Folder folder) => upsertFolder(folder);

  void updateFolder(String id, Folder Function(Folder folder) transform) {
    final current = _known;
    final update = current == null
        ? null
        : _transformItemById(current, id, transform, idOf: (f) => f.id);
    if (update == null) {
      _persistFolderTransform(id, transform);
      _requestReconcilePull(
        action: current == null ? 'update-cold' : 'update-missing',
      );
      return;
    }
    _replaceState(update.items);
    _persistFolder(update.item);
  }

  /// Applies a server-confirmed folder update.
  void updateFolderFromRemote(
    String id,
    Folder Function(Folder folder) transform,
  ) {
    updateFolder(id, transform);
  }

  /// The signed-in account for a project editor to hold until it saves. Null
  /// when no account with a local database is signed in.
  FolderProjectOwner? captureProjectOwner() {
    final api = ref.read(apiServiceProvider);
    final database = ref.read(appDatabaseProvider);
    if (api == null || database == null) return null;
    final ownership = captureOpenWebUiCacheOwnership(ref, api: api);
    if (ownership == null) return null;
    return FolderProjectOwner._(
      api,
      api.captureAuthSnapshot(),
      ownership,
      database,
    );
  }

  /// Whether [owner] is still the signed-in account on the same database.
  bool isCurrentProjectOwner(FolderProjectOwner owner) =>
      openWebUiCacheOwnershipIsCurrent(ref, owner._ownership) &&
      identical(ref.read(appDatabaseProvider), owner._database);

  void _requireProjectOwner(FolderProjectOwner owner) {
    if (!isCurrentProjectOwner(owner)) {
      throw const FolderProjectWriteException(
        FolderProjectWriteFailure.ownerChanged,
      );
    }
  }

  /// The server's current copy of a folder, read as the account that opened
  /// the editor, for the form to refresh from. Null when the server no longer
  /// has the folder, or when this device has edits to it that are not sent yet:
  /// those win until they are pushed, as in a pull, and an older server copy
  /// must not replace them in the form. Throws [FolderProjectWriteException]
  /// when that account is not signed in any more, before the request or when
  /// the answer arrives.
  ///
  /// The server's verdict on this account's write access rides on the same
  /// answer. It is recorded on the local row either way, without touching its
  /// data, so a save that follows is judged by it and not by an older cached
  /// grant. An answer without a verdict leaves what the row says.
  ///
  /// The answer's project `data` is also kept on the row, as [refreshProjectData]
  /// does, so the cache agrees with what the form shows.
  Future<Folder?> loadProjectDetail(
    FolderProjectOwner owner,
    String folderId,
  ) => _readServerDetail(owner, folderId);

  /// A folder as this device holds it after reading the project `data` the
  /// server has for it now, for a new draft in that folder to start from.
  ///
  /// The folder list the server sends is lean and carries no `data`, so the
  /// cached copy can predate a change made in another client, or be missing
  /// altogether for a folder only just listed. The folder itself is asked, as
  /// [owner], and its `data` kept on the row (see
  /// [FoldersDao.recordServerFolderData]). A failed read, offline included,
  /// proves nothing about the defaults and leaves the cache as it is; so does a
  /// row with unsent edits, which are not overridden and need no request.
  ///
  /// Null when the folder is gone. Throws [FolderProjectWriteException] when
  /// [owner] is not the signed-in account any more, so a draft of the next
  /// account never learns this one's defaults.
  Future<Folder?> refreshProjectData(
    FolderProjectOwner owner,
    String folderId,
  ) async {
    final dao = owner._database.foldersDao;
    _requireProjectOwner(owner);
    final row = await dao.getFolder(folderId);
    if (row == null || row.deleted) return null;
    if (!row.dirty) {
      try {
        await _readServerDetail(owner, folderId);
      } on FolderProjectWriteException {
        rethrow;
      } catch (_) {
        // Offline or refused: the cached defaults stay the answer.
      }
    }
    _requireProjectOwner(owner);
    final current = await dao.getFolder(folderId);
    return current == null || current.deleted ? null : folderFromRow(current);
  }

  Future<Folder?> _readServerDetail(
    FolderProjectOwner owner,
    String folderId,
  ) async {
    _requireProjectOwner(owner);
    final database = owner._database;
    final row = await database.foldersDao.getFolder(folderId);
    if (row == null || row.deleted) return null;
    _requireProjectOwner(owner);
    final raw = await owner._api.getFolderById(
      folderId,
      authSnapshot: owner._auth,
    );
    _requireProjectOwner(owner);
    if (raw == null) return null;
    final detail = Folder.fromJson(raw);
    final writeAccess = detail.writeAccess;
    final updatedAt = raw['updated_at'];
    return ref.read(folderLocksProvider).runExclusive(folderId, () async {
      _requireProjectOwner(owner);
      final current = await database.foldersDao.getFolder(folderId);
      if (current == null || current.deleted) return null;
      if (writeAccess != null) {
        await database.foldersDao.recordWriteAccess(
          id: folderId,
          writeAccess: writeAccess,
        );
      }
      await database.foldersDao.recordServerFolderData(
        requestedFor: row,
        data: raw.containsKey('data')
            ? Value(detail.data)
            : const Value.absent(),
        serverUpdatedAt: updatedAt is int ? updatedAt : null,
      );
      return current.dirty ? null : detail;
    });
  }

  /// Whether a file the folder's project lists still exists, asked of the
  /// server as the account that opened the editor. True and false are the
  /// server's own answers (a file it reports as not found is gone, or not
  /// readable by this account). Null when nothing can be said: offline, a
  /// timeout or any other failure is not proof of deletion, and neither is an
  /// answer that arrives after that account has been replaced.
  Future<bool?> projectFileExists(
    FolderProjectOwner owner,
    String fileId,
  ) async {
    if (!isCurrentProjectOwner(owner)) return null;
    bool? exists;
    try {
      await owner._api.getFileInfo(fileId, authSnapshot: owner._auth);
      exists = true;
    } on DioException catch (error) {
      if (error.response?.statusCode == 404) exists = false;
    } catch (_) {}
    return isCurrentProjectOwner(owner) ? exists : null;
  }

  /// Saves edited project defaults. Each argument that is not null replaces
  /// that one key of the folder's `data`; every other key is left as stored
  /// and the queued request carries only the edited keys. An empty [modelIds]
  /// clears the saved models (`null`, which the web client also treats as
  /// "no default" where an empty list would select no model).
  ///
  /// The write is local and durable first, so it also works offline; the
  /// outbox sends it. Under the folder lock the owner is checked again and the
  /// folder's access is judged on its current row, so a grant downgraded or a
  /// folder removed since the editor opened is refused rather than written.
  Future<void> saveProjectDefaults(
    FolderProjectOwner owner,
    String folderId, {
    List<Object?>? files,
    List<Object?>? modelIds,
    String? systemPrompt,
  }) async {
    final patch = <String, dynamic>{
      'files': ?files,
      if (modelIds != null) 'model_ids': modelIds.isEmpty ? null : modelIds,
      'system_prompt': ?systemPrompt,
    };
    if (patch.isEmpty) return;
    _requireProjectOwner(owner);
    final database = owner._database;
    await ref.read(folderLocksProvider).runExclusive(folderId, () async {
      _requireProjectOwner(owner);
      await database.foldersDao.patchFolderDataWithOutbox(
        id: folderId,
        dataPatch: patch,
      );
    });
    if (!isCurrentProjectOwner(owner)) return;
    unawaited(
      ref
          .read(syncEngineProvider.notifier)
          .drainNowForDatabase(database)
          .catchError((Object _) {}),
    );
  }

  /// Keeps the user's choice to open or close [folderId] in the sidebar on
  /// the server, as the web client does, so it is there on the next launch
  /// and in other clients.
  ///
  /// The write is local and durable first, so it also works offline; the
  /// outbox sends it. It does not wait for the folder lock, which a push of
  /// the previous tap holds until its request ends: the latest tap is saved at
  /// once, and sent after it. A folder shared with this account, or not on the
  /// server yet, keeps its state on this device only (see
  /// [FoldersDao.setFolderExpandedWithOutbox]). A write that fails is logged
  /// and rethrown, so a caller that was told the choice is kept can trust it;
  /// the folder still opens and closes here.
  Future<void> saveFolderExpanded(String folderId, bool isExpanded) async {
    final database = ref.read(appDatabaseProvider);
    if (database == null) return;
    final bool queued;
    try {
      queued = await database.foldersDao.setFolderExpandedWithOutbox(
        id: folderId,
        isExpanded: isExpanded,
      );
    } catch (error, stackTrace) {
      DebugLogger.error(
        'expanded-save-failed',
        scope: 'folders',
        error: error,
        stackTrace: stackTrace,
        data: {'id': folderId},
      );
      rethrow;
    }
    if (!queued || !ref.mounted) return;
    unawaited(
      ref
          .read(syncEngineProvider.notifier)
          .drainNowForDatabase(database)
          .catchError((Object _) {}),
    );
  }

  /// The user opened or closed [folderId] in the sidebar: every sidebar on
  /// screen follows at once ([expandedFoldersProvider]), and the choice is
  /// kept as [saveFolderExpanded] keeps it. A folder not in the loaded list
  /// is refused; nothing waits for the list, so the sidebar follows a tap at
  /// once.
  Future<void> setFolderExpanded(String folderId, bool isExpanded) async {
    _requireFoldersAvailable();
    final known = state.asData?.value;
    if (known != null && !known.any((f) => f.id == folderId)) {
      throw const FolderActionException(FolderActionFailure.notFound);
    }
    final expanded = ref.read(expandedFoldersProvider.notifier);
    expanded.set({...ref.read(expandedFoldersProvider), folderId: isExpanded});
    await saveFolderExpanded(folderId, isExpanded);
  }

  Future<bool> renameFolder(String id, String name) =>
      editFolder(id, name: name);

  /// Gives a folder the account owns another [name] or [icon] (an alias of
  /// [normalizeFolderIconAlias], or empty for none). Returns false, sending
  /// nothing, when it has the trimmed name and the icon.
  ///
  /// Throws [FolderActionException] before sending anything when it cannot be
  /// done, and when only the server knows that the name is taken; any other
  /// refusal from there is rethrown as it came.
  Future<bool> editFolder(String id, {String? name, String? icon}) async {
    final trimmed = name?.trim();
    if (trimmed != null && trimmed.isEmpty) {
      throw const FolderActionException(FolderActionFailure.emptyName);
    }
    return _changeFolders((account, folders) async {
      final folder = _ownFolder(folders, id);
      // One it has is not sent: it would undo what another device changed since.
      final newName = trimmed == folder.name ? null : trimmed;
      final had = normalizeFolderIconAlias(folder.meta?['icon']?.toString());
      final newIcon = icon == (had ?? '') ? null : icon;
      if (newName == null && newIcon == null) return false;
      if (newName != null) {
        _refuseTakenName(
          folders,
          name: newName,
          parentId: folder.parentId,
          except: id,
        );
      }
      Folder edited(Folder current) => current.copyWith(
        name: newName ?? current.name,
        meta: newIcon == null
            ? current.meta
            : {...?current.meta, 'icon': newIcon},
      );
      await _changeAtOnce(account, _FolderChange.of(id, 'name', edited), () async {
        await account.send(
          (api) => api.updateFolder(
            id,
            name: newName,
            meta: newIcon == null ? null : edited(folder).meta,
          ),
        );
        await _storeConfirmed(
          account,
          id,
          edited,
          name: Value.absentIfNull(newName),
          icon: newIcon,
        );
      });
      return true;
    });
  }

  /// Moves a folder the account owns into [parentId], another of its own
  /// folders, or to the top level when null. Returns false, sending nothing,
  /// when it is there already.
  ///
  /// Open WebUI refuses a move into the folder itself or a subfolder, into a
  /// folder shared with the account, and next to a folder of the same name;
  /// each is refused here with [FolderActionException] before anything is
  /// sent.
  Future<bool> moveFolder(String id, String? parentId) async {
    final target = parentId == null || parentId.isEmpty ? null : parentId;
    return _changeFolders((account, folders) async {
      final folder = _ownFolder(folders, id);
      final current = folder.parentId == null || folder.parentId!.isEmpty
          ? null
          : folder.parentId;
      if (current == target) return false;
      if (target != null) {
        final parent = folders.where((f) => f.id == target).firstOrNull;
        if (parent == null) {
          throw const FolderActionException(FolderActionFailure.notFound);
        }
        if (parent.shared) {
          throw const FolderActionException(FolderActionFailure.notOwner);
        }
        if (folderSubtree(folders, id).contains(target)) {
          throw const FolderActionException(FolderActionFailure.intoItself);
        }
      }
      _refuseTakenName(
        folders,
        name: folder.name,
        parentId: target,
        except: id,
      );
      Folder moved(Folder current) => current.copyWith(parentId: target);
      await _changeAtOnce(account, _FolderChange.of(id, 'parent', moved), () async {
        await account.send((api) => api.updateFolderParent(id, target));
        await _storeConfirmed(account, id, moved, parentId: Value(target));
      });
      return true;
    });
  }

  /// An edit or move the server took: shown at once, and stored over the
  /// row as it is when the answer arrives, under the folder's lock. The list
  /// here can lag the database, and writing its copy back would drop what
  /// was stored meanwhile (an unsent project edit's dirty mark).
  Future<void> _storeConfirmed(
    OpenWebUiAccountHold account,
    String id,
    Folder Function(Folder folder) shown, {
    Value<String> name = const Value.absent(),
    Value<String?> parentId = const Value.absent(),
    String? icon,
  }) async {
    if (account.isCurrent) {
      final current = _known;
      final update = current == null
          ? null
          : _transformItemById(current, id, shown, idOf: (f) => f.id);
      if (update != null) _replaceState(update.items);
    }
    await account.store(
      (db) => folderLocksOf(db).runExclusive(id, () async {
        if (!account.mayStore) return;
        await db.foldersDao.recordServerEdit(
          id,
          name: name,
          parentId: parentId,
          icon: icon,
        );
      }),
    );
    if (account.isCurrent) refreshConversationsCache(ref, includeFolders: true);
  }

  /// Deletes a folder the account owns and its subfolders on the server,
  /// keeping the chats and notes in them (`delete_contents=false`; Open
  /// WebUI's default would delete them all), then here: the folders leave this
  /// device, and every chat in them leaves the folder, loaded or not, open or
  /// not.
  ///
  /// Open WebUI moves those chats without touching their `updated_at`, so
  /// no pull rewrites them, and a chat still naming the folder would be
  /// moved back into it by its next push.
  ///
  /// Throws [FolderActionException] before sending anything when it cannot be
  /// done.
  Future<void> deleteFolder(String id) => _changeFolders((
    account,
    folders,
  ) async {
    _ownFolder(folders, id);
    final container = ref.container;
    final subtree = <String>{};
    await _changeAtOnce(account, _FolderChange.delete(id, subtree), () async {
      // The server deletes what is in the folder as it has it, so not by what
      // is only shown. Worked out before the request: a pull that lands while
      // it is out already drops the subfolders from the list.
      subtree.addAll(
        folderSubtree(
          container.read(foldersProvider.notifier)._known ?? folders,
          id,
        ),
      );
      await account.send(
        (api) => api.deleteFolderRaw(id, deleteContents: false),
      );
      await _removeFolderTree(account, subtree);
    });
    if (account.isCurrent) refreshConversationsCache(ref, includeFolders: true);
  });

  /// Makes a folder named [name] on the server, at the top level or in
  /// [parentId], and lists it here.
  ///
  /// Throws [OpenWebUiAccountChangedException] when the account changed
  /// meanwhile: the next one does not list the folder.
  /// Throws [FolderActionException] when the server has one of that name there.
  Future<Folder> createFolder(String name, {String? parentId}) {
    final container = ref.container;
    return OpenWebUiAccountHold.during(
      container,
      (account) => container
          .read(foldersBeingMadeProvider.notifier)
          ._during(account, name, parentId, (wasListed) async {
            final created = await _tellTaken(
              account,
              container,
              account.send(
                (api) => api.createFolder(name: name, parentId: parentId),
              ),
            );
            final folder = Folder.fromJson(Map<String, dynamic>.from(created));
            account.require();
            try {
              await _listed(container);
            } catch (_) {
              // The folder is made: the refresh below reads the list again.
            }
            account.require();
            // Listed already, it can have been changed since, or deleted.
            if (!wasListed()) {
              container
                  .read(foldersProvider.notifier)
                  .upsertFolderFromRemote(folder);
            }
            refreshConversationsCache(container, includeFolders: true);
            return folder;
          }),
    );
  }

  /// Shows [change] in the list at once and makes it with [make], after those
  /// asked for before of the same part of the folder; a delete after every move,
  /// which can take a folder out of it or into it. Refused, or without an
  /// answer, it shows no longer.
  Future<void> _changeAtOnce(
    OpenWebUiAccountHold account,
    _FolderChange change,
    Future<void> Function() make,
  ) async {
    final container = ref.container;
    final db = account.database;
    final changes = db == null ? null : _folderChanges[db] ??= [];
    void show({required bool tell}) {
      if (!_isInCharge(container, db)) return;
      final folders = container.read(foldersProvider.notifier);
      if (folders._known case final known?) folders._replaceState(known);
      if (tell) container.read(foldersShownOtherwiseProvider.notifier)._count();
    }

    final before = [
      for (final other in changes ?? const <_FolderChange>[])
        if (other.id == change.id && other.part == change.part ||
            change.part == 'folder' && other.part == 'parent')
          other.answered.future,
    ];
    changes?.add(change);
    show(tell: true);
    try {
      if (before.isNotEmpty) {
        await Future.wait(before);
        account.require();
      }
      await make();
      changes?.remove(change);
      show(tell: false);
    } on Object {
      changes?.remove(change);
      show(tell: true);
      rethrow;
    } finally {
      change.answered.complete();
    }
  }

  /// Runs [change] of the signed-in account's folders for that account
  /// ([OpenWebUiAccountHold]). Without a client the folders are away too, so it
  /// waits for the one on its way.
  Future<T> _changeFolders<T>(
    Future<T> Function(OpenWebUiAccountHold account, List<Folder> folders)
    change,
  ) async {
    // This notifier's own [ref] ends when the client comes back.
    final container = ref.container;
    if (openWebUiAccountGone(container)) _requireFoldersAvailable();
    return OpenWebUiAccountHold.during(container, (account) async {
      while (true) {
        _requireFoldersAvailable();
        final folders = await _listed(container);
        account.require();
        if (container.read(apiServiceProvider) != null) {
          return _tellTaken(account, container, change(account, folders));
        }
        // The client went while they were read, and its folders with it.
        await account.send((_) async {});
        account.require();
      }
    });
  }

  /// [change], with the server's refusal of a name as the one from here. The
  /// folder that has it came from elsewhere and is not listed yet: the list is
  /// read again, or the next try would be sent and refused as well.
  static Future<T> _tellTaken<T>(
    OpenWebUiAccountHold account,
    ProviderContainer container,
    Future<T> change,
  ) async {
    try {
      return await change;
    } on DioException catch (error) {
      final said = error.response?.data;
      if (error.response?.statusCode != 400 ||
          said is! Map ||
          !'${said['detail']}'.contains('Folder already exists')) {
        rethrow;
      }
      if (account.isCurrent) {
        refreshConversationsCache(container, includeFolders: true);
      }
      throw const FolderActionException(FolderActionFailure.nameTaken);
    }
  }

  /// The folders, listened to while they are read: a read cut off by a rebuild
  /// ends only for a provider somebody listens to.
  static Future<List<Folder>> _listed(ProviderContainer container) async {
    final listening = container.listen(foldersProvider, (_, _) {});
    try {
      return await container.read(foldersProvider.future);
    } finally {
      listening.close();
    }
  }

  void _requireFoldersAvailable() {
    if (ref.read(apiServiceProvider) == null ||
        !ref.read(foldersAvailableProvider)) {
      throw const FolderActionException(FolderActionFailure.unavailable);
    }
  }

  static Folder _ownFolder(List<Folder> folders, String id) {
    final folder = folders.where((f) => f.id == id).firstOrNull;
    if (folder == null) {
      throw const FolderActionException(FolderActionFailure.notFound);
    }
    if (folder.shared) {
      throw const FolderActionException(FolderActionFailure.notOwner);
    }
    return folder;
  }

  /// Whether another folder beside folder [id] has [name], as far as the list
  /// knows: a form can say so before it goes.
  bool nameIsTaken(String id, String name) {
    final folders = state.asData?.value ?? const <Folder>[];
    final folder = folders.where((f) => f.id == id).firstOrNull;
    return folder != null &&
        folder.name != name.trim() &&
        _isTaken(
          folders,
          name: name.trim(),
          parentId: folder.parentId,
          except: id,
        );
  }

  static void _refuseTakenName(
    List<Folder> folders, {
    required String name,
    required String? parentId,
    required String except,
  }) {
    if (_isTaken(folders, name: name, parentId: parentId, except: except)) {
      throw const FolderActionException(FolderActionFailure.nameTaken);
    }
  }

  /// Open WebUI keeps one folder of a name (in any case) per parent, and
  /// answers a second with a bare 400.
  static bool _isTaken(
    List<Folder> folders, {
    required String name,
    required String? parentId,
    required String except,
  }) {
    // The server lists a top-level folder with a null or an empty parent.
    String? parentOf(String? id) => id == null || id.isEmpty ? null : id;
    final lower = name.toLowerCase();
    final parent = parentOf(parentId);
    return folders.any(
      (f) =>
          f.id != except &&
          !f.shared &&
          parentOf(f.parentId) == parent &&
          f.name.toLowerCase() == lower,
    );
  }

  void removeFolder(String id) {
    final current = _known;
    if (current != null) {
      final removal = _removeItemById(current, id, idOf: (f) => f.id);
      if (removal.didRemove) {
        _replaceState(removal.items);
      }
    }
    final db = ref.read(appDatabaseProvider);
    if (db == null) return;
    unawaited(
      db.foldersDao.hardDelete(id).catchError((
        Object error,
        StackTrace stackTrace,
      ) {
        DebugLogger.error(
          'row-delete-failed',
          scope: 'folders',
          error: error,
          stackTrace: stackTrace,
          data: {'id': id},
        );
      }),
    );
  }

  /// Applies a server-confirmed folder deletion.
  void removeFolderFromRemote(String id) => removeFolder(id);

  Future<void> _removeFolderTree(
    OpenWebUiAccountHold account,
    Set<String> subtree,
  ) async {
    if (account.isCurrent) _showWithoutFolders(subtree);
    await account.store((db) async {
      final locks = chatLocksOf(db);
      // Before the first write: a late copy of a chat or of the folder list
      // can land between any two.
      db.foldersDao.noteDeletedHere(subtree);
      for (final folderId in subtree) {
        if (!account.mayStore) return;
        await db.foldersDao.hardDelete(folderId);
        for (final chat in await db.chatsDao.getChatsInFolder(folderId)) {
          await locks.runExclusive(chat.id, () async {
            if (!account.mayStore) return;
            // Read again under the lock: the chat may have been moved to a
            // folder that stays while this waited for it.
            final row = await db.chatsDao.getChat(chat.id);
            if (row == null || !subtree.contains(row.folderId)) return;
            db.chatsDao.noteFolderSetHere(chat.id, null);
            await db.chatsDao.updateEnvelope(
              chat.id,
              folderId: const Value<String?>(null),
            );
          });
        }
      }
    });
  }

  void _showWithoutFolders(Set<String> subtree) {
    final folders = _known ?? const <Folder>[];
    final kept = folders.where((f) => !subtree.contains(f.id)).toList();
    if (kept.length != folders.length) _replaceState(kept);
    // An open chat writes its own copy back to the list and the database
    // with each message action, so each copy leaves the folder too: the
    // app's, and each chat scope's. Only this account's chats: an
    // on-device or LibreChat chat may share the id.
    final reads = <T Function<T>(ProviderListenable<T>)>[
      ref.read,
      for (final scope in ref.read(chatSessionRegistryProvider).scopes)
        if (!scope.isDisposed) scope.container.read,
    ];
    for (final read in reads) {
      final open = read(activeConversationProvider);
      if (open == null ||
          !subtree.contains(open.folderId) ||
          !conversationUsesOpenWebUiStorage(open)) {
        continue;
      }
      read(activeConversationProvider.notifier).set(
        inheritNativeHermesConversationProvenance(
          open,
          open.copyWith(folderId: null),
        ),
      );
    }
  }

  void _persistFolder(Folder folder) {
    final db = ref.read(appDatabaseProvider);
    if (db == null) return;
    unawaited(
      db.foldersDao.upsertServerFolder(_rawFolder(folder)).catchError((
        Object error,
        StackTrace stackTrace,
      ) {
        DebugLogger.error(
          'row-upsert-failed',
          scope: 'folders',
          error: error,
          stackTrace: stackTrace,
          data: {'id': folder.id},
        );
      }),
    );
  }

  void _persistFolderTransform(
    String id,
    Folder Function(Folder folder) transform,
  ) {
    final db = ref.read(appDatabaseProvider);
    if (db == null) return;
    unawaited(
      (() async {
        final row = await db.foldersDao.getFolder(id);
        if (row == null) return;
        await db.foldersDao.upsertServerFolder(
          _rawFolder(transform(folderFromRow(row))),
        );
      })().catchError((Object error, StackTrace stackTrace) {
        DebugLogger.error(
          'row-transform-failed',
          scope: 'folders',
          error: error,
          stackTrace: stackTrace,
          data: {'id': id},
        );
      }),
    );
  }

  void _requestReconcilePull({required String action}) {
    _submitReconcilePull(
      ref,
      reason: 'folders-reconcile',
      scope: 'folders',
      action: action,
    );
  }

  /// `FoldersDao.upsertServerFolder`-shaped raw map (timestamps as server
  /// epoch seconds; everything else rides in rawExtra verbatim).
  static Map<String, dynamic> _rawFolder(Folder folder) {
    final raw = folder.toJson();
    final createdAt = folder.createdAt;
    final updatedAt = folder.updatedAt;
    raw['created_at'] = createdAt == null ? 0 : _epochSecondsOf(createdAt);
    raw['updated_at'] = updatedAt == null ? 0 : _epochSecondsOf(updatedAt);
    return raw;
  }

  List<Folder> _sort(List<Folder> input) {
    final sorted = [...input];
    sorted.sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
    return List<Folder>.unmodifiable(sorted);
  }

  void _replaceState(List<Folder> folders) {
    _stored = folders;
    state = AsyncData<List<Folder>>(
      _sort(_foldersAsAsked(ref.read(appDatabaseProvider), folders)),
    );
  }
}

// Files provider
@Riverpod(keepAlive: true)
class UserFiles extends _$UserFiles with HeldForAccount<List<FileInfo>> {
  int _loadGeneration = 0;

  @override
  Future<List<FileInfo>> build() async {
    startForAccount();
    if (!ref.watch(isAuthenticatedProvider2)) {
      DebugLogger.log('skip-unauthed', scope: 'files');
      return const [];
    }
    final api = ref.watch(apiServiceProvider);
    if (api == null) return const [];
    return _load(api);
  }

  Future<void> refresh() async {
    if (!ref.read(isAuthenticatedProvider2)) {
      state = const AsyncData<List<FileInfo>>([]);
      return;
    }
    final api = ref.read(apiServiceProvider);
    if (api == null) {
      state = const AsyncData<List<FileInfo>>([]);
      return;
    }
    final isTheirs = stillHeldForNow();
    final result = await AsyncValue.guard(() => _load(api));
    if (isTheirs()) state = result;
  }

  void upsert(FileInfo file) {
    if (!state.hasValue) {
      return;
    }

    final current = state.requireValue;
    final updated = _upsertItemById(current, file, idOf: (item) => item.id);
    _replaceState(updated);
  }

  void remove(String id) {
    final current = state.asData?.value;
    if (current == null) return;
    final removal = _removeItemById(current, id, idOf: (file) => file.id);
    _replaceState(removal.items);
  }

  Future<List<FileInfo>> _load(ApiService api) async {
    try {
      final loadGeneration = ++_loadGeneration;
      final isTheirs = stillHeldForNow();
      final firstPage = await api.getUserFilesPage(page: 1);
      final initialFiles = _sort(firstPage.items);

      final shouldLoadMore =
          firstPage.isPaginated &&
          firstPage.items.isNotEmpty &&
          (firstPage.total == null ||
              firstPage.items.length < firstPage.total!);

      if (shouldLoadMore) {
        unawaited(
          Future<void>.delayed(Duration.zero, () {
            return _loadRemainingPages(
              api,
              isCurrent: () => isTheirs() && _loadGeneration == loadGeneration,
              initialFiles: initialFiles,
              total: firstPage.total,
            );
          }),
        );
      }

      return initialFiles;
    } catch (error, stackTrace) {
      DebugLogger.error(
        'files-failed',
        scope: 'files',
        error: error,
        stackTrace: stackTrace,
      );
      rethrow;
    }
  }

  List<FileInfo> _sort(List<FileInfo> input) {
    final sorted = [...input];
    sorted.sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
    return List<FileInfo>.unmodifiable(sorted);
  }

  void _replaceState(List<FileInfo> files) {
    state = AsyncData<List<FileInfo>>(_sort(files));
  }

  Future<void> _loadRemainingPages(
    ApiService api, {
    required bool Function() isCurrent,
    required List<FileInfo> initialFiles,
    required int? total,
  }) async {
    if (!isCurrent()) {
      return;
    }

    var page = 2;
    var totalCount = total;
    var loadedFiles = initialFiles;

    try {
      while (true) {
        final pageResult = await api.getUserFilesPage(page: page);
        if (!isCurrent()) {
          return;
        }
        if (pageResult.items.isEmpty) {
          return;
        }

        loadedFiles = _mergeFiles(loadedFiles, pageResult.items);
        totalCount ??= pageResult.total;

        final currentFiles = state.asData?.value ?? initialFiles;
        _replaceState(_mergeFiles(currentFiles, pageResult.items));

        if (!pageResult.isPaginated) {
          return;
        }
        if (totalCount != null && loadedFiles.length >= totalCount) {
          return;
        }

        page += 1;
      }
    } catch (error, stackTrace) {
      if (!isCurrent()) {
        return;
      }
      DebugLogger.error(
        'files-page-load-failed',
        scope: 'files',
        error: error,
        stackTrace: stackTrace,
        data: {'page': page},
      );
    }
  }

  List<FileInfo> _mergeFiles(
    List<FileInfo> current,
    Iterable<FileInfo> incoming,
  ) {
    final merged = <String, FileInfo>{
      for (final file in current) file.id: file,
    };
    for (final file in incoming) {
      merged[file.id] = file;
    }
    return merged.values.toList(growable: false);
  }
}

@riverpod
Future<List<FileInfo>> searchUserFiles(Ref ref, String query) async {
  if (!ref.watch(isAuthenticatedProvider2)) {
    return const [];
  }

  final api = ref.watch(apiServiceProvider);
  if (api == null) {
    return const [];
  }

  final trimmedQuery = query.trim();
  if (trimmedQuery.isEmpty) {
    return const [];
  }

  try {
    const pageSize = 100;
    final files = <FileInfo>[];
    var offset = 0;

    while (true) {
      final page = await api.searchFiles(
        query: trimmedQuery,
        limit: pageSize,
        offset: offset,
      );
      if (page.isEmpty) {
        break;
      }

      files.addAll(page);
      if (page.length < pageSize) {
        break;
      }

      offset += page.length;
    }

    final deduped = <String, FileInfo>{for (final file in files) file.id: file};
    final sorted = deduped.values.toList(growable: false)
      ..sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
    return List<FileInfo>.unmodifiable(sorted);
  } catch (error, stackTrace) {
    DebugLogger.error(
      'files-search-failed',
      scope: 'files/search',
      error: error,
      stackTrace: stackTrace,
      data: {'query': trimmedQuery},
    );
    rethrow;
  }
}

// File content provider
@riverpod
Future<String> fileContent(Ref ref, String fileId) async {
  // Protected: require authentication
  if (!ref.read(isAuthenticatedProvider2)) {
    DebugLogger.log('skip-unauthed', scope: 'files/content');
    throw Exception('Not authenticated');
  }
  final api = ref.watch(apiServiceProvider);
  if (api == null) throw Exception('No API service available');

  try {
    return await api.getFileContent(fileId);
  } catch (e) {
    DebugLogger.error(
      'file-content-failed',
      scope: 'files',
      error: e,
      data: {'fileId': fileId},
    );
    throw Exception('Failed to load file content: $e');
  }
}

// Knowledge Base providers
@Riverpod(keepAlive: true)
class KnowledgeBases extends _$KnowledgeBases
    with HeldForAccount<List<KnowledgeBase>> {
  @override
  Future<List<KnowledgeBase>> build() async {
    startForAccount();
    if (!ref.watch(isAuthenticatedProvider2)) {
      DebugLogger.log('skip-unauthed', scope: 'knowledge');
      return const [];
    }
    final api = ref.watch(apiServiceProvider);
    if (api == null) return const [];
    return _load(api);
  }

  Future<void> refresh() async {
    if (!ref.read(isAuthenticatedProvider2)) {
      state = const AsyncData<List<KnowledgeBase>>([]);
      return;
    }
    final api = ref.read(apiServiceProvider);
    if (api == null) {
      state = const AsyncData<List<KnowledgeBase>>([]);
      return;
    }
    final isTheirs = stillHeldForNow();
    final result = await AsyncValue.guard(() => _load(api));
    if (isTheirs()) state = result;
  }

  void upsert(KnowledgeBase knowledgeBase) {
    final current = state.asData?.value ?? const <KnowledgeBase>[];
    final updated = _upsertItemById(
      current,
      knowledgeBase,
      idOf: (item) => item.id,
    );
    _replaceState(updated);
  }

  void remove(String id) {
    final current = state.asData?.value;
    if (current == null) return;
    final removal = _removeItemById(
      current,
      id,
      idOf: (knowledgeBase) => knowledgeBase.id,
    );
    _replaceState(removal.items);
  }

  Future<List<KnowledgeBase>> _load(ApiService api) async {
    try {
      final knowledgeBases = await api.getKnowledgeBases();
      return _sort(knowledgeBases);
    } catch (e, stackTrace) {
      DebugLogger.error(
        'knowledge-bases-failed',
        scope: 'knowledge',
        error: e,
        stackTrace: stackTrace,
      );
      return const [];
    }
  }

  List<KnowledgeBase> _sort(List<KnowledgeBase> input) {
    final sorted = [...input];
    sorted.sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
    return List<KnowledgeBase>.unmodifiable(sorted);
  }

  void _replaceState(List<KnowledgeBase> knowledgeBases) {
    state = AsyncData<List<KnowledgeBase>>(_sort(knowledgeBases));
  }
}

@riverpod
Future<List<KnowledgeBaseItem>> knowledgeBaseItems(Ref ref, String kbId) async {
  // Protected: require authentication
  if (!ref.read(isAuthenticatedProvider2)) {
    DebugLogger.log('skip-unauthed', scope: 'knowledge/items');
    return [];
  }
  final api = ref.watch(apiServiceProvider);
  if (api == null) return [];

  try {
    return await api.getKnowledgeBaseItems(kbId);
  } catch (e) {
    DebugLogger.error('knowledge-items-failed', scope: 'knowledge', error: e);
    return [];
  }
}

// Audio providers
@Riverpod(keepAlive: true)
Future<List<String>> availableVoices(Ref ref) async {
  // Protected: require authentication
  if (!ref.read(isAuthenticatedProvider2)) {
    DebugLogger.log('skip-unauthed', scope: 'voices');
    return [];
  }
  final config = await ref.watch(backendConfigProvider.future);
  if (config == null) return [];

  return config.ttsVoices
      .map((voice) => voice.name.isNotEmpty ? voice.name : voice.id)
      .where((name) => name.isNotEmpty)
      .toList(growable: false);
}

// Image Generation providers
@Riverpod(keepAlive: true)
Future<List<Map<String, dynamic>>> imageModels(Ref ref) async {
  final api = ref.watch(apiServiceProvider);
  if (api == null) return [];

  try {
    return await api.getImageModels();
  } catch (e) {
    DebugLogger.error('image-models-failed', scope: 'image-models', error: e);
    return [];
  }
}
