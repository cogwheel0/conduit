part of 'push_sync.dart';

/// Whether [edit] of [chat] changes only its title, folder, pin or archive, and
/// none of its [messages] has anything for the server.
bool _changesPlaceOnly(
  ChatRow chat,
  ChatUpdateEdits edit,
  List<MessageRow> messages,
) =>
    !edit.legacy &&
    edit.flags.isNotEmpty &&
    edit.flags.every(
      const {'titleEdit', 'folderEdit', 'pinEdit', 'archiveEdit'}.contains,
    ) &&
    !messages.any((message) => message.dirty) &&
    !chatRowsFromDb(chat, messages).messages.any(
      (message) =>
          PushSync._isStoppedHere(message) ||
          PushSync._isSettledHere(message) ||
          PushSync._isTakenFromServer(message),
    );

/// [ask], with the server's final no as the outbox knows one. Its own 400 or
/// 404, say, is final; a proxy's isn't, nor is a server that is busy or broken.
Future<T> _finallyRefused<T>(Future<T> Function() ask) async {
  try {
    return await ask();
  } on DioException catch (error) {
    final status = error.response?.statusCode;
    if (status == null ||
        status < 400 ||
        status >= 500 ||
        // Those of an ended session or a proxy are told apart in the client.
        const {401, 403, 408, 425, 429}.contains(status) ||
        !isOpenWebUiError(error.response)) {
      rethrow;
    }
    throw SyncTerminalException(
      statusCode: status,
      message: 'a change of the chat was refused',
    );
  }
}

/// Where a chat is listed and under what name: its title, folder, pin and
/// archive.
extension _PushPlace on PushSync {
  /// Sends [edit], which changes nothing else ([_changesPlaceOnly]), without the
  /// chat: a save of its messages would date it, and move it up in every list.
  Future<void> _pushPlaceOnly(
    SyncApiClient client,
    ChatRow chat,
    ChatUpdateEdits edit, {
    required _Meanwhile meanwhile,
    required bool folderGone,
    required int? opSeq,
    required void Function(String title)? tellMoveRefused,
  }) async {
    final chatId = chat.id;
    SyncTerminalException? refused;
    Map<String, dynamic>? server;
    if (edit.title) {
      try {
        server = await _finallyRefused(
          () => meanwhile.out(client.updateChat(chatId, {'title': chat.title})),
        );
        if (server == null) throw _notFoundNow(chatId);
        _db.chatsDao.noteTitleWritten(chatId, chat.title);
        await _db.transaction(() async {
          // As the server's from here on, unless it was changed again.
          if ((await _db.chatsDao.getChat(chatId))?.title == chat.title) {
            await _db.chatsDao.updateServerGeneratedTitle(
              chatId,
              chat.title,
              renamedHere: true,
            );
          }
        });
      } on SyncTerminalException catch (error) {
        if (edit.flags.length == 1) throw ChatBodyTakenRefusal(error);
        refused = error;
      }
    }
    server ??= edit.folder
        ? await meanwhile.out(client.getChatRaw(chatId)) ??
              (throw _notFoundNow(chatId))
        // A pin and an archive are looked at before they are asked for.
        : {
            'folder_id': chat.folderId,
            'pinned': edit.pin != chat.pinned,
            'archived': edit.archive != chat.archived,
          };
    refused =
        await _pushPlace(
          client,
          chat,
          edit,
          server,
          meanwhile: meanwhile,
          folderGone: folderGone,
          opSeq: opSeq,
          tellMoveRefused: tellMoveRefused,
          alone: true,
        ) ??
        refused;
    if (refused != null) throw ChatBodyTakenRefusal(refused);
    await _db.transaction(() async {
      // A turn may have written into the chat since.
      if (!(await meanwhile.unchanged()).all ||
          await _db.outboxDao.hasUnconfirmedUpdate(chatId, exceptSeq: opSeq)) {
        return;
      }
      await (_db.update(_db.chats)..where((t) => t.id.equals(chatId))).write(
        const ChatsCompanion(dirty: Value(false)),
      );
    });
  }

  /// Open WebUI has no 404 for a chat it lost, so one says nothing: the change
  /// is tried again.
  static Object _notFoundNow(String chatId) =>
      _OutboxDeferred('the server does not find chat $chatId now');

  /// Brings the folder, the pin and the archive of [chat] on the server, which
  /// has it as [resp], to what [edit] says. They are asked for one by one: one
  /// that is refused, the first of which is given back, holds back no other,
  /// nor what the server took before.
  ///
  /// Sent [alone], without the chat's messages, it is tried again while the
  /// server does not find the chat.
  Future<SyncTerminalException?> _pushPlace(
    SyncApiClient client,
    ChatRow chat,
    ChatUpdateEdits edit,
    Map<String, dynamic> resp, {
    required _Meanwhile meanwhile,
    required bool folderGone,
    required int? opSeq,
    required void Function(String title)? tellMoveRefused,
    bool alone = false,
  }) async {
    final chatId = chat.id;
    SyncTerminalException? refused;
    Future<bool> takes(Future<void> Function() change) async {
      try {
        await _finallyRefused(change);
        return true;
      } on SyncTerminalException catch (error) {
        refused ??= error;
        return false;
      }
    }

    try {
      // folder-move delta runs BEFORE the pin/archive reconcile: the server's
      // update_chat_folder_id forces pinned=false on every move (vendored
      // models/chats.py), so a pin reconcile must run AFTER the move to re-
      // assert the desired pinned state — otherwise a pinned chat that is
      // moved in the same coalesced update silently loses its pin.
      //
      // update_chat IGNORES folder_id, so a changed folder must go through
      // the dedicated /folder endpoint.
      //
      // FOLDER-BEFORE-CHAT ORDERING (§7.6, non-negotiable 6): never send a
      // `local:`-prefixed folder id — the folder's createChat hasn't been
      // drained+remapped yet, so the server would 400/404 the move. The
      // pre-flight guard above throws before updateChat so the drainer backs
      // off this same op until IdRemapper rewrites chats.folderId to the real
      // server id.
      final serverFolderId = resp['folder_id'] is String
          ? resp['folder_id'] as String
          : null;
      var movedFolder = edit.folder && chat.folderId != serverFolderId;
      if (movedFolder && !edit.pin && opSeq != null && resp['pinned'] == true) {
        // The move clears the server's pin. Its op owns the pin from here,
        // so a retry after the move landed still puts it back.
        await _db.transaction(() async {
          // Unless it was pinned or unpinned here since.
          final later = await _db.outboxDao.pendingChatEdits(
            chatId,
            exceptSeq: opSeq,
          );
          if (later.pin) return;
          await _db.chatsDao.updateEnvelope(chatId, pinned: const Value(true));
          await _db.outboxDao.addUpdateChatEdits(opSeq, const {'pinEdit'});
        });
      }
      Object? moved;
      if (movedFolder &&
          !folderGone &&
          !await takes(() async {
            moved = await meanwhile.out(
              client.moveChatToFolder(chatId, chat.folderId),
            );
          })) {
        movedFolder = false;
      }
      if (movedFolder && moved == null) {
        movedFolder = false;
        // Open WebUI answers 404 for a folder it no longer has (a missing
        // chat is a 401): the chat stays where the server keeps it, here
        // too, or every later push would ask again.
        await _storeServerPlace(
          chatId,
          folderId: Value(serverFolderId),
          // Taken out of the archive for the move alone, it is back in it.
          archived: edit.archive ? null : resp['archived'] == true,
          opSeq: opSeq,
        );
        if (!folderGone) tellMoveRefused?.call(chat.title);
      }

      if (movedFolder &&
          !(await _db.outboxDao.pendingChatEdits(
            chatId,
            exceptSeq: opSeq,
          )).folder) {
        _db.chatsDao.noteFolderSetHere(chatId, chat.folderId);
      }
      // A move into a folder brings the chat out of the archive.
      if (moved case {'archived': final bool archived}
          when !edit.archive && opSeq != null) {
        await _storeServerPlace(chatId, archived: archived, opSeq: opSeq);
      }

      // pin/archive toggle-delta (B1): the server only exposes stateless
      // toggle endpoints for these axes, so the sync path always drives them
      // through desired-state reconcilers that probe before toggling and
      // confirm after. A retry after a post-toggle timeout re-probes and
      // therefore cannot double-flip. After a folder move the server's pin
      // is not known (the pre-move ChatResponse copy is stale): Open WebUI
      // unpinned a moved chat before 0.14.1 and keeps its pin since, so the
      // reconciler reads it where the pin wanted is on. A move never pins a
      // chat, so a pin found where none is wanted was made elsewhere.
      final serverPinned = resp['pinned'] == true;
      // What the server has now is what its last answer said: a move into a
      // folder takes a chat out of the archive.
      final now = moved is Map<String, dynamic> ? moved as Map : resp;
      final serverArchived = now['archived'] == true;
      final desiredPin = edit.pin ? chat.pinned : resp['pinned'] == true;
      final needsPinCheck =
          (movedFolder && desiredPin) ||
          (edit.pin && desiredPin != serverPinned);
      final needsArchiveCheck = edit.archive && chat.archived != serverArchived;

      if (needsPinCheck && !needsArchiveCheck) {
        // Pin lives in a join table; confirm against /pinned (authoritative)
        // rather than the ChatResponse copy. This path intentionally skips
        // getChatRaw; no archive liveness check is needed for a pin-only
        // delta.
        await takes(
          () => meanwhile.out(
            _setChatPinned(client, chatId, desired: desiredPin, opSeq: opSeq),
          ),
        );
      } else if (needsArchiveCheck) {
        // A liveness fetch is needed only for archive reconciliation: the
        // archive flag rides the ChatResponse, while pin has a dedicated
        // authoritative endpoint below.
        final liveRaw = await meanwhile.out(client.getChatRaw(chatId));
        if (liveRaw == null && alone) throw _notFoundNow(chatId);
        if (liveRaw != null) {
          if (needsPinCheck) {
            await takes(
              () => meanwhile.out(
                _setChatPinned(
                  client,
                  chatId,
                  desired: desiredPin,
                  opSeq: opSeq,
                ),
              ),
            );
          }
          await takes(
            () => meanwhile.out(
              _setChatArchived(
                client,
                chatId,
                desired: chat.archived,
                initialRaw: liveRaw,
                opSeq: opSeq,
                alone: alone,
              ),
            ),
          );
        }
      }
      // An earlier try archived it, and the save this time said so.
      if (edit.archive && !needsArchiveCheck && !movedFolder && opSeq != null) {
        await _storeServerPlace(
          chatId,
          folderId: Value(serverFolderId),
          opSeq: opSeq,
        );
      }
    } finally {
      // Noted again however this ends: the folder move, pin and archive
      // above write too, and one may land before a later request fails, so
      // a copy or list read between them and the update is older than the
      // chat as pushed.
      _db.chatsDao
        ..notePushLanded(chatId)
        ..noteEnvelopeChanged(chatId, pinned: edit.pin, archived: edit.archive);
    }
    return refused;
  }
}
