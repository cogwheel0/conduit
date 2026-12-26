import 'dart:convert';

import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/missing_chats.dart';

import 'deletion_reconcile.dart' show kReconcileMinIntervalSeconds;
import 'pull_sync.dart' show kOpenWebUiChatListPageSize;
import 'sync_api_client.dart';

/// How often [serverHasMoreChats] asks at the most.
const int kMoreChatsMinIntervalSeconds = 3600;

/// `sync_meta` key of the last look: when, and what it found when it found
/// more.
const String kMoreChatsKey = 'more_chats_looked';

/// Whether the server lists more chats than this device holds, by one page:
/// the one its list would end on if it held the same.
///
/// Chats the server deleted meanwhile make that page too late a one, and what
/// it says then is only that there is nothing to see. Asked once an hour at
/// the most, not when the day's full pass is due anyway, and not of a server
/// whose pages are not known to be of the length counted with. The same
/// difference as last time is one the full pass did not settle: no reason for
/// another.
Future<bool> serverHasMoreChats({
  required SyncApiClient client,
  required AppDatabase db,
  required int now,
  required String? accountId,
}) async {
  if (accountId == null || !client.pagesChatsAsKnown) return false;
  final meta = db.syncMetaDao;
  final passed = now - await meta.getLastFullReconcileAt();
  if (passed >= kReconcileMinIntervalSeconds) return false;
  final last = switch (jsonDecode(await meta.getValue(kMoreChatsKey) ?? '{}')) {
    final Map<String, dynamic> last => last,
    _ => const <String, dynamic>{},
  };
  final at = last['at'];
  if (at is int && at <= now && now - at < kMoreChatsMinIntervalSeconds) {
    return false;
  }
  // Written first: a request that fails is one too.
  await meta.setValue(kMoreChatsKey, jsonEncode({...last, 'at': now}));

  final here = await db.chatsDao.listedChatCount(accountId);
  final page = await client.getChatListPage(
    here ~/ kOpenWebUiChatListPageSize + 1,
  );
  final more = page.length > here % kOpenWebUiChatListPageSize;
  final settled = !more || last['here'] == here && last['there'] == page.length;
  if (!settled) {
    await meta.setValue(
      kMoreChatsKey,
      jsonEncode({'at': now, 'here': here, 'there': page.length}),
    );
  }
  return !settled;
}
