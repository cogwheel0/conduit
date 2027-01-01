part of 'chat_providers.dart';

/// The folder [chat]'s requests name: a temporary one's own. The server reads
/// a stored chat's from the chat, and has none for a temporary one.
Future<String?> _temporaryChatFolderId(dynamic ref, Conversation? chat) async =>
    isUnstoredChat(chat)
    ? (await folderOfAccount(ref, chat?.folderId)).id
    : null;

/// The id [folderId] has now ([SyncEngine.folderIdNow]).
String? _folderIdNow(dynamic ref, String? folderId) => folderId == null
    ? null
    : (ref.read(syncEngineProvider.notifier) as SyncEngine).folderIdNow(
        folderId,
      );

/// Whether the new chat on show is still that of folder [draftFolderId]'s page
/// ([newChatDraftFolderProvider]), wherever its chat goes: by the ids
/// both have now, as whoever put the draft's folder back may hold the old one.
bool _draftIsInFolder(dynamic ref, String? draftFolderId) =>
    _folderIdNow(ref, ref.read(newChatDraftFolderProvider) as String?) ==
    _folderIdNow(ref, draftFolderId);

/// [folderId] while the account in charge has that folder, else null. A
/// temporary chat can outlast its folder, and one on a device's own model the
/// account it was started under. Not [known] when the account's folders cannot
/// be read: then nobody can say whose the folder is, or that it is gone.
Future<({String? id, bool known, bool canWrite})> folderOfAccount(
  dynamic ref,
  String? folderId,
) async {
  folderId = _folderIdNow(ref, folderId);
  const gone = (id: null, known: true, canWrite: false);
  const unknown = (id: null, known: false, canWrite: false);
  if (folderId == null || folderId.isEmpty) return gone;
  try {
    final folders = await ref.read(foldersProvider.future) as List<Folder>;
    final listed = folders.where((folder) => folder.id == folderId).firstOrNull;
    if (listed != null) {
      return (id: folderId, known: true, canWrite: listed.canWrite);
    }
    // The list is empty after a failed read too, and without the account's
    // store. The store itself says whether the folder is gone.
    final store = _readAppDatabaseOrNull(ref);
    if (store == null) return unknown;
    // One deleted here is still in it until the server has deleted it too.
    final stored = await store.foldersDao.getFolder(folderId);
    if (stored == null || stored.deleted) return gone;
    final canWrite = folderFromRow(stored).canWrite;
    return (id: folderId, known: true, canWrite: canWrite);
  } catch (_) {
    return unknown;
  }
}

/// [folderId] while a new chat can be made in it, else null: once the account
/// in charge has it no more, or may not add to it. What asks for it can have
/// known it before that. It stays where the folders can't be read.
Future<String?> folderForNewChat(dynamic ref, String? folderId) async {
  final folder = await folderOfAccount(ref, folderId);
  if (!folder.known) return folderId;
  return folder.canWrite ? folder.id : null;
}

/// How long a message, a file or a call waits for the folder of its new chat to
/// say its model, from the moment it was asked.
const kFolderModelWait = Duration(seconds: 5);

/// The folder [_id], which the new chat goes in, is being asked for its model.
final class FolderModelLookup {
  FolderModelLookup._(
    this._id, {
    required OpenWebUiConversationSelectionOwner? owner,
  }) : _owner = owner;

  final String _id;
  final OpenWebUiConversationSelectionOwner? _owner;

  final _over = Completer<void>();

  /// It has no usable model of its own, or nobody waits for it any more.
  final _leavesDefault = Completer<void>();

  void _leaveDefault() {
    if (!_leavesDefault.isCompleted) _leavesDefault.complete();
  }

  /// The default first: who waits for the end takes the model there is by then.
  void _end() {
    _leaveDefault();
    if (!_over.isCompleted) _over.complete();
  }
}

/// The lookup that the new chat waits for, or null. Until it is over, the model
/// shown is not yet the new chat's.
final folderModelLookupProvider =
    NotifierProvider<FolderModelLookups, FolderModelLookup?>(
      FolderModelLookups.new,
    );

/// Whether the new chat has a model that its folder's gives way to: the user's
/// pick, or a call's. The usual one that New Chat sets itself is neither.
bool _isPickedForGood(ChatModelRead read) =>
    read(isManualModelSelectionProvider) &&
    read(isManualModelSelectionProvider.notifier).pickedFor != PickedFor.usual;

/// Whose the answer is, and for how long it is waited for. It is the new chat's:
/// whoever asked, a page that is gone since too. It counts until a model was
/// picked, or words that have one of their own are in the message box, or
/// another chat, folder or account is there. The app's own default is no pick.
class FolderModelLookups extends Notifier<FolderModelLookup?> {
  @override
  FolderModelLookup? build() => null;

  ProviderContainer get container => ref.container;

  /// The model that a folder said last, and which folder.
  (String, Model)? _said;

  /// The folder asked last, and in which session.
  (String, Object)? _asked;

  bool hasAsked(String id, Object session) => _asked == (id, session);

  /// Selects what folder [id] says, which is the app's pick, not the user's: it
  /// changes with the folder.
  ///
  /// Not taken where something is written already for a model that the new chat
  /// was given before ([newChatKeepsItsModel]): false then.
  bool _take(String id, Model model) {
    final read = ref.container.read;
    if (read(selectedModelProvider)?.id != model.id &&
        newChatKeepsItsModel(read)) {
      return false;
    }
    _said = (id, model);
    noteGivenModel(read, model);
    read(selectedModelProvider.notifier).set(model);
    read(isManualModelSelectionProvider.notifier).set(false);
    return true;
  }

  /// What each folder named last when it was asked, and to whom: for one whose
  /// row says nothing of it.
  final _named = <(Object, String), List<String>>{};

  void _names(String id, List<String> models) =>
      _named[(ref.container.read(activePersonProvider), id)] = models;

  /// Has the new chat in folder [id] name at once what is known of its model:
  /// the folder's own, else the usual one, else none. Nobody waits for the
  /// folder where that is known.
  void _startOnKnown(String id) {
    final read = ref.container.read;
    if (read(activeConversationProvider) != null ||
        read(pendingFolderIdProvider) != id) {
      return;
    }
    final cached = read(foldersProvider).value
        ?.where((folder) => folder.id == id)
        .firstOrNull;
    // Changed here since, the folder's own row says it first.
    final names = cached?.data == null
        ? _named[(read(activePersonProvider), id)]
        : cached!.projectModelIds;
    final listed = read(modelsProvider).value;
    if (names == null || names.isNotEmpty && listed == null) {
      return forgetLastChatsModel(read);
    }
    final own = folderUsableDefaultModels(names, listed ?? const []).firstOrNull;
    if (own == null) state?._leaveDefault();
    own == null ? startOnKnownDefault(read) : _take(id, own);
    if (read(selectedModelProvider) != null) {
      state?._end();
      state = null;
    }
  }

  /// Takes the first of [saved], which folder [id] said just now, that the list at
  /// hand offers. Nobody waits for a list that is just read again: it changes the
  /// model still, unless something is written by then.
  void _takeListed(String id, List<String> saved) {
    final listed = ref.container.read(modelsProvider).value ?? const [];
    final own = folderUsableDefaultModels(saved, listed).firstOrNull;
    if (own == null || !_take(id, own)) return;
    state?._end();
    state = null;
  }

  /// The folder has no model of its own any more: the default may take the place
  /// of the one it said, unless something is written for that.
  void _saysNone() {
    if (!newChatKeepsItsModel(ref.container.read)) _said = null;
    state?._leaveDefault();
  }

  /// Runs [take], which takes a default, unless the new chat is on the model that
  /// its folder said, and that is offered still.
  void unlessSaid(void Function() take) => _isOnSaid ? null : take();

  bool get _isOnSaid {
    final read = ref.container.read;
    final said = _said;
    if (said == null) return false;
    final (folder, model) = said;
    return read(activeConversationProvider) == null &&
        read(pendingFolderIdProvider) == folder &&
        !_isPickedForGood(read) &&
        read(selectedModelProvider)?.id == model.id &&
        (read(modelsProvider).value?.any((one) => one.id == model.id) ?? true);
  }

  /// Whether what [lookup] finds would still be taken.
  bool counts(FolderModelLookup lookup) {
    if (!ref.mounted) return false;
    final read = ref.container.read;
    final owner = lookup._owner;
    return read(activeConversationProvider) == null &&
        read(pendingFolderIdProvider) == lookup._id &&
        waitingModel(read) == null &&
        (owner == null ||
            openWebUiConversationSelectionOwnerIsCurrent(ref, owner)) &&
        !_isPickedForGood(read);
  }

  /// Runs [look], which asks folder [id] and takes its answer while it
  /// [counts]. Who waits is told once that is over, or no longer counts, or
  /// [kFolderModelWait] has passed, whichever comes first.
  Future<void> _during(
    String id,
    Future<void> Function(bool Function() counts) look,
  ) async {
    _said = null;
    _asked = (id, ref.container.read(openWebUiAuthSessionEpochProvider));
    final lookup = FolderModelLookup._(
      id,
      owner: captureOpenWebUiConversationSelectionOwner(ref),
    );
    // Nobody waits for an answer that would not be taken.
    if (counts(lookup)) state = lookup;
    void end() {
      lookup._end();
      if (ref.mounted && identical(state, lookup)) state = null;
    }

    void check() {
      if (!counts(lookup)) end();
    }

    final late = Timer(kFolderModelWait, end);
    final watches = [
      for (final provider in <ProviderListenable<Object?>>[
        activeConversationProvider,
        pendingFolderIdProvider,
        isManualModelSelectionProvider,
        selectedModelProvider,
        waitingModelProvider,
        openWebUiAuthSessionEpochProvider,
        apiServiceProvider,
      ])
        ref.container.listen(provider, (_, _) => check()),
    ];
    try {
      await look(() => counts(lookup));
    } finally {
      late.cancel();
      for (final watch in watches) {
        watch.close();
      }
      end();
    }
  }
}

/// Waits until it is known whether the new chat's folder has a model for it
/// ([FolderModelLookups]). Null when nobody asks the folder: the model shown is
/// the new chat's.
Future<void> Function()? folderModelToCome(ChatModelRead read) {
  final lookup = read(folderModelLookupProvider);
  return lookup == null ? null : () => lookup._over.future;
}

/// Waits until it is known that the new chat's folder leaves it to the default. Null
/// where the default may be shown now.
Future<void> Function()? folderBeforeDefault(ChatModelRead read) {
  final lookup = read(folderModelLookupProvider);
  return lookup == null || lookup._leavesDefault.isCompleted
      ? null
      : () => lookup._leavesDefault.future;
}

/// The models of the account, of which those a folder saved are looked for: the
/// list there is, if it has them all, though it is just read again. A new chat
/// waits for no list it can do without.
Future<List<Model>> _modelsWith(dynamic ref, List<String> saved) async {
  final known = (ref.read(modelsProvider) as AsyncValue<List<Model>>).value;
  if (known != null) {
    final ids = {
      for (final model in folderDefaultModelCandidates(known)) model.id,
    };
    if (ids.containsAll(saved)) return known;
  }
  return await ref.read(modelsProvider.future) as List<Model>;
}
