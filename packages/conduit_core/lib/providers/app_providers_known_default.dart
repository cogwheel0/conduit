part of 'app_providers.dart';

/// Each person's default model as it was last worked out, and from what. With
/// anything else chosen since, it says nothing: that is another default.
final _lastDefaultsProvider = Provider((_) => <Object, (Object, String)>{});

Object _defaultIsFrom(ChatModelRead read) =>
    (read(preferredBackendProvider), read(appSettingsProvider).defaultModel);

void _noteDefault(ChatModelRead read, Model model) =>
    read(_lastDefaultsProvider)[read(activePersonProvider)] = (
      _defaultIsFrom(read),
      model.id,
    );

/// [kept] is the default as the device kept it from the run before: it is known
/// until there is an answer in this one.
void _noteKeptDefault(ChatModelRead read, Model? kept) {
  if (kept != null &&
      !read(_lastDefaultsProvider).containsKey(read(activePersonProvider))) {
    _noteDefault(read, kept);
  }
}

bool _signedInWithClient(ChatModelRead read) =>
    read(_modelAuthReadinessProvider).authenticated &&
    read(apiServiceProvider) != null;

/// The model new chats start on, as far as that is known without asking
/// anybody: the Default Model of Settings, else the one the account's server
/// named last, also in the run before. Null where nothing is known, where what it was is not offered,
/// and without an account, whose new chats go on with the model used last.
Model? knownDefaultModel(ChatModelRead read) {
  final signedIn = _signedInWithClient(read);
  final chosen = read(appSettingsProvider).defaultModel ?? '';
  if (!signedIn &&
          (chosen.isEmpty || read(_modelAuthReadinessProvider).loading) ||
      read(reviewerModeProvider)) {
    return null;
  }
  final listed = read(modelsProvider).value;
  if (listed == null) return null;
  final offered = listed.where((model) => !model.isHidden);
  if (chosen.isNotEmpty) {
    final model =
        read(directModelRegistryProvider)
            .resolveOpenWebUiWireModel(listed, chosen) ??
        offered.where((model) => model.id == chosen).firstOrNull;
    final preferred = read(preferredBackendProvider);
    if (model != null &&
        (signedIn ||
            preferred != PreferredBackend.hermes &&
                _matchesPreferredBackend(model, preferred))) {
      return model;
    }
  }
  if (!signedIn) return null;
  return switch (read(_lastDefaultsProvider)[read(activePersonProvider)]) {
    (final from, final id) when from == _defaultIsFrom(read) =>
      offered.where((model) => model.id == id).firstOrNull,
    _ => null,
  };
}

/// The model that the app gave the new chat on show, as nobody picked one.
final class _GivenModel {
  Object? _conversation;
  String? _id;

  /// Whether the new chat on show is on it.
  bool _stands(ChatModelRead read) =>
      _id != null &&
      read(activeConversationProvider) == null &&
      identical(
        _conversation,
        read(chatPicksSessionProvider.notifier).conversation,
      ) &&
      read(selectedModelProvider)?.id == _id;
}

final _givenModelProvider = Provider((_) => _GivenModel());

/// The app gives the new chat on show [model], until its server says otherwise
/// ([newChatKeepsItsModel]).
void noteGivenModel(ChatModelRead read, Model model) {
  read(_givenModelProvider)
    .._conversation = read(chatPicksSessionProvider.notifier).conversation
    .._id = model.id;
}

/// Has the new chat on show name the default at once ([knownDefaultModel]), or
/// none: never the model of the chat before. A model of its own stays.
void startOnKnownDefault(ChatModelRead read) {
  if (read(activeConversationProvider) != null) return;
  final selection = read(selectedModelProvider.notifier);
  if (knownDefaultModel(read) case final known?) {
    noteGivenModel(read, known);
    selection.offer(known);
  } else {
    forgetLastChatsModel(read);
  }
}

/// Which model the new chat on show starts on is not known: it names none, but
/// for one it was given itself.
void forgetLastChatsModel(ChatModelRead read) {
  if (read(activeConversationProvider) == null &&
      _signedInWithClient(read) &&
      !read(reviewerModeProvider) &&
      !read(_givenModelProvider)._stands(read) &&
      !chatOwnsSelection(read)) {
    read(selectedModelProvider.notifier).clear();
  }
}

/// Whether the new chat on show stays on the model it was given though its
/// server names another by now: something is written in it, or on its way.
bool newChatKeepsItsModel(ProviderContainer container) {
  final read = container.read;
  final given = read(_givenModelProvider);
  return given._stands(read) &&
      (read(modelsProvider).value?.any((model) => model.id == given._id) ??
          false) &&
      (read(messageBoxesProvider).beginNewChat ||
          read(draftBoxesProvider).heldInNewChat ||
          read(chatMessagesProvider.exists) &&
              read(chatMessagesProvider).isNotEmpty);
}

/// [model] is the default now: for the new chats to come, and for the one on
/// show unless that [newChatKeepsItsModel].
void _offerDefault(Ref ref, Model model) {
  final read = ref.container.read;
  _noteDefault(read, model);
  if (newChatKeepsItsModel(ref.container)) return;
  if (read(activeConversationProvider) == null) noteGivenModel(read, model);
  read(selectedModelProvider.notifier).offer(model);
}
