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

/// The service of the Default Model in Settings, where that is a Direct or Hermes
/// one that counts: its connection is on and has not said that it is gone.
/// [unread], it can't be used yet, and no other service takes its place. None while
/// an Open WebUI account is in use, whose server has a default of its own.
typedef _SetDefault = ({PreferredBackend backend, bool unread});

final _setDefaultProvider = Provider<_SetDefault?>(
  (ref) => _openWebUiDefaults(ref) ? null : ref.watch(_chosenServiceProvider),
);

/// The same with any account: what Settings says of the Default Model.
final _chosenServiceProvider = Provider<_SetDefault?>((ref) {
  final id = ref.watch(
    appSettingsProvider.select((settings) => settings.defaultModel ?? ''),
  );
  final profileId = DirectModelId.decode(id)?.profileId;
  final isHermes = id.startsWith(kHermesModelIdPrefix);
  if (!isHermes && profileId == null) return null;
  if (isHermes) {
    final (:enabled, :usable, :lists) = ref.watch(
      hermesConfigProvider.select(
        (config) => (
          enabled: config.enabled,
          usable: config.isUsable,
          lists: config.mode == HermesBackendMode.desktopGateway,
        ),
      ),
    );
    if (id != kHermesDefaultModelId && !lists) return null;
    if (!usable) {
      return enabled && ref.watch(hermesSecretsLoadingProvider)
          ? (backend: PreferredBackend.hermes, unread: true)
          : null;
    }
    if (id == kHermesDefaultModelId) {
      return (backend: PreferredBackend.hermes, unread: false);
    }
    final offered = ref.watch(_gatewayModelsProvider);
    return offered == null || offered.any((model) => model.id == id)
        ? (backend: PreferredBackend.hermes, unread: offered == null)
        : null;
  }
  final discovery = ref.watch(directModelDiscoveryProvider);
  final read = discovery.value;
  if (read?.models.any((model) => model.id == id) ?? false) {
    return (backend: PreferredBackend.direct, unread: false);
  }
  final isOn = _isOnDirect(ref, profileId!);
  return isOn && _directUnread(discovery, profileId)
      ? (backend: PreferredBackend.direct, unread: true)
      : null;
});

/// Whether the Direct connection [profileId] hasn't said what it offers. What is
/// known while others are still asked can lack the whole connection: the list kept
/// on the device, or the one from before it was turned on.
bool _directUnread(
  AsyncValue<DirectModelDiscoveryState> discovery,
  String profileId,
) {
  final read = discovery.value;
  return read == null ||
      read.errorsByProfile.containsKey(profileId) ||
      (discovery.isLoading || read.isRefreshing) &&
          !read.models.any(
            (model) => DirectModelId.decode(model.id)?.profileId == profileId,
          );
}

/// Whether the Direct connection [profileId] is on, or that is still read.
bool _isOnDirect(Ref ref, String profileId) {
  final profiles = ref.watch(effectiveDirectConnectionProfilesProvider);
  return profiles.isLoading ||
      (profiles.value?.any((p) => p.id == profileId && p.isUsable) ?? false);
}

/// Whether new chats go by Open WebUI's default. While the sign-in is still read,
/// that is so where setup chose no other service.
bool _openWebUiDefaults(Ref ref) {
  if (ref.watch(primaryAccountKindProvider) == PrimaryAccountKind.libreChat) {
    return false;
  }
  final auth = ref.watch(_modelAuthReadinessProvider);
  final preferred = ref.watch(preferredBackendProvider);
  if (auth.loading) {
    return preferred == PreferredBackend.owui ||
        preferred == PreferredBackend.unset;
  }
  return !_shouldUseAccountlessModelSelection(
    isAuthenticated: auth.authenticated,
    isAuthLoading: false,
    authStatus: auth.status,
    preferredBackend: preferred,
    hasApiService: ref.watch(apiServiceProvider) != null,
  );
}

/// The models the Hermes gateway in use offers, as it said last; null until it has.
final _gatewayModelsProvider = NotifierProvider<_GatewayModels, List<Model>?>(
  _GatewayModels.new,
);

class _GatewayModels extends Notifier<List<Model>?> {
  ({Object? service, List<Model> models})? _last;

  @override
  List<Model>? build() {
    final service = ref.watch(hermesApiServiceProvider);
    final listed = ref.watch(hermesDesktopModelsProvider).asData;
    if (listed != null) _last = (service: service, models: listed.value);
    final last = _last;
    return last != null && identical(last.service, service)
        ? last.models
        : null;
  }
}

/// [_setDefaultProvider] where [id] is that default: a model picked by hand, and
/// the chat that is open, go by their own.
_SetDefault? _setDefault(ChatModelRead read, String? id) =>
    id != null &&
        id == read(appSettingsProvider).defaultModel &&
        !isNativeHermesConversation(read(activeConversationProvider))
    ? read(_setDefaultProvider)
    : null;

/// [accountlessSelection] among [models], after the Default Model in Settings and
/// only then after what was chosen at setup.
Model? _accountlessChoice(Ref ref, Iterable<Model> models, Model? current) {
  final id = _accountlessDefaultModelId(ref, current);
  final set = _setDefault(ref.container.read, id);
  return accountlessSelection(
    models: models,
    current: current,
    preferredBackend: set?.backend ?? ref.read(preferredBackendProvider),
    preferredModelId: id,
    unread: set?.unread ?? false,
  );
}

/// The service that new chats start on without an account: the one of the
/// Default Model somebody set, and only without that the one chosen at setup.
final newChatBackendProvider = Provider<PreferredBackend>(
  (ref) =>
      ref.watch(_setDefaultProvider)?.backend ??
      ref.watch(preferredBackendProvider),
);

/// Whether the Default Model in Settings can't be used yet.
bool defaultModelUnread(ChatModelRead read) =>
    read(_setDefaultProvider)?.unread ?? false;

/// Whether the Direct or Hermes connection of the Default Model in Settings is on
/// and hasn't said yet what it offers, with an account as without one. What it
/// offered in the run before says nothing of that.
bool chosenServiceUnread(ChatModelRead read) =>
    read(_chosenServiceProvider)?.unread ?? read(_unsaidForSettingsProvider);

/// What only Settings goes by: new chats take another model by then.
final _unsaidForSettingsProvider = Provider<bool>((ref) {
  final id = ref.watch(
    appSettingsProvider.select((settings) => settings.defaultModel ?? ''),
  );
  if (id.isEmpty ||
      id.startsWith(kHermesModelIdPrefix) ||
      id.startsWith(kLibreChatModelIdPrefix)) {
    return false;
  }
  final discovery = ref.watch(directModelDiscoveryProvider);
  final fromLastRun = discovery.value?.isFromLastRun ?? false;
  final profileId = DirectModelId.decode(id)?.profileId;
  if (profileId != null) {
    final known = ref.watch(effectiveDirectConnectionProfilesProvider).value;
    return known?.any((profile) => profile.id == profileId) ?? false
        ? fromLastRun && _isOnDirect(ref, profileId)
        : ref.watch(_accountConnectionsUnreadProvider);
  }
  // Saved as Open WebUI knows it, it can be a model of a connection kept there.
  if (ref.watch(_accountConnectionsUnreadProvider)) return true;
  final kept = ref.watch(openWebUiDirectConnectionsProvider).value;
  return kept?.compatibleProfiles.any((profile) {
        final prefix = profile.modelIdPrefix?.trim() ?? '';
        return profile.isUsable &&
            (prefix.isEmpty || id.startsWith('$prefix.')) &&
            (fromLastRun || _directUnread(discovery, profile.id));
      }) ??
      false;
});

/// Whether the Open WebUI account has yet to say which Direct connections it keeps.
final _accountConnectionsUnreadProvider = Provider<bool>((ref) {
  final auth = ref.watch(_modelAuthReadinessProvider);
  if (auth.loading) return true;
  if (!auth.authenticated) return false;
  if (ref.watch(openWebUiDirectConnectionsAvailableProvider)) {
    final kept = ref.watch(openWebUiDirectConnectionsProvider);
    return kept.isLoading || kept.hasError;
  }
  // Open WebUI 0.13.4 and later keep none, and leave this out.
  final config = ref.watch(backendConfigProvider).value;
  // The one kept can be that of the server used before.
  return config == null ||
      config.serverId != ref.watch(apiServiceProvider)?.serverConfig.id ||
      (config.enableDirectConnections ?? false);
});

/// The Hermes model that new chats start on: the Default Model in Settings while
/// the gateway offers it, else [current], else the connection's agent. Null while
/// that is not known.
Model? hermesModelForNewChat(ChatModelRead read, {Model? current}) {
  final config = read(hermesConfigProvider);
  if (!config.isUsable) return null;
  final id = read(appSettingsProvider).defaultModel;
  final set = _setDefault(read, id);
  final agent = hermesSyntheticModel(name: config.name);
  if (current != null && read(isManualModelSelectionProvider) ||
      set?.backend != PreferredBackend.hermes) {
    return current != null && isHermesModel(current) ? current : agent;
  }
  return accountlessSelection(
    models: [
      agent,
      if (id != kHermesDefaultModelId) ...?read(_gatewayModelsProvider),
    ],
    current: current,
    preferredBackend: PreferredBackend.hermes,
    preferredModelId: id,
    unread: set!.unread,
  );
}

bool _signedInWithClient(ChatModelRead read) =>
    read(_modelAuthReadinessProvider).authenticated &&
    read(apiServiceProvider) != null;

/// The model new chats start on, as far as that is known without asking
/// anybody: the Default Model of Settings, else the one the account's server
/// named last, also in the run before. Null where nothing is known, where what it was is not offered,
/// and without an account and a Default Model, when new chats go on with the
/// model used last.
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
            read(_setDefaultProvider) != null ||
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

/// The Default Model somebody set, which New Chat starts on, as far as it is among
/// [listed]: the one of Conduit's settings, else the one of the account's. The pickers
/// have the same one at hand in their first list.
Model? newChatsDefault(ChatModelRead read, List<Model> listed) {
  Model? offered(String? id) => id == null || id.isEmpty
      ? null
      : read(directModelRegistryProvider)
                .resolveOpenWebUiWireModel(listed, id) ??
            listed
                .where((model) => model.id == id && !model.isHidden)
                .firstOrNull;
  final own = offered(read(appSettingsProvider).defaultModel);
  if (own != null || !read(openWebUiAccountAvailableProvider)) return own;
  return offered(read(personalizationSettingsProvider).value?.defaultModelId);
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

/// Offers [model] to what is on show. A new chat that takes it was given it by
/// the app.
void _give(ChatModelRead read, Model model) {
  read(selectedModelProvider.notifier).offer(model);
  if (read(activeConversationProvider) == null &&
      read(selectedModelProvider)?.id == model.id) {
    noteGivenModel(read, model);
  }
}

/// Has the new chat on show name the default at once ([knownDefaultModel]), or
/// none: never the model of the chat before. A model of its own stays, and so
/// does one that something is written for ([newChatKeepsItsModel]).
void startOnKnownDefault(ChatModelRead read) {
  if (read(activeConversationProvider) != null || newChatKeepsItsModel(read)) {
    return;
  }
  if (knownDefaultModel(read) case final known?) {
    _give(read, known);
  } else {
    forgetLastChatsModel(read);
  }
}

/// Which model the new chat on show starts on is not known: it names none, but
/// for one it was given itself.
void forgetLastChatsModel(ChatModelRead read) {
  if (read(activeConversationProvider) == null &&
      (_signedInWithClient(read) || defaultModelUnread(read)) &&
      !read(reviewerModeProvider) &&
      !read(_givenModelProvider)._stands(read) &&
      !chatOwnsSelection(read)) {
    read(selectedModelProvider.notifier).clear();
  }
}

/// Whether the new chat on show stays on the model it was given though its
/// server names another by now: something is written in it, or on its way.
bool newChatKeepsItsModel(ChatModelRead read) {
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
///
/// Words written under it would keep it from the model of the folder that the new
/// chat goes in: until that has said whether it has one, nothing is shown.
void _offerDefault(Ref ref, Model model) {
  final read = ref.container.read;
  _noteDefault(read, model);
  if (folderBeforeDefault(read) case final folder?) {
    final answers = read(_defaultAnswersProvider);
    unawaited(folder().then((_) => answers.applyKnown(model)));
  } else if (!newChatKeepsItsModel(read)) {
    _give(read, model);
  }
}

/// What was asked of the server's default, and what of that was answered. An
/// answer can come once nobody waits for it: it is still the last word.
final class _DefaultAnswers {
  _DefaultAnswers(this._ref);

  /// Its own: the one that asked may be over by then.
  final Ref _ref;
  int _asked = 0;

  /// The newest question that was answered.
  int get answered => _answered;
  int _answered = 0;

  int ask() => ++_asked;

  /// [model] answers [question]: it is known from now on, and kept, whatever is
  /// selected. False where something newer was answered before.
  bool hears(int question, Model model) {
    if (question < _answered) return false;
    _answered = question;
    final read = _ref.container.read;
    _noteDefault(read, model);
    if (ModelService.of(model).isOpenWebUi) {
      unawaited(
        read(optimizedStorageServiceProvider)
            .saveLocalDefaultModel(model)
            .catchError((Object _) {}),
      );
    }
    return true;
  }

  Future<bool>? _asksAgain;

  /// [askServersDefaultAgain], once at a time.
  Future<bool> askAgain() =>
      _asksAgain ??= _askAgain().whenComplete(() => _asksAgain = null);

  Future<bool> _askAgain() async {
    final read = _ref.container.read;
    final api = read(apiServiceProvider);
    final listed = read(modelsProvider).value;
    if (api == null ||
        listed == null ||
        !_signedInWithClient(read) ||
        !read(isOnlineProvider) ||
        read(preferredBackendProvider) == PreferredBackend.direct ||
        read(primaryAccountKindProvider) == PrimaryAccountKind.libreChat ||
        newChatsDefault(read, listed) != null ||
        // It is on its way already.
        read(defaultModelProvider).isLoading) {
      return false;
    }
    final owner = captureOpenWebUiCacheOwnership(_ref, api: api);
    final isFrom = _defaultIsFrom(read);
    bool counts() => asksTheSame(owner, isFrom);
    if (!counts()) return false;
    final question = ask();
    String? known() => knownDefaultModel(read)?.id;
    final before = known();
    try {
      final model = await _askServersDefault(
        read,
        api,
        counts,
        known: before != null,
      );
      if (model == null || !counts() || !hears(question, model)) return false;
      apply(question, model, counts);
    } on Object catch (error) {
      DebugLogger.warning(
        'default-not-asked-again',
        scope: 'models/default',
        data: {'errorType': error.runtimeType.toString()},
      );
      return false;
    }
    return known() != before;
  }

  /// Whether the default would still be asked for the same account and from the
  /// same settings.
  bool asksTheSame(OpenWebUiCacheOwnershipSnapshot? owner, Object isFrom) =>
      _ref.mounted &&
      owner != null &&
      openWebUiCacheOwnershipIsCurrent(_ref, owner) &&
      !_ref.read(reviewerModeProvider) &&
      _defaultIsFrom(_ref.container.read) == isFrom;

  /// [model] answered [question] once nobody waited for it any more: a new chat
  /// that nothing was done in takes it. One whose folder is still asked for its own
  /// model takes it after that, while the answer [counts] and is the last one.
  void apply(int question, Model model, bool Function() counts) {
    if (!counts() || question != _answered) return;
    final read = _ref.container.read;
    if (folderBeforeDefault(read) case final folder?) {
      unawaited(folder().then((_) => apply(question, model, counts)));
      return;
    }
    _apply(model);
  }

  /// The same for one that waited for the folder, while it is the default still.
  void applyKnown(Model model) {
    if (!_ref.mounted) return;
    final read = _ref.container.read;
    final last = read(_lastDefaultsProvider)[read(activePersonProvider)];
    if (last != (_defaultIsFrom(read), model.id)) return;
    if (folderBeforeDefault(read) case final folder?) {
      unawaited(folder().then((_) => applyKnown(model)));
      return;
    }
    _apply(model);
  }

  void _apply(Model model) {
    final read = _ref.container.read;
    if (read(activeConversationProvider) == null &&
        !read(isManualModelSelectionProvider) &&
        !chatOwnsSelection(read) &&
        !newChatKeepsItsModel(read)) {
      _give(read, model);
    }
  }
}

final _defaultAnswersProvider = Provider(_DefaultAnswers.new);

/// Asks the account's server once more which model is its default, as a new chat
/// starts: an administrator can have named another since. What is known of it stands
/// meanwhile, and a model somebody picked stays. Whether another one is known by then;
/// nothing is asked where a Default Model is set, which comes first.
Future<bool> askServersDefaultAgain(ChatModelRead read) =>
    read(_defaultAnswersProvider).askAgain();
