part of 'outbox_proxy_sign_in_test.dart';

/// A chat put into a folder made here that the server will not make.
void _newFolderCases() {
  for (final there in [true, false]) {
    _queued(
      'a chat moved to a new folder the server will not make goes on by itself: '
      '${there ? 'into its folder of that name' : 'where it was'}',
      queue: (db) async {
        await db.foldersDao.upsertFolderWithOutbox(
          id: 'local:reeds',
          name: 'Reeds',
          data: const {'system_prompt': 'Be brief.'},
          createIfAbsent: true,
        );
        await db.chatsDao.updateEnvelopeWithOutbox(
          _chatId,
          folderId: const Value('local:reeds'),
          enqueue: true,
        );
      },
      given: (server) => server.folders = [
        if (there)
          {
            'id': 'f9',
            'name': 'reeds',
            'parent_id': null,
            'meta': null,
            'created_at': 1,
            'updated_at': 1,
          },
      ],
      (server, op, drain, _) async {
        await Future<void>.delayed(const Duration(minutes: 1));
        final move = 'POST /api/v1/chats/$_chatId/folder';
        check(server.arrived.where((it) => it == move)).length
            .equals(there ? 1 : 0);
        // Else the folder's own op alone, set aside.
        final left = await op();
        there
            ? check(left).isNull()
            : check(left!.kind).equals(OutboxKind.folderUpsert.name);
        check(server.told)
            .deepEquals([if (!there) '${ChatRefusal.folder} Reeds']);
      },
    );
  }
}
