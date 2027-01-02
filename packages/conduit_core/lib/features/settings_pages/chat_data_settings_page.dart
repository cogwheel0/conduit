import 'dart:async';

import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/chats_dao.dart'
    show ServerChatBulkScope;
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/providers/chat_data_session.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/services/chat_backup.dart';
import 'package:conduit_core/features/chat/services/chat_data_controls.dart';
import 'package:conduit_core/l10n/core_strings.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/primary_account_providers.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:drift/drift.dart' show Variable;
import 'package:riverpod/riverpod.dart';
import 'package:uuid/uuid.dart';

import 'models/settings_page.dart';
import 'settings_page_parts.dart';

const settingsChatDataPageId = 'chat-data-controls';

/// A new generation invalidates outstanding file selections and confirmations,
/// including a reply from a picker opened before this window changed accounts.
final class _Result {
  _Result({this.notice, this.preview});
  final String generation = const Uuid().v4();
  final String Function(CoreStrings)? notice;
  final ChatImportPreview? preview;

  String row(String action) => 'chat-data.$action.$generation';
}

final _visit = Provider.autoDispose
    .family<ChatDataSession, SettingsWindowVisit?>((ref, window) {
      if (window == null) {
        ref.watch(settingsPageOpensProvider(settingsChatDataPageId));
      }
      return ChatDataSession(
        ref.container,
        files: window?.chatDataFiles ?? const ChatDataFiles(),
        stillCurrent: () =>
            ref.mounted &&
            (window?.active ?? true) &&
            (window?.accountCurrent?.call() ?? true) &&
            ref.read(chatDataControlsEntryVisibleProvider),
      );
    });

/// A snapshot, so a confirmation acts on the counts it showed. While a
/// response runs, Delete is blocked; subscribing to the queue before reading
/// the scope ensures a response ending during or right after the read still
/// refreshes the page and lifts the block.
final _scope = FutureProvider.autoDispose.family((
  Ref ref,
  ChatDataSession session,
) async {
  final dao = session.owner?.database.outboxDao;
  StreamSubscription<int>? queue;
  var changed = false;
  var watching = false;
  if (dao != null) {
    final ready = Completer<void>();
    queue = dao.watchPendingCount().listen(
      (_) {
        if (!ready.isCompleted) {
          ready.complete();
          return;
        }
        if (watching) {
          outsideTransaction(ref.invalidateSelf);
        } else {
          changed = true;
        }
      },
      onError: (_) {
        if (!ready.isCompleted) ready.complete();
      },
    );
    ref.onDispose(() {
      if (!ready.isCompleted) ready.complete();
      unawaited(queue?.cancel());
    });
    await ready.future;
  }
  if (!ref.mounted) {
    await queue?.cancel();
    return const ServerChatBulkScope(
      serverChats: 0,
      unsyncedEdits: 0,
      queuedResponses: 0,
      chatsWithUnsentWork: 0,
      runningResponses: 0,
      pendingDeletes: 0,
      localOnlyChatIds: <String>[],
    );
  }
  final scope = await session.scope();
  if (scope.runningResponses > 0 && ref.mounted) {
    if (changed) {
      ref.invalidateSelf();
    } else {
      watching = true;
    }
  } else {
    await queue?.cancel();
  }
  return scope;
});

/// Watches whether any reached chat for this account currently has an
/// in-flight `requestCompletion` op, so Delete disables as soon as a queued
/// response is claimed after open and re-enables when it finishes, without
/// invalidating the confirmation [_scope] snapshot.
final _inFlightCompletion = StreamProvider.autoDispose
    .family<bool, (AppDatabase, String)>((ref, target) {
      final (db, accountId) = target;
      return db
          .customSelect(
            "SELECT 1 FROM outbox_ops "
            "WHERE kind = 'requestCompletion' AND status = 'inFlight' "
            "AND chat_id IN ("
            "SELECT id FROM chats "
            "WHERE deleted = 0 AND id NOT LIKE 'local:%' "
            "AND (user_id IS NULL OR user_id = ?)"
            ") LIMIT 1",
            variables: [Variable.withString(accountId)],
            readsFrom: {db.outboxOps, db.chats},
          )
          .watch()
          .map((rows) => rows.isNotEmpty)
          .distinct();
    });

final _result = NotifierProvider.autoDispose
    .family<_Notice, _Result, ChatDataSession>(_Notice.new);

final class _Notice extends Notifier<_Result> {
  _Notice(ChatDataSession _);
  @override
  _Result build() => _Result();

  void show(_Result result) => state = result;
}

SettingsPage? chatDataSettingsPage(
  Ref ref,
  String id,
  CoreStrings s,
  SettingsWindowVisit? window,
) {
  if (id != settingsChatDataPageId) return null;
  SettingsRow note(String key, String text) =>
      SettingsRow(id: '$id-$key', title: text, kind: SettingsRowKind.info);
  SettingsPage only(SettingsRow row) =>
      settingsListPage(id: id, title: s.chatDataControlsTitle, rows: [row]);

  final session = ref.watch(_visit(window));
  if (!ref.watch(
    appSettingsProvider.select((settings) => settings.advancedFeaturesEnabled),
  )) {
    return only(
      note('advanced', s.advancedRequiredMessage(s.chatDataControlsTitle)),
    );
  }
  final owner = session.owner;
  if (owner == null) return only(note('account', s.chatDataControlsNoAccount));
  ref.watch(primaryAccountProvider);
  ref.watch(chatDataControlsEntryVisibleProvider);
  ref.watch(openWebUiAuthSessionEpochProvider);
  ref.watch(currentUserProvider2);
  ref.watch(apiServiceProvider);
  ref.watch(appDatabaseProvider);
  if (!session.current) {
    return only(note('account', s.chatDataControlsAccountChanged));
  }
  if (owner.accountId == null) {
    return only(note('account', s.chatDataControlsAccountUnknown));
  }
  final result = ref.watch(_result(session));
  final loading = ref.watch(_scope(session));
  if (loading.hasError) return only(settingsErrorRow(id, s.errorMessage));
  final scope = loading.asData?.value;
  if (scope == null) return only(settingsLoadingRow(s, id));
  final account = owner.accountName;
  final server = owner.api.serverConfig.name;
  final preview = result.preview;
  final local = scope.localOnlyChatIds.length;
  final unsent = scope.chatsWithUnsentWork;
  final discard = scope.hasWorkTheServerLacks;
  final active = ref.watch(activeChatIdsProvider).isNotEmpty;
  final inFlight = ref
      .watch(_inFlightCompletion((owner.database, owner.accountId!)))
      .asData
      ?.value;
  final running = (inFlight ?? (scope.runningResponses > 0)) || active;

  SettingsRow action(
    String key,
    String title,
    SettingsSymbol symbol, {
    String? confirm,
    String? permission,
    bool supported = true,
    bool destructive = false,
  }) {
    final access = supported && permission != null
        ? ref.watch(openWebUiChatActionAllowedProvider(permission))
        : null;
    final granted = access == null || access.asData?.value == true;
    final blocked = destructive && running;
    return SettingsRow(
      id: result.row(key),
      title: title,
      symbol: symbol,
      showsDisclosure: false,
      destructive: destructive,
      confirmMessage: confirm,
      disabled: !supported || !granted || blocked,
      subtitle: !supported
          ? s.settingsRowNotAvailable
          : access?.isLoading == true
          ? s.loadingShort
          : !granted
          ? s.chatDataControlsForbidden
          : blocked
          ? s.chatDataControlsResponseRunning
          : null,
    );
  }

  return SettingsPage(
    id: id,
    title: s.chatDataControlsTitle,
    sections: [
      SettingsSection(
        rows: [
          note('account', s.chatDataControlsStoredOn(account, server)),
          if (result.notice case final notice?) note('result', notice(s)),
          if (local > 0) note('local-only', s.chatDataControlsLocalOnly(local)),
          if (unsent > 0) note('unsent', s.chatDataControlsUnsent(unsent)),
          if (preview == null)
            action(
              'sync',
              s.chatDataControlsSyncNow,
              SettingsSymbol.arrowClockwise,
            ),
        ],
        footer: local > 0 || unsent > 0 ? s.chatDataControlsUnsyncedNote : null,
      ),
      SettingsSection(
        title: s.chatDataControlsBackupSection,
        footer: s.chatDataControlsMediaNote,
        rows: preview == null
            ? [
                action(
                  'export',
                  s.chatDataControlsExportLibrary,
                  SettingsSymbol.squareAndArrowUp,
                  supported:
                      session.files.stage != null &&
                      session.files.pickExport != null,
                  permission: 'export',
                  confirm: s.chatDataControlsExportConfirmMessage(
                    account,
                    server,
                  ),
                ),
                action(
                  'import',
                  s.chatDataControlsImport,
                  SettingsSymbol.docOnDoc,
                  supported:
                      session.files.read != null &&
                      session.files.pickImport != null,
                  permission: 'import',
                ),
              ]
            : [
                action(
                  'restore',
                  s.chatDataControlsImportAction,
                  SettingsSymbol.docOnDoc,
                  permission: 'import',
                  confirm: s.chatDataControlsImportConfirmMessage(
                    account,
                    server,
                    preview.chats,
                    preview.messages,
                  ),
                ),
                action('cancel', s.cancel, SettingsSymbol.xmarkCircle),
              ],
      ),
      if (preview == null)
        SettingsSection(
          title: s.chatDataControlsManageSection,
          rows: [
            action(
              'archive',
              s.chatDataControlsArchiveAll,
              SettingsSymbol.squareOnSquare,
              confirm: s.chatDataControlsArchiveAllMessage,
            ),
            action(
              'unarchive',
              s.chatDataControlsUnarchiveAll,
              SettingsSymbol.arrowCounterclockwise,
              confirm: s.chatDataControlsUnarchiveAllMessage,
            ),
            action(
              'unshare',
              s.chatDataControlsUnshareAll,
              SettingsSymbol.link,
              confirm: s.chatDataControlsUnshareAllMessage,
            ),
            action(
              'delete',
              discard
                  ? s.chatDataControlsDiscardAndDeleteConfirm
                  : s.chatDataControlsDeleteAll,
              SettingsSymbol.trash,
              permission: 'delete',
              destructive: true,
              confirm:
                  s.chatDataControlsDeleteAllMessage(account, server) +
                  (discard
                      ? '\n\n${s.chatDataControlsDeleteUnsentMessage(scope.unsyncedEdits, scope.queuedResponses)}'
                      : ''),
            ),
          ],
        ),
    ],
  );
}

/// Only a second act on the preview's confirmation can send those bytes.
/// The picker belongs to the host, so a row never accepts a supplied path.
Future<void> actOnChatDataSettingsPage(
  Ref ref,
  String id,
  SettingsValue? value,
  SettingsWindowVisit? window,
) async {
  final session = ref.read(_visit(window));
  if (!session.current) return;
  final scope = ref.read(_scope(session)).asData?.value;
  if (scope == null) return;
  final result = ref.read(_result(session));
  final key = id.split('.').elementAtOrNull(1);
  if (key == null || id != result.row(key)) return;
  final preview = result.preview;
  if ((preview != null) != (key == 'restore' || key == 'cancel')) return;
  if (value != null) return;

  _Result next;
  try {
    switch (key) {
      case 'sync':
        await session.sync();
        next = _Result();
      case 'export':
      case 'import':
        final picker = key == 'export'
            ? session.files.pickExport
            : session.files.pickImport;
        if (picker == null || !await session.allowed(key) || !session.current) {
          return;
        }
        final selection = await picker();
        if (selection == null || selection.isEmpty || !session.current) return;
        if (key == 'export') {
          final count = await session.export(selection);
          next = _Result(notice: (s) => s.chatDataControlsExportReady(count));
        } else {
          next = _Result(preview: await session.preview(selection));
        }
      case 'restore':
        final restored = await session.restore(preview!);
        next = _Result(
          notice: (s) => [
            s.chatDataControlsImported(restored.imported),
            if (restored.stored < restored.imported)
              s.chatDataControlsImportedSyncNote,
          ].join(' '),
        );
      case 'cancel':
        next = _Result();
      default:
        final change = ChatBulkChange.values.asNameMap()[key];
        if (change == null) return;
        await session.change(
          change,
          shown: scope,
          discardUnsent: scope.hasWorkTheServerLacks,
        );
        next = _Result(
          notice: (s) => switch (change) {
            ChatBulkChange.archive => s.chatDataControlsArchivedAll,
            ChatBulkChange.unarchive => s.chatDataControlsUnarchivedAll,
            ChatBulkChange.unshare => s.chatDataControlsUnsharedAll,
            ChatBulkChange.delete => s.chatDataControlsDeletedAll,
          },
        );
    }
  } catch (error) {
    next = _failure(key, error, discards: scope.hasWorkTheServerLacks);
  }
  if (!session.current) return;
  ref.read(_result(session).notifier).show(next);
  if (key != 'import' && key != 'cancel' && key != 'export') {
    ref.invalidate(_scope(session));
  }
}

_Result _failure(String key, Object error, {required bool discards}) {
  // Do not retain an exception, file path or payload in the page.
  final failure = error is ChatDataControlsException ? error.failure : null;
  final backup = error is ChatBackupException ? error.failure : null;
  final index = error is ChatBackupException ? error.index : null;
  return _Result(
    notice: (s) => switch (failure) {
      ChatDataControlsFailure.forbidden => s.chatDataControlsForbidden,
      ChatDataControlsFailure.pendingWork => s.chatDataControlsWorkChanged,
      ChatDataControlsFailure.responseRunning =>
        s.chatDataControlsResponseRunning,
      ChatDataControlsFailure.localWorkChanged =>
        s.chatDataControlsLocalChanged,
      ChatDataControlsFailure.serverRefused => s.chatDataControlsRefused,
      ChatDataControlsFailure.outcomeUnknown =>
        key == 'restore'
            ? s.chatDataControlsImportUnknown
            : s.chatDataControlsUnknown,
      _ when key == 'export' => s.chatDataControlsExportFailed,
      _ when key == 'import' => switch (backup) {
        ChatBackupFailure.emptyImport => s.chatDataControlsImportEmpty,
        ChatBackupFailure.fileTooLarge => s.chatDataControlsImportTooLarge,
        _ when index != null => s.chatDataControlsImportBadEntry(index + 1),
        _ => s.chatDataControlsImportInvalid,
      },
      _ => switch (key) {
        'sync' => s.namedActionFailed(s.chatDataControlsSyncNow),
        'restore' => s.namedActionFailed(s.chatDataControlsImportAction),
        'archive' => s.namedActionFailed(s.chatDataControlsArchiveAll),
        'unarchive' => s.namedActionFailed(s.chatDataControlsUnarchiveAll),
        'unshare' => s.namedActionFailed(s.chatDataControlsUnshareAll),
        'delete' => s.namedActionFailed(
          discards
              ? s.chatDataControlsDiscardAndDeleteConfirm
              : s.chatDataControlsDeleteAll,
        ),
        _ => s.errorMessage,
      },
    },
  );
}
