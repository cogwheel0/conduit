import 'dart:typed_data';

import 'package:conduit_core/database/daos/chats_dao.dart'
    show ServerChatBulkScope;
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/services/chat_backup.dart';
import 'package:conduit_core/features/chat/services/chat_data_controls.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:riverpod/riverpod.dart';

/// Hosts opt in to each file operation separately. A selection is opaque
/// to core and never echoed in a page or an error.
final class ChatDataFiles {
  const ChatDataFiles({
    this.read,
    this.stage,
    this.pickImport,
    this.pickExport,
  });

  /// A Settings row is an ordinary tap. The hosting app owns the native
  /// picker. A client with its own picker uses the data.* path methods.
  final Future<String?> Function()? pickImport;
  final Future<String?> Function()? pickExport;

  final Future<Uint8List> Function(String selection)? read;
  final ChatBackupDestination Function(String selection)? stage;
}

/// Commit finishes staging. Publish synchronously in the same turn as the
/// final ownership check, so a switch cannot slip between them.
abstract interface class ChatBackupDestination implements ChatBackupSink {
  void publish();
}

/// The account and credentials behind one Settings visit or data.summary.
/// [stillCurrent] also checks the host's session, including switches away
/// and back that leave the same user and database in use.
final class ChatDataSession {
  ChatDataSession(
    this.container, {
    required this.stillCurrent,
    this.files = const ChatDataFiles(),
  }) : owner = captureChatDataControlsOwner(container);

  final ProviderContainer container;
  final bool Function() stillCurrent;
  final ChatDataFiles files;
  final ChatDataControlsOwner? owner;

  bool get current =>
      stillCurrent() &&
      owner != null &&
      chatDataControlsOwnerIsCurrent(container, owner!);

  void requireCurrent() {
    if (!current) {
      throw const ChatDataControlsException(
        ChatDataControlsFailure.ownerChanged,
      );
    }
  }

  ChatDataControlsService get _service {
    requireCurrent();
    return chatDataControlsServiceForOwner(
      container,
      owner!,
      stillCurrent: stillCurrent,
    );
  }

  Future<ServerChatBulkScope> scope() => _service.scope();

  Future<void> sync() {
    requireCurrent();
    readRightsAgain(container, asked: true);
    return syncChatDataControlsOwner(
      container,
      owner!,
      stillCurrent: stillCurrent,
    );
  }

  Future<bool> allowed(String action) async {
    requireCurrent();
    if (action == 'export' && files.stage == null ||
        action == 'import' && files.read == null) {
      return false;
    }
    final permission = container.listen(
      openWebUiChatActionAllowedProvider(action).future,
      (_, _) {},
    );
    try {
      final granted = await permission.read();
      requireCurrent();
      return granted;
    } finally {
      permission.close();
    }
  }

  Future<void> _authorize(String action) async {
    if (!await allowed(action)) {
      throw const ChatDataControlsException(ChatDataControlsFailure.forbidden);
    }
  }

  Future<int> export(String selection) async {
    await _authorize('export');
    requireCurrent();
    final sink = files.stage!(selection);
    try {
      final result = await _service.exportLibrary(sink);
      requireCurrent();
      sink.publish();
      return result.chats;
    } catch (_) {
      await sink.abort();
      rethrow;
    }
  }

  Future<ChatImportPreview> preview(String selection) async {
    await _authorize('import');
    requireCurrent();
    final bytes = await files.read!(selection);
    requireCurrent();
    final preview = await prepareChatImportFile(container, bytes);
    requireCurrent();
    return preview;
  }

  Future<ChatImportResult> restore(ChatImportPreview preview) async {
    await _authorize('import');
    final result = await _service.importChats(preview);
    requireCurrent();
    refreshConversationsCache(container);
    return result;
  }

  Future<ChatBulkOutcome> change(
    ChatBulkChange change, {
    required ServerChatBulkScope shown,
    bool discardUnsent = false,
  }) async {
    if (change == ChatBulkChange.delete) await _authorize('delete');
    final service = _service;
    final result = await switch (change) {
      ChatBulkChange.archive => service.archiveAll(),
      ChatBulkChange.unarchive => service.unarchiveAll(),
      ChatBulkChange.unshare => service.unshareAll(),
      // The approval covers only the unsent work the confirmation showed.
      ChatBulkChange.delete => service.deleteAll(
        discardUnsyncedWork: discardUnsent && shown.hasWorkTheServerLacks,
        knownLocalOnlyChatIds: shown.localOnlyChatIds.toSet(),
        confirmedUnsentWork: shown.unsentWork,
      ),
    };
    requireCurrent();
    applyChatBulkOutcome(container, owner!, change, result);
    return result;
  }
}
