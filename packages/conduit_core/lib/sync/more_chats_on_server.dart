import 'dart:convert';

import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/missing_chats.dart';
import 'package:conduit_core/database/daos/sync_meta_dao.dart';

import 'deletion_reconcile.dart'
    show ReconcileResult, kReconcileMinIntervalSeconds;
import 'pull_sync.dart' show kOpenWebUiChatListPageSize;
import 'sync_api_client.dart';

/// How often [serverHasMoreChats] asks at the most.
const int kMoreChatsMinIntervalSeconds = 3600;

/// `sync_meta` key of the last look: when, and the difference that the full pass
/// after it did not settle.
const String kMoreChatsKey = 'more_chats_looked';

/// What a look compared: how many chats this device holds, and how many the
/// server listed on the page its list would end on.
typedef MoreChats = ({int here, int there});

/// Whether the server lists more chats than this device holds, by one page:
/// the one its list would end on if it held the same. Null when it does not.
///
/// Chats the server deleted meanwhile make that page too late a one, and what
/// it says then is only that there is nothing to see. Asked once an hour at
/// the most, not when the day's full pass is due anyway, and not of a server
/// whose pages are not known to be of the length counted with. The same
/// difference as one that a full pass did not settle ([keepUnsettled]) is no
/// reason for another.
Future<MoreChats?> serverHasMoreChats({
  required SyncApiClient client,
  required AppDatabase db,
  required int now,
  required String? accountId,
}) async {
  if (accountId == null || !client.pagesChatsAsKnown) return null;
  final meta = db.syncMetaDao;
  final passed = now - await meta.getLastFullReconcileAt();
  if (passed >= kReconcileMinIntervalSeconds) return null;
  final last = await _lastLook(db);
  final at = last['at'];
  if (at is int && at <= now && now - at < kMoreChatsMinIntervalSeconds) {
    return null;
  }
  // Written first: a request that fails is one too.
  await meta.setValue(kMoreChatsKey, jsonEncode({...last, 'at': now}));

  final here = await db.chatsDao.listedChatCount(accountId);
  final page = await client.getChatListPage(
    here ~/ kOpenWebUiChatListPageSize + 1,
  );
  if (page.length <= here % kOpenWebUiChatListPageSize) {
    await _keepLook(meta, now);
    return null;
  }
  return last['here'] == here && last['there'] == page.length
      ? null
      : (here: here, there: page.length);
}

/// Keeps the difference [found] when the full [pass] for it got through and
/// brought nothing. One that failed or was broken off says nothing of what it
/// would settle, and one that brought chats nothing of the next import, be it
/// of as many.
Future<void> keepUnsettled(
  AppDatabase db,
  MoreChats found,
  ReconcileResult pass,
) async {
  if (!pass.ran) return;
  final at = (await _lastLook(db))['at'];
  final saysNothing = pass.aborted || pass.stored > 0;
  await _keepLook(db.syncMetaDao, at, saysNothing ? null : found);
}

Future<void> _keepLook(SyncMetaDao meta, Object? at, [MoreChats? unsettled]) =>
    meta.setValue(
      kMoreChatsKey,
      jsonEncode({
        'at': at,
        if (unsettled case (:final here, :final there)) ...{
          'here': here,
          'there': there,
        },
      }),
    );

Future<Map<String, dynamic>> _lastLook(AppDatabase db) async =>
    switch (jsonDecode(await db.syncMetaDao.getValue(kMoreChatsKey) ?? '{}')) {
      final Map<String, dynamic> last => last,
      _ => const <String, dynamic>{},
    };
