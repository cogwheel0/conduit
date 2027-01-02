part of 'folder_chat_defaults_test.dart';

/// The first message of a folder's new chat, through the send itself. [draftIn] opens
/// the new chat, with [_offered] listed.
void _firstMessageTests(
  _ServerApi Function() api,
  Future<ProviderContainer> Function({
    required List<Object?>? saved,
    required bool lean,
    required AppSettings settings,
  })
  draftIn,
) {
  for (final (saved, knows, goesTo, waits) in [
    ('m-b', 'the app', 'm-b', Duration.zero),
    ('m-b', 'only the folder', 'm-b', Duration.zero),
    // Gone, for all that the app knows, or new there.
    ('m-new', 'the app', 'fallback', Duration.zero),
    ('m-new', 'only the folder', 'fallback', kFolderModelWait),
  ]) {
    fakeTimeTest('while the list of models is read again, and that takes long, a '
        'message goes to $goesTo after ${waits.inSeconds} seconds where $knows '
        'knows of $saved', () async {
      _GatedModels.fromServer = true;
      addTearDown(() => _GatedModels.fromServer = false);
      final lean = knows != 'the app';
      final c = await draftIn(
        saved: lean ? null : [saved],
        lean: lean,
        settings: AppSettings(defaultModel: _fallback.id),
      );
      api().answers['f-1'] = _detail('f-1', modelIds: [saved]);
      await c.read(foldersProvider.future);
      await c.read(modelsProvider.future);
      (c.read(modelsProvider.notifier) as _GatedModels).gate = Completer();
      c.invalidate(modelsProvider);

      final pressed = clock.now();
      restoreFolderDraftModel(c, 'f-1').ignore();
      final owner = captureChatSendOwner(c);
      check(await takeModelForSend(c, owner, stillSends: () => true))
          .equals(ModelForSend.taken);
      final stored = Completer<void>();
      durableSend(
        c,
        'hello',
        null,
        askedBy: owner,
        onAdmissionCommitted: (_) => stored.complete(),
      ).ignore();
      await stored.future;
      check(clock.now().difference(pressed)).equals(waits);
      check(c.read(modelsProvider).isLoading).isTrue();
      final db = c.read(appDatabaseProvider)!;
      final rows = await db.select(db.messages).get();
      check([
        for (final row in rows)
          if (row.role == 'assistant') row.model,
      ]).deepEquals([goesTo]);
    });
  }
}
