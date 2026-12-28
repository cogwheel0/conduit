import 'package:collection/collection.dart';

import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/outbox_update_edits.dart';
import 'package:conduit_core/sync/outbox_drainer.dart'
    show OutboxDeferralException;
import 'package:conduit_core/sync/sync_api_client.dart';

/// Makes a folder on the server, or takes the account's own of that [name] in
/// [parentId]: Open WebUI makes no second one (400 "Folder already exists",
/// whatever the case). It is there from another device, or from an earlier try
/// whose answer was lost.
///
/// What that folder has stays. [data] and [meta] are sent only where it has
/// nothing under a key.
Future<Map<String, dynamic>> createFolderOrTakeOwn(
  SyncApiClient client,
  AppDatabase db, {
  required String name,
  required String? parentId,
  Map<String, dynamic>? data,
  Map<String, dynamic>? meta,
}) async {
  try {
    return await client.createFolder(
      name: name,
      parentId: parentId,
      data: data,
      meta: meta,
    );
  } on SyncTerminalException catch (refused) {
    if (refused.statusCode != 400) rethrow;
    final (folders, _) = await client.getFoldersRaw();
    final same = folders.where(
      (folder) =>
          folder['shared'] != true &&
          folder['parent_id'] == parentId &&
          '${folder['name']}'.toLowerCase() == name.toLowerCase(),
    );
    final own =
        same.firstWhereOrNull((folder) => folder['name'] == name) ??
        same.firstOrNull;
    final id = own?['id'];
    if (id is! String) rethrow;
    if ((await db.foldersDao.getFolder(id))?.deleted ?? false) {
      throw const _DeleteGoesFirst();
    }
    if (data != null || meta != null) {
      // The list names no `data`.
      final there = await client.getFolderRaw(id);
      final newData = _missing(data, there?['data']);
      final newMeta = _missing(meta, there?['meta']);
      if (there != null && (newData != null || newMeta != null)) {
        await client.updateFolder(id, data: newData, meta: newMeta);
      }
    }
    return own!;
  }
}

/// The parent that folder [folderId] is to have, which its op names as
/// [parentId]: one made here has another id once the server has it, and the
/// folder's row knows that one. Refused with a parent that is.
Future<String?> folderParentNow(
  AppDatabase db,
  String folderId,
  Object? parentId,
) async {
  if (parentId is! String) return null;
  if (!parentId.startsWith('local:')) return parentId;
  final now = (await db.foldersDao.getFolder(folderId))?.parentId;
  if (now != null && !now.startsWith('local:')) return now;
  if (await db.outboxDao.folderRefused(parentId)) {
    throw const SyncTerminalException(
      statusCode: 400,
      message: 'its parent is refused',
    );
  }
  return parentId;
}

Map<String, dynamic>? _missing(Map<String, dynamic>? ours, Object? theirs) {
  final kept = theirs is Map ? theirs : const <String, dynamic>{};
  final missing = {
    for (final MapEntry(:key, :value) in (ours ?? const {}).entries)
      if (kept[key] == null) key: value,
  };
  return missing.isEmpty ? null : missing;
}

/// The folder of that name is deleted here, and the server hears of it first.
final class _DeleteGoesFirst implements OutboxDeferralException {
  const _DeleteGoesFirst();

  @override
  String toString() => 'a folder of that name is deleted first';
}
