part of 'chat_providers.dart';

/// Notes that chat [chat], of the account whose store is [database], is
/// answered as [answererToNote] was told.
typedef NoteAnswerer = void Function(Conversation chat, AppDatabase? database);

/// Notes who answers a chat once a turn of [models] in it was taken: a refused
/// one leaves what was noted. Each is its connection's kept in Open WebUI, at
/// [address] where the caller knows it, or the account's own; one whose id
/// says whose it is needs no note. Asked for before anything is waited for: an
/// edited connection has another id after it, and [ref] may be gone. A
/// temporary chat leaves nothing here.
NoteAnswerer answererToNote(
  dynamic ref,
  Iterable<Model?> models, {
  String? address,
}) {
  final ChatModelRead read = ref.read;
  if (!accountMayKeepConnections(read)) return (_, _) {};
  final notes = [
    for (final model in models)
      ?switch (directBindingOf(model)) {
        null when model != null && ModelService.of(model).isOpenWebUi =>
          ChatConnectionNote.account(model.id),
        final binding? when binding.openWebUiModelId != null =>
          ChatConnectionNote(
            modelId: binding.openWebUiModelId!,
            profileId: binding.profileId,
            address: ChatConnectionNote.hashAddress(
              address ?? _addressOf(read, binding.profileId) ?? '',
            ),
          ),
        _ => null,
      },
  ];
  if (notes.isEmpty) return (_, _) {};
  final notifier = read(chatConnectionNotesProvider.notifier);
  return (chat, database) {
    if (isUnstoredChat(chat)) return;
    unawaited(notifier.put(database, chat.id, notes));
  };
}

String? _addressOf(ChatModelRead read, String profileId) =>
    read(openWebUiDirectConnectionsProvider).value?.records
        .where((record) => record.profile.id == profileId)
        .firstOrNull
        ?.profile
        .baseUrl;
