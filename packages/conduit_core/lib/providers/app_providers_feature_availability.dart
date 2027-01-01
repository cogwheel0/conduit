part of 'app_providers.dart';

// Conversation Suggestions provider
@Riverpod(keepAlive: true)
Future<List<String>> conversationSuggestions(Ref ref) async {
  final api = ref.watch(apiServiceProvider);
  if (api == null) return [];

  try {
    return await api.getSuggestions();
  } catch (e) {
    DebugLogger.error('suggestions-failed', scope: 'suggestions', error: e);
    return [];
  }
}

/// Thrown for a permission answer that no longer belongs to the signed-in
/// account, so it is never mistaken for that account's policy.
final class StaleUserPermissionsException implements Exception {
  const StaleUserPermissionsException();

  @override
  String toString() =>
      'The permissions answered for an earlier account or session.';
}

// Server features and permissions
//
// The answer belongs to one server, API, account and sign-in session. The API
// object survives an account switch or a re-login on the same server, so the
// auth-session epoch and the user are watched (a change rebuilds this) and the
// request carries the auth snapshot taken before it was sent: it is refused
// rather than dispatched with a later account's token. The answer is compared
// again after the await, because a rebuild does not stop an old request.
//
// A request that fails (including a stale one) surfaces as an error instead of
// an empty map: new controllers that gate writes on a permission fail closed on
// it, while a successful response that merely omits a flag still means "allowed"
// per the web client. Feature availability keeps treating an error like an empty
// answer (`orElse: true`), so its behavior is unchanged.
//
// Riverpod would otherwise retry a throwing provider with backoff while keeping
// it in the loading state, so an awaiting controller would hang rather than
// fail closed. A new session rebuilds it; [UserPermissionsRereads] brings what
// changes during one.
Duration? _doNotRetryUserPermissionsRead(int retryCount, Object error) => null;

/// Stands in for the permissions while there is no client to ask.
final _notAsked = Map<String, dynamic>.unmodifiable(const {});

@Riverpod(keepAlive: true, retry: _doNotRetryUserPermissionsRead)
FutureOr<Map<String, dynamic>> userPermissions(Ref ref) {
  final api = ref.watch(apiServiceProvider);
  final epoch = ref.watch(openWebUiAuthSessionEpochProvider);
  final userId = ref.watch(currentUserProvider2.select((user) => user?.id));
  final rereads = ref.read(userPermissionsRereadsProvider);
  // At once, so that nobody sees it load.
  return rereads._take((api, epoch, userId)) ??
      _readUserPermissions(ref, api, epoch, userId, rereads);
}

Future<Map<String, dynamic>> _readUserPermissions(
  Ref ref,
  ApiService? api,
  Object epoch,
  String? userId,
  UserPermissionsRereads rereads,
) async {
  if (api == null) return _notAsked;
  final authSnapshot = api.captureAuthSnapshot();

  try {
    final permissions = await api.getUserPermissions(
      authSnapshot: authSnapshot,
    );
    if (!ref.mounted ||
        !identical(api, ref.read(apiServiceProvider)) ||
        !identical(epoch, ref.read(openWebUiAuthSessionEpochProvider)) ||
        userId != ref.read(currentUserProvider2)?.id) {
      throw const StaleUserPermissionsException();
    }
    rereads._readBy((api, epoch, userId), permissions);
    return permissions;
  } catch (e) {
    DebugLogger.error('permissions-failed', scope: 'permissions', error: e);
    rethrow;
  }
}

final userPermissionsRereadsProvider = Provider<UserPermissionsRereads>((ref) {
  final rereads = UserPermissionsRereads._(ref);
  final lifecycle = ref.watch(appLifecycleProvider).changes.listen((phase) {
    if (phase == AppLifecyclePhase.resumed) unawaited(rereads.mayHaveChanged());
  });
  ref.onDispose(lifecycle.cancel);
  // On the container, as nobody watches this provider. Weak: no check of the
  // connection starts for it.
  final online = ref.container.listen<bool>(isOnlineProvider, (was, online) {
    if (was == false && online) unawaited(rereads.changed());
  }, weak: true);
  ref.onDispose(online.close);
  return rereads;
});

/// Reads what the account may use again, where anything goes by it: at once
/// when somebody [asked] for what is new, else after a while
/// ([UserPermissionsRereads.freshFor]).
void readRightsAgain(ProviderContainer container, {required bool asked}) {
  if (!container.read(userPermissionsRereadsProvider.exists)) return;
  final rereads = container.read(userPermissionsRereadsProvider);
  unawaited(asked ? rereads.changed() : rereads.mayHaveChanged());
}

/// For Sync Now, and pulling a list down on the phones: reads the account's
/// rights and the models again too, where anything shows them, and the admin's
/// rule a page waits for.
void readOffersAgain(ProviderContainer container) {
  readRightsAgain(container, asked: true);
  container.read(webEmbedServerRuleWaitProvider).askNow();
  if (!container.read(modelsProvider.exists)) return;
  unawaited(container.read(modelsProvider.notifier).readAgain(asked: true));
}

/// Reads the account's permissions again during a session, as an
/// administrator can change them, and with them the server's settings
/// ([backendConfigProvider]), which can switch the same things off.
///
/// The answer in use stays until another one is there: [userPermissions]
/// neither loads nor fails meanwhile, and nobody hears of an equal answer.
class UserPermissionsRereads {
  UserPermissionsRereads._(this._ref);

  /// How long an answer is not asked for again without word of a change.
  static const Duration freshFor = Duration(minutes: 2);

  final Ref _ref;
  (_PermissionsAsker, DateTime)? _lastRead;
  (_PermissionsAsker, Map<String, dynamic>)? _next;
  bool _reading = false;

  /// Whether anybody asked for the permissions yet.
  bool _inUse = false;

  /// What was asked for during a read: null for nothing, true for [changed].
  bool? _wanted;

  /// Ends with the read that follows the one under way, for who asked for it.
  Completer<void>? _following;

  /// The server says that access changed, or can have said so while its socket
  /// was gone, or somebody asks for what is new. Ends with a read that began
  /// after this call.
  Future<void> changed() => _readAgain(true);

  /// The app was away: a change is possible, but nothing points to one.
  Future<void> mayHaveChanged() => _readAgain(false);

  Future<void> _readAgain(bool changed) async {
    if (_reading) {
      _wanted = changed || (_wanted ?? false);
      return (_following ??= Completer()).future;
    }
    _reading = true;
    try {
      for (bool? wanted = changed; wanted != null; wanted = _wanted) {
        _wanted = null;
        final asked = _following;
        _following = null;
        try {
          if (wanted || _isDue) await _read();
        } finally {
          asked?.complete();
        }
        if (!_ref.mounted) return;
      }
    } finally {
      _reading = false;
      _following?.complete();
      _following = null;
    }
  }

  bool get _isDue {
    final last = _lastRead;
    return last == null ||
        last.$1 != _asker ||
        clock.now().difference(last.$2) >= freshFor;
  }

  void _readBy(_PermissionsAsker asker, Map<String, dynamic> answer) {
    _lastRead = (asker, clock.now());
    unawaited(_keepPermissions(asker, answer));
  }

  _PermissionsAsker get _asker => (
    _ref.read(apiServiceProvider),
    _ref.read(openWebUiAuthSessionEpochProvider),
    _ref.read(currentUserProvider2)?.id,
  );

  Future<void> _read() async {
    final asker = _asker;
    final api = asker.$1;
    if (api == null) return;
    _readSettings();
    // Not in use, the first read is still to come.
    if (!_inUse) return;
    final Map<String, dynamic> answer;
    try {
      answer = await api.getUserPermissions(
        authSnapshot: api.captureAuthSnapshot(),
      );
    } catch (e) {
      DebugLogger.warning(
        'permissions-reread-failed',
        scope: 'permissions',
        data: {'error': e.runtimeType.toString()},
      );
      // The answer in use may be out of date: the next return asks again.
      if (_ref.mounted && asker == _asker) _lastRead = null;
      return;
    }
    if (!_ref.mounted || asker != _asker) return;
    _readBy(asker, answer);
    final current = settledServerAnswer(_ref.read(userPermissionsProvider));
    if (const DeepCollectionEquality().equals(current, answer)) return;
    _next = (asker, answer);
    _ref.invalidate(userPermissionsProvider);
  }

  /// Nobody waits for these: what they say now holds until they are here.
  void _readSettings() {
    if (!_ref.read(backendConfigProvider.exists)) return;
    unawaited(
      _ref
          .read(backendConfigProvider.notifier)
          .refresh()
          .catchError(BackendConfigNotifier._logFailure),
    );
  }

  Map<String, dynamic>? _take(_PermissionsAsker asker) {
    _inUse = true;
    final next = _next;
    _next = null;
    return next != null && next.$1 == asker ? next.$2 : null;
  }
}

/// The client, session and account an answer belongs to.
typedef _PermissionsAsker = (ApiService?, Object, String?);

/// Whether the signed-in account may use server memories.
///
/// Mirrors the web client, which offers Personalization to admins and to users
/// whose `features.memories` permission is not explicitly off (missing means
/// allowed). The result is scoped to the current API and auth session, so a
/// permission fetched for one account is never reused for the next. Until
/// the server has said so, or while it can't be asked, its last word counts;
/// without one it is allowed and left to the server, which rejects disallowed
/// requests itself.
final memoriesPermittedProvider = FutureProvider<bool>((ref) {
  if (ref.watch(apiServiceProvider) == null) return false;
  final user = ref.watch(currentUserProvider2);
  if (user?.role == 'admin') return true;

  bool may(Map<String, dynamic> permissions) => _userCanUseFeature(
    user: user,
    permissions: permissions,
    featureKey: 'memories',
  );
  // Not watched while it is waited for: it changes with what is waited for,
  // which would cut this short.
  if (ref.read(accountPermissionsProvider) case final known?) {
    ref.watch(accountPermissionsProvider);
    return may(known);
  }
  // userPermissions logs its failure.
  return ref
      .watch(userPermissionsProvider.future)
      .then(may, onError: (Object _) => true);
});

/// Resolves the memories permission for the account [ownership] was captured
/// for. False when that account is no longer current by the time the answer
/// arrives, so a result is never applied to a different account.
Future<bool> _fetchMemoriesPermitted(
  Ref ref,
  ApiService api,
  User? user,
  OpenWebUiCacheOwnershipSnapshot ownership,
) async {
  if (user?.role == 'admin') {
    return openWebUiCacheOwnershipIsCurrent(ref, ownership);
  }

  final Map<String, dynamic> permissions;
  try {
    permissions = await api.getUserPermissions();
  } catch (error, stackTrace) {
    DebugLogger.error(
      'memory-permission-fetch-failed',
      scope: 'memories',
      error: error,
      stackTrace: stackTrace,
    );
    return openWebUiCacheOwnershipIsCurrent(ref, ownership);
  }
  if (!openWebUiCacheOwnershipIsCurrent(ref, ownership)) return false;
  return _userCanUseFeature(
    user: user,
    permissions: permissions,
    featureKey: 'memories',
  );
}

/// Whether the signed-in account may start calls on the server: true, false,
/// or null when its permissions could not be read and never were.
///
/// Mirrors the web client, which offers calls to admins and to users whose
/// `chat.call` permission is not explicitly off (missing means allowed). The
/// server re-checks this permission throughout a realtime call, so callers
/// gating one treat null as not permitted rather than starting a call the
/// server may end. False when no Open WebUI server is configured.
final chatCallPermittedProvider = FutureProvider<bool?>((ref) async {
  if (ref.watch(apiServiceProvider) == null) return false;
  final user = ref.watch(currentUserProvider2);
  if (user?.role == 'admin') return true;

  final Map<String, dynamic> permissions;
  try {
    permissions = await ref.watch(userPermissionsProvider.future);
  } catch (_) {
    // userPermissions has logged the failure.
    if (!ref.mounted || ref.read(accountPermissionsProvider) == null) {
      return null;
    }
    return openWebUiAccountMay(ref.read, 'call');
  }
  final chat = permissions['chat'];
  if (chat is Map) return _coerceFeatureFlag(chat['call'], fallback: true);
  return true;
});

bool _coerceFeatureFlag(dynamic value, {required bool fallback}) {
  if (value is bool) return value;
  if (value is num) return value != 0;
  if (value is String) {
    switch (value.trim().toLowerCase()) {
      case 'true':
      case '1':
      case 'yes':
        return true;
      case 'false':
      case '0':
      case 'no':
        return false;
    }
  }
  return fallback;
}

bool _userCanUseFeature({
  required User? user,
  required Map<String, dynamic> permissions,
  required String featureKey,
}) {
  if (user?.role == 'admin') {
    return true;
  }

  final features = permissions['features'];
  if (features is Map) {
    return _coerceFeatureFlag(features[featureKey], fallback: true);
  }

  return true;
}

bool _modelSupportsFeature(Model? model, String featureKey) {
  final metadata = model?.metadata;
  final info = metadata?['info'];
  final infoMeta = info is Map ? info['meta'] : null;
  final rootMeta = metadata?['meta'];

  for (final capabilities in <dynamic>[
    if (infoMeta is Map) infoMeta['capabilities'],
    if (rootMeta is Map) rootMeta['capabilities'],
    model?.capabilities,
  ]) {
    if (capabilities is Map && capabilities.containsKey(featureKey)) {
      return _coerceFeatureFlag(capabilities[featureKey], fallback: true);
    }
  }

  return true;
}

/// Reads a provider: `ref.watch` in a build, a container's `read` in a call.
typedef FeatureAvailabilityReader = T Function<T>(
  ProviderListenable<T> provider,
);

/// What the server said, once it is read for this account and session. Null
/// while it is being read,
/// also when that is again, or could not be: an account change invalidates the
/// provider, and the last account's answer stays in it meanwhile. Riverpod
/// can't tell that from [lastServerAnswerWhileRefreshed]'s case.
T? settledServerAnswer<T>(AsyncValue<T> answer) =>
    answer.isLoading || answer.hasError ? null : answer.value;

/// As [settledServerAnswer], but the last answer goes on counting while the
/// same question is asked again (`invalidate`). Only for a provider that no
/// account change invalidates: it must watch what tells the accounts apart.
T? lastServerAnswerWhileRefreshed<T>(AsyncValue<T> answer) =>
    answer.isReloading || answer.hasError ? null : answer.value;

/// What the server last said this account may do, which is what decides whether
/// a feature is offered. It counts while it is read again, and when that fails.
/// Until the first answer of a session it is what the device kept for this
/// person of this account, and null where the server never said it. What
/// another account was told never counts.
final accountPermissionsProvider =
    NotifierProvider<AccountPermissions, Map<String, dynamic>?>(
      AccountPermissions.new,
    );

/// How long what comes from outside the app waits, as the app starts, to hear
/// what the account may do.
const Duration kAccountPermissionsWait = Duration(seconds: 3);

/// Completes once the server has said what this account may do, or could not be
/// asked, and after [kAccountPermissionsWait] at the latest: until it has said
/// so, nothing counts as switched off.
Future<void> accountPermissionsRead(FeatureAvailabilityReader read) async {
  if (accountPermissionsSaid(read)) return;
  try {
    await read(userPermissionsProvider.future).timeout(kAccountPermissionsWait);
  } on Object {
    // Unknown, as before.
  }
}

/// Whether the server has said in this session what the account may do: until
/// then [accountPermissionsProvider] is its word of an earlier one, if any.
bool accountPermissionsSaid(FeatureAvailabilityReader read) =>
    read(_saidPermissionsProvider) != null;

/// That it isn't known whether the account may use something the server has only
/// where [switchedOn] says so; null once it is known. For who would refuse it:
/// this is no refusal.
RightsUnread? accountPermissionsUnread(
  FeatureAvailabilityReader read, {
  required bool? Function(BackendConfig config) switchedOn,
}) {
  final server = read(apiServiceProvider)?.serverConfig.id;
  if (server == null) return null;
  final permissions = read(userPermissionsProvider);
  final config = read(backendConfigProvider);
  final said = config.value;
  // The one kept on the device can be another server's.
  if (said == null || said.serverId != server) {
    return RightsUnread(config.error ?? permissions.error);
  }
  final known =
      switchedOn(said) != true ||
      read(currentUserProvider2)?.role == 'admin' ||
      read(accountPermissionsProvider) != null;
  return known ? null : RightsUnread(permissions.error);
}

class AccountPermissions extends Notifier<Map<String, dynamic>?> {
  @override
  Map<String, dynamic>? build() =>
      ref.watch(_saidPermissionsProvider) ??
      ref.watch(_keptPermissionsProvider);
}

/// What the device kept of the server's last word to this person. It never
/// throws, as every screen hangs on it: where it can't be read, there is none.
final _keptPermissionsProvider = Provider<Map<String, dynamic>?>((ref) {
  if (!PreferencesStore.isReady) return null;
  // Read anew for each session: the one before has kept what it was told.
  ref.watch(openWebUiAuthSessionEpochProvider);
  try {
    final account = ref.watch(
      apiServiceProvider.select((api) => api?.serverConfig.id),
    );
    final userId = ref.watch(currentUserProvider2.select((user) => user?.id));
    if (account == null || userId == null) return null;
    final kept = PreferencesStore.getString(_keptPermissionsKey(account));
    if (kept == null) return null;
    if (jsonDecode(kept) case {
      'user': final String user,
      'permissions': final Map<String, dynamic> permissions,
    } when user == userId) {
      return permissions;
    }
  } catch (error) {
    DebugLogger.warning(
      'kept-permissions-unread',
      scope: 'permissions',
      data: {'error': error.runtimeType.toString()},
    );
  }
  return null;
});

String _keptPermissionsKey(String accountId) =>
    accountScopedPreferenceKey(PreferenceKeys.accountPermissions, accountId);

/// Nobody waits for it, and what goes wrong is only logged: the answer itself
/// is there.
Future<void> _keepPermissions(
  _PermissionsAsker asker,
  Map<String, dynamic> answer,
) async {
  final (api, _, userId) = asker;
  if (api == null || userId == null || !PreferencesStore.isReady) return;
  try {
    final key = _keptPermissionsKey(api.serverConfig.id);
    if (isClearedAccountPreferenceKey(key)) return;
    final now = jsonEncode({'user': userId, 'permissions': answer});
    if (PreferencesStore.getString(key) == now) return;
    await PreferencesStore.put(key, now);
    await removeClearedAccountPreferences([key]);
  } catch (error) {
    DebugLogger.warning(
      'permissions-not-kept',
      scope: 'permissions',
      data: {'error': error.runtimeType.toString()},
    );
  }
}

final _saidPermissionsProvider =
    NotifierProvider<_SaidPermissions, Map<String, dynamic>?>(
      _SaidPermissions.new,
    );

class _SaidPermissions extends Notifier<Map<String, dynamic>?> {
  Object? _session;
  Map<String, dynamic>? _said;

  @override
  Map<String, dynamic>? build() {
    final session = ref.watch(openWebUiAuthSessionEpochProvider);
    final answer = settledServerAnswer(ref.watch(userPermissionsProvider));
    if (answer != null) {
      _session = session;
      _said = identical(answer, _notAsked) ? null : answer;
      return answer;
    }
    return identical(_session, session) ? _said : null;
  }
}

final imageGenerationAvailableProvider = Provider<bool>(
  _imageGenerationAvailable,
);

bool _imageGenerationAvailable(Ref ref) =>
    imageGenerationAvailableFor(ref.watch, ref.watch(selectedModelProvider));

/// Whether a composer offers image generation with [selectedModel]: a window
/// has a model of its own, which need not be the app's selection.
bool imageGenerationAvailableFor(
  FeatureAvailabilityReader read,
  Model? selectedModel,
) => _imageGenerationFor(
  read,
  selectedModel,
  openWebUi: () =>
      _modelSupportsFeature(selectedModel, 'image_generation') &&
      _openWebUiAllowsImageGeneration(read),
);

/// Whether Regenerate on a generated picture asks for a picture again. Only
/// the account's permission refuses it here: with its switch off a server may
/// still edit the question's picture, and it doesn't hold every model to its
/// capabilities.
bool imageRetryAvailableFor(
  FeatureAvailabilityReader read,
  Model? selectedModel,
) => _imageGenerationFor(
  read,
  selectedModel,
  openWebUi: () => _accountMayGenerateImages(read),
);

/// Whether turns with [model] carry none of Open WebUI's feature switches:
/// LibreChat has a tool selection of its own, and so has a Hermes agent.
bool _hasToolsOfItsOwn(Model? model) =>
    model != null && (isLibreChatModel(model) || isHermesModel(model));

bool _imageGenerationFor(
  FeatureAvailabilityReader read,
  Model? selectedModel, {
  required bool Function() openWebUi,
}) {
  if (_hasToolsOfItsOwn(selectedModel)) return false;
  final directBinding = selectedModel == null
      ? null
      : read(directModelRegistryProvider).resolve(selectedModel);
  if (selectedModel != null && hasReservedDirectIdentity(selectedModel)) {
    return directBinding?.source == DirectModelSource.device &&
        selectedModel.capabilities?['openrouter'] == true &&
        selectedModel.capabilities?['image_generation'] == true;
  }

  return openWebUi();
}

/// Whether the signed-in Open WebUI account may generate images, whatever
/// model is selected: the server's switch and the account's permission.
///
/// False without a signed-in Open WebUI account (a Direct or Hermes session
/// has no server to ask), and while nothing is known of its permissions: unlike
/// the composer's gate, which offers the feature meanwhile, this one is false
/// until it is known. The selected model's own rules are
/// [imageGenerationAvailableProvider]'s.
final openWebUiImageGenerationAllowedProvider = Provider<bool>(
  (ref) =>
      ref.watch(openWebUiAccountAvailableProvider) &&
      _userPermissionsKnown(ref) &&
      _openWebUiAllowsImageGeneration(ref.watch),
);

/// Whether it is known what the account may do, if only from before.
bool _userPermissionsKnown(Ref ref) =>
    ref.watch(currentUserProvider2)?.role == 'admin' ||
    ref.watch(accountPermissionsProvider) != null;

/// The Open WebUI server's image generation switch and the account's
/// permission, whatever model is selected. What the server does not say, or
/// could not be read, switches nothing off.
bool _openWebUiAllowsImageGeneration(FeatureAvailabilityReader read) {
  if (_activeServersConfig(read)?.enableImageGeneration == false) return false;
  return _accountMayGenerateImages(read);
}

/// The active server's configuration, null while it isn't known: the one kept
/// on the device may be another server's until this one has answered.
BackendConfig? _activeServersConfig(FeatureAvailabilityReader read) {
  final config = settledServerAnswer(read(backendConfigProvider));
  return config?.serverId == read(activeServerProvider).asData?.value?.id
      ? config
      : null;
}

bool _accountMayGenerateImages(FeatureAvailabilityReader read) =>
    _accountHasFeature(read, 'image_generation', read(currentUserProvider2));

/// What the server doesn't say of the account, or hasn't yet, it may.
bool _accountHasFeature(
  FeatureAvailabilityReader read,
  String featureKey,
  User? user,
) =>
    !demoIsOn(read) &&
    _userCanUseFeature(
      user: user,
      permissions: read(accountPermissionsProvider) ?? const {},
      featureKey: featureKey,
    );

/// Whether Image Generation has a place in the app's settings: not while the
/// server or the account has it switched off.
final openWebUiImageGenerationSwitchedOnProvider = Provider<bool>(
  (ref) => _openWebUiAllowsImageGeneration(ref.watch),
);

/// Whether the selected model's chat may be dictated to: an Open WebUI account
/// may have dictation (`chat.stt`) switched off. A server without a speech
/// engine hides nothing, as the device can listen itself.
final dictationAllowedProvider = Provider<bool>(_dictationAllowed);

bool _dictationAllowed(Ref ref) =>
    dictationAllowedFor(ref.watch, ref.watch(selectedModelProvider));

/// [dictationAllowedProvider] for a given [model].
bool dictationAllowedFor(FeatureAvailabilityReader read, Model? model) =>
    _openWebUiChatAllows(read, model, 'stt');

/// Whether files may be added to a message to [model]: an Open WebUI account
/// may have that (`chat.file_upload`) switched off, and with it, as in its web
/// client, what else the server keeps: notes, knowledge bases and files. Those
/// a message has already still go.
bool attachingAllowedFor(FeatureAvailabilityReader read, Model? model) =>
    _openWebUiChatAllows(read, model, 'file_upload');

/// Whether web pages may be added to a message to [model]: an Open WebUI
/// account may have that (`chat.web_upload`) switched off.
bool webPagesAllowedFor(FeatureAvailabilityReader read, Model? model) =>
    _openWebUiChatAllows(read, model, 'web_upload');

/// Whether the Open WebUI account may ask several models at once
/// (`chat.multiple_models`).
final openWebUiComparisonSwitchedOnProvider = Provider<bool>(
  (ref) => openWebUiAccountMay(ref.watch, 'multiple_models'),
);

/// Whether the Open WebUI account may attach files, and web pages, whatever
/// model is selected.
final openWebUiAttachingSwitchedOnProvider = Provider<bool>(
  (ref) => openWebUiAccountMay(ref.watch, 'file_upload'),
);
final openWebUiWebPagesSwitchedOnProvider = Provider<bool>(
  (ref) => openWebUiAccountMay(ref.watch, 'web_upload'),
);

/// Whether the selected model may be called: an Open WebUI account may have
/// calls (`chat.call`) switched off.
final voiceCallAllowedProvider = Provider<bool>(_voiceCallAllowed);

bool _voiceCallAllowed(Ref ref) =>
    voiceCallAllowedFor(ref.watch, ref.watch(selectedModelProvider));

/// [voiceCallAllowedProvider] for a given [model].
bool voiceCallAllowedFor(FeatureAvailabilityReader read, Model? model) =>
    _openWebUiChatAllows(read, model, 'call');

/// As Open WebUI's composer reads a `chat` permission: an admin has it, and so
/// does an account of which the server doesn't say otherwise. Every other
/// backend's chats have no such permission.
bool _openWebUiChatAllows(
  FeatureAvailabilityReader read,
  Model? model,
  String permission,
) {
  if (model == null || !answeredByOpenWebUi(read, model)) return true;
  return openWebUiAccountMay(read, permission);
}

/// Whether [model]'s chats are the Open WebUI account's, and not Hermes's,
/// LibreChat's, a connection's of this device or an Apple model's.
bool answeredByOpenWebUi(FeatureAvailabilityReader read, Model model) =>
    !isHermesModel(model) &&
    !isLibreChatModel(model) &&
    (!hasReservedDirectIdentity(model) ||
        read(directModelRegistryProvider).resolve(model)?.source ==
            DirectModelSource.openWebUi);

/// Whether the Open WebUI account has `chat.<permission>`: an admin has all of
/// them, and what the server doesn't say, or hasn't yet, is not off.
bool openWebUiAccountMay(FeatureAvailabilityReader read, String permission) {
  // The demo has no server to take them.
  if ((permission == 'file_upload' || permission == 'web_upload') &&
      demoIsOn(read)) {
    return false;
  }
  if (read(currentUserProvider2)?.role == 'admin') return true;
  final chat = read(accountPermissionsProvider)?['chat'];
  return chat is! Map || _coerceFeatureFlag(chat[permission], fallback: true);
}

/// What the Open WebUI account may do with its chats and their messages.
typedef OpenWebUiChatPermissions = ({
  bool delete,
  bool deleteMessage,
  bool edit,
  bool rate,
  bool readAloud,
  bool regenerate,
  bool share,
});

/// Nothing is switched off, as in a chat of any other backend.
const OpenWebUiChatPermissions kEveryChatPermission = (
  delete: true,
  deleteMessage: true,
  edit: true,
  rate: true,
  readAloud: true,
  regenerate: true,
  share: true,
);

/// The active Open WebUI account's [OpenWebUiChatPermissions]. The server
/// itself refuses only to delete, to share and to read aloud; the rest its web
/// client only hides, and so do we.
final openWebUiChatPermissionsProvider = Provider<OpenWebUiChatPermissions>((
  ref,
) {
  bool may(String permission) => openWebUiAccountMay(ref.watch, permission);
  return (
    delete: may('delete'),
    deleteMessage: may('delete_message'),
    edit: may('edit'),
    rate:
        _activeServersConfig(ref.watch)?.enableMessageRating != false &&
        may('rate_response'),
    readAloud: may('tts'),
    regenerate: may('regenerate_response'),
    share: may('share'),
  );
});

/// Whether the Open WebUI account may have its server transcribe, whatever
/// model is selected.
final openWebUiDictationSwitchedOnProvider = Provider<bool>(
  (ref) => openWebUiAccountMay(ref.watch, 'stt'),
);

/// Whether the Open WebUI account may make calls, whatever model is selected.
final openWebUiCallsSwitchedOnProvider = Provider<bool>(
  (ref) => openWebUiAccountMay(ref.watch, 'call'),
);

/// How the selected Direct model would search the web, or `null` when the
/// selected model is not a Direct model.
final selectedDirectWebSearchModeProvider = Provider<DirectWebSearchMode?>(
  _selectedDirectWebSearchMode,
);

DirectWebSearchMode? _selectedDirectWebSearchMode(Ref ref) =>
    directWebSearchModeOf(ref.watch, ref.watch(selectedModelProvider));

/// [selectedDirectWebSearchModeProvider] for a given model.
DirectWebSearchMode? directWebSearchModeOf(
  FeatureAvailabilityReader read,
  Model? selectedModel,
) {
  if (selectedModel == null || !hasReservedDirectIdentity(selectedModel)) {
    return null;
  }
  final binding = read(directModelRegistryProvider).resolve(selectedModel);
  if (binding == null) return DirectWebSearchMode.unavailable;
  return directWebSearchModeFor(binding: binding, model: selectedModel);
}

final webSearchAvailableProvider = Provider<bool>(_webSearchAvailable);

bool _webSearchAvailable(Ref ref) =>
    webSearchAvailableFor(ref.watch, ref.watch(selectedModelProvider));

/// [webSearchAvailableProvider] for a given model.
bool webSearchAvailableFor(
  FeatureAvailabilityReader read,
  Model? selectedModel,
) {
  if (_hasToolsOfItsOwn(selectedModel)) return false;
  final directMode = directWebSearchModeOf(read, selectedModel);
  if (selectedModel != null && directMode != null) {
    // Direct models never fall through to the Open WebUI model checks below:
    // search runs at the provider or on this device, not on the server.
    return switch (directMode) {
      DirectWebSearchMode.unavailable => false,
      DirectWebSearchMode.providerHosted => true,
      // A server-configured connection still answers to that server's web
      // search policy, even though the search itself runs on the device.
      DirectWebSearchMode.onDevice =>
        read(directModelRegistryProvider).resolve(selectedModel)?.source ==
                DirectModelSource.device ||
            _openWebUiAllowsWebSearch(read),
    };
  }

  if (!_modelSupportsFeature(selectedModel, 'web_search')) {
    return false;
  }
  return _openWebUiAllowsWebSearch(read);
}

/// Whether the signed-in Open WebUI account may search the web, whatever
/// model is selected: the server's web search switch and the account's
/// permission.
///
/// False without a signed-in Open WebUI account, and while nothing is known of
/// its permissions (as [openWebUiImageGenerationAllowedProvider]). The selected
/// model's own rules (and a Direct model's search) are
/// [webSearchAvailableProvider]'s.
final openWebUiWebSearchAllowedProvider = Provider<bool>(
  (ref) =>
      ref.watch(openWebUiAccountAvailableProvider) &&
      _userPermissionsKnown(ref) &&
      _openWebUiAllowsWebSearch(ref.watch),
);

/// As [openWebUiWebSearchAllowedProvider], but not hidden while unknown.
final openWebUiWebSearchSwitchedOnProvider = Provider<bool>(
  (ref) => _openWebUiAllowsWebSearch(ref.watch),
);

/// The Open WebUI server's web search switch and the user's permission, known
/// or not as in [_openWebUiAllowsImageGeneration].
bool _openWebUiAllowsWebSearch(FeatureAvailabilityReader read) {
  // The user kept on the device, for a session that doesn't name one yet.
  final kept = read(currentUserProvider).asData?.value;
  return _activeServersConfig(read)?.enableWebSearch != false &&
      _accountHasFeature(
        read,
        'web_search',
        read(currentUserProvider2) ?? kept,
      );
}

/// Tracks whether the folders feature is enabled on the server.
/// When the server returns 403 for folders endpoint, this becomes false.
final foldersFeatureEnabledProvider =
    NotifierProvider<FoldersFeatureEnabledNotifier, bool>(
      FoldersFeatureEnabledNotifier.new,
    );

class FoldersFeatureEnabledNotifier extends Notifier<bool> {
  _FeatureAvailabilityScope? _scope;

  @override
  bool build() {
    _scope = _featureAvailabilityScope(ref);
    return _FeatureAvailabilityCache.read('folders', scope: _scope) ?? true;
  }

  void setEnabled(bool enabled) {
    state = enabled;
    _FeatureAvailabilityCache.write('folders', enabled, scope: _scope);
  }
}

/// Whether folder UI can be offered in the current session.
///
/// Folders are stored on the Open WebUI server, so accountless Direct or
/// Hermes sessions (no signed-in server) have nowhere to create or list them.
final foldersAvailableProvider = Provider<bool>((ref) {
  return ref.watch(openWebUiAccountAvailableProvider) &&
      ref.watch(foldersFeatureEnabledProvider);
});

/// Tracks whether the notes feature is enabled on the server.
/// Set to false when the server refuses the account its notes
/// ([FeatureRefusals.refusesTheFeature]), not while its session has ended.
final notesFeatureEnabledProvider =
    NotifierProvider<NotesFeatureEnabledNotifier, bool>(
      NotesFeatureEnabledNotifier.new,
    );

class NotesFeatureEnabledNotifier extends Notifier<bool> {
  _FeatureAvailabilityScope? _scope;

  @override
  bool build() {
    _scope = _featureAvailabilityScope(ref);
    // The demo has no server to keep them.
    if (demoIsOn(ref.watch)) return false;
    return _FeatureAvailabilityCache.read('notes', scope: _scope) ?? true;
  }

  void setEnabled(bool enabled) {
    state = enabled;
    _FeatureAvailabilityCache.write('notes', enabled, scope: _scope);
  }
}

/// Tracks whether the Channels feature is enabled on the server.
/// Set to false when the server refuses the account its channels, as for notes.
final channelsFeatureEnabledProvider =
    NotifierProvider<ChannelsFeatureEnabledNotifier, bool>(
      ChannelsFeatureEnabledNotifier.new,
    );

class ChannelsFeatureEnabledNotifier extends Notifier<bool> {
  _FeatureAvailabilityScope? _scope;

  @override
  bool build() {
    _scope = _featureAvailabilityScope(ref);
    return _FeatureAvailabilityCache.read('channels', scope: _scope) ?? true;
  }

  void setEnabled(bool enabled) {
    state = enabled;
    _FeatureAvailabilityCache.write('channels', enabled, scope: _scope);
  }
}

/// Tracks whether the Terminal feature has any available servers on the active
/// server, cached per server/user. The terminal tab's visibility is otherwise
/// derived live from [terminalAvailableServersProvider]; this cache lets the tab
/// reflect the last-known state when offline (loading/error) instead of
/// optimistically defaulting to visible — matching notes/channels behavior so a
/// server with terminal disabled doesn't surface the tab offline. The live
/// derivation lives in `terminalTabVisibleProvider` (terminal feature), which
/// writes back here via [setEnabled] whenever the server list resolves.
final terminalFeatureEnabledProvider =
    NotifierProvider<TerminalFeatureEnabledNotifier, bool>(
      TerminalFeatureEnabledNotifier.new,
    );

class TerminalFeatureEnabledNotifier extends Notifier<bool> {
  _FeatureAvailabilityScope? _scope;

  @override
  bool build() {
    _scope = _featureAvailabilityScope(ref);
    return _FeatureAvailabilityCache.read('terminal', scope: _scope) ?? true;
  }

  void setEnabled(bool enabled) {
    state = enabled;
    _FeatureAvailabilityCache.write('terminal', enabled, scope: _scope);
  }
}

_FeatureAvailabilityScope? _featureAvailabilityScope(Ref ref) {
  final activeServerId = ref.watch(
    activeServerProvider.select((value) => value.asData?.value?.id),
  );
  final serverId = activeServerId ?? _FeatureAvailabilityCache.activeServerId();
  if (serverId == null) return null;

  final userId = ref.watch(currentUserProvider2.select((user) => user?.id));
  final tokenUserId = ref.watch(
    authTokenProvider3.select(_featureAvailabilityTokenUserId),
  );
  if (userId != null && userId.isNotEmpty) {
    return _FeatureAvailabilityScope(
      serverId: serverId,
      userId: userId,
      fallbackUserId: tokenUserId,
    );
  }

  if (tokenUserId == null) return null;
  return _FeatureAvailabilityScope(serverId: serverId, userId: tokenUserId);
}

String? _featureAvailabilityTokenUserId(String? token) {
  final trimmed = token?.trim();
  if (trimmed == null || trimmed.isEmpty) return null;
  // The session's, so a renewal keeps the scope (the token's own for a
  // token that names none, as before).
  final session = openWebUiSessionKey(trimmed) ?? trimmed;
  final digest = sha256.convert(utf8.encode(session)).toString();
  return '__token_${digest.substring(0, 24)}';
}

final class _FeatureAvailabilityScope {
  const _FeatureAvailabilityScope({
    required this.serverId,
    required this.userId,
    this.fallbackUserId,
  });

  final String serverId;
  final String userId;
  final String? fallbackUserId;

  String get cacheKey => '$serverId::$userId';

  String? get fallbackCacheKey {
    final fallback = fallbackUserId;
    if (fallback == null || fallback == userId) return null;
    return '$serverId::$fallback';
  }
}

final class _FeatureAvailabilityCache {
  const _FeatureAvailabilityCache._();

  // The nested flag map is stored in shared_preferences as a JSON string. It's
  // read per-feature per-build, so keep the decoded map cached and only re-parse
  // when the underlying string actually changes (e.g. a write here, or an
  // external clear). Keyed by the raw string so a clearAll invalidates it.
  //
  // INVARIANT: [_cachedMap] is treated as READ-ONLY. Reads return it directly
  // (no copy); writes build a fresh deep copy, mutate that, then replace the
  // cache — so a reader can never observe (or corrupt) a half-mutated map and
  // there is no shared-nested-map hazard.
  static String? _cachedRaw;
  static Map<String, dynamic> _cachedMap = const <String, dynamic>{};

  static bool? read(String featureKey, {_FeatureAvailabilityScope? scope}) {
    if (!PreferencesStore.isReady) return null;
    final resolvedScope = scope;
    if (resolvedScope == null) return null;

    final flags = _flags();
    final value = _readFeature(flags, resolvedScope.cacheKey, featureKey);
    if (value != null) return value;

    final fallbackCacheKey = resolvedScope.fallbackCacheKey;
    if (fallbackCacheKey == null) return null;
    final fallbackValue = _readFeature(flags, fallbackCacheKey, featureKey);
    if (fallbackValue == null) return null;
    // Backfill the primary scope so the next read hits directly.
    _writeFeature({resolvedScope.cacheKey}, featureKey, fallbackValue);
    return fallbackValue;
  }

  static void write(
    String featureKey,
    bool enabled, {
    _FeatureAvailabilityScope? scope,
  }) {
    if (!PreferencesStore.isReady) return;
    final resolvedScope = scope;
    if (resolvedScope == null) return;
    _writeFeature(
      {resolvedScope.cacheKey, ?resolvedScope.fallbackCacheKey},
      featureKey,
      enabled,
    );
  }

  static String? activeServerId() {
    if (!PreferencesStore.isReady) return null;
    final value = PreferencesStore.getString(PreferenceKeys.activeServerId);
    if (value == null || value.isEmpty) return null;
    return value;
  }

  /// Read-only decoded flag map (cached by raw string). Callers MUST NOT mutate
  /// the returned map or its nested maps.
  static Map<String, dynamic> _flags() {
    final raw = PreferencesStore.getString(
      PreferenceKeys.serverFeatureAvailability,
    );
    if (raw == null || raw.isEmpty) {
      _cachedRaw = raw;
      _cachedMap = const <String, dynamic>{};
      return _cachedMap;
    }
    if (raw != _cachedRaw) {
      try {
        final decoded = jsonDecode(raw);
        _cachedMap = decoded is Map
            ? decoded.map((key, value) => MapEntry(key.toString(), value))
            : const <String, dynamic>{};
      } catch (_) {
        _cachedMap = const <String, dynamic>{};
      }
      _cachedRaw = raw;
    }
    return _cachedMap;
  }

  static bool? _readFeature(
    Map<String, dynamic> flags,
    String cacheKey,
    String featureKey,
  ) {
    final server = flags[cacheKey];
    if (server is! Map) return null;
    final value = server[featureKey];
    return value is bool ? value : null;
  }

  /// Sets [featureKey] = [enabled] for each of [cacheKeys] and persists. Builds
  /// ONE deep copy of the cached map, mutates it, then replaces the cache — no
  /// redundant per-key reads and no shared-nested-map aliasing.
  static void _writeFeature(
    Set<String> cacheKeys,
    String featureKey,
    bool enabled,
  ) {
    final flags = _deepCopyFlags(_flags());
    for (final cacheKey in cacheKeys) {
      final existing = flags[cacheKey];
      final serverFlags = existing is Map
          ? Map<String, dynamic>.from(existing)
          : <String, dynamic>{};
      serverFlags[featureKey] = enabled;
      flags[cacheKey] = serverFlags;
    }

    final encoded = jsonEncode(flags);
    _cachedRaw = encoded;
    _cachedMap = flags;
    unawaited(
      PreferencesStore.put(
        PreferenceKeys.serverFeatureAvailability,
        encoded,
      ).catchError((Object error, StackTrace stackTrace) {
        DebugLogger.error(
          'feature-cache-write-failed',
          scope: 'features/cache',
          error: error,
          stackTrace: stackTrace,
          data: {'feature': featureKey},
        );
      }),
    );
  }

  static Map<String, dynamic> _deepCopyFlags(Map<String, dynamic> source) {
    return source.map(
      (key, value) => MapEntry(
        key,
        value is Map ? Map<String, dynamic>.from(value) : value,
      ),
    );
  }
}
