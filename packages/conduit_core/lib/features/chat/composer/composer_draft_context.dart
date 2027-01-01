import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/database/daos/composer_drafts_dao.dart'
    show ComposerDraftsDao;
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart'
    show activeLibreChatAccountProvider, libreChatDatabaseProvider;
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/composer/composer_draft_store.dart';
import 'package:conduit_core/features/chat/composer/new_chat_model.dart'
    show waitingModel;
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/services/chat_model_service.dart';
import 'package:conduit_core/features/direct_connections/providers/direct_connection_providers.dart';
import 'package:conduit_core/features/direct_connections/services/direct_model_registry.dart'
    show isLocallyMintedDirectModel;
import 'package:conduit_core/features/hermes/models/hermes_connection_profile.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/features/hermes/providers/hermes_gone_drafts.dart'
    show hermesDraftOwnerProvider;
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_connection_store.dart';
import 'package:conduit_core/features/hermes/services/hermes_local_document_trust_store.dart'
    show kHermesConnectionIdentityMetadataKey;
import 'package:conduit_core/features/hermes/services/hermes_session_provenance.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:riverpod/misc.dart' show ProviderListenable;
import 'package:riverpod/riverpod.dart';

import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart';

typedef ComposerDraftOwner = ({
  String backend,
  String account,
  String principal,
  Object? session,
});

typedef ComposerDraftContext = ({
  ComposerDraftOwner owner,
  String scope,
  String chatId,
  ComposerDraftStore? store,
  bool temporary,
});

typedef ComposerDraftKey = ({
  ComposerDraftOwner owner,
  String scope,
  String chatId,
});

/// Everything kept of the message boxes of a channel and its threads.
String channelDraftScope(String channelId) => 'channel:$channelId';

/// The message box of a channel, or of the thread of message [threadId] in it: kept as
/// a chat's is, in the database of the account the channel is of.
ComposerDraftContext channelDraftContext(
  ComposerDraftRead read, {
  required String channelId,
  String? threadId,
}) {
  final database = demoIsOn(read) ? null : read(appDatabaseProvider);
  return (
    owner: (
      backend: 'channel',
      account: '',
      principal: '',
      session: (
        read(apiServiceProvider),
        read(openWebUiAuthSessionEpochProvider),
      ),
    ),
    scope: channelDraftScope(channelId),
    chatId: threadId ?? channelId,
    store: database == null
        ? null
        : read(_composerDraftStoreProvider(database)),
    temporary: database == null,
  );
}

/// Composers that belong to nothing stored keep input local to the mounted editor and
/// authenticated owner.
ComposerDraftContext ephemeralComposerDraftContext({
  required String scope,
  required String chatId,
  required Object session,
}) => (
  owner: (backend: 'ephemeral', account: '', principal: '', session: session),
  scope: scope,
  chatId: chatId,
  store: null,
  temporary: true,
);

/// Whether drafts of [owner] are the demo's: they are stored nowhere.
bool isDemoDraftOwner(ComposerDraftOwner owner) =>
    owner.backend == 'account' && owner.account.startsWith(_demoAccount);

const _demoAccount = 'demo ';

ComposerDraftKey composerDraftKey(ComposerDraftContext context) =>
    (owner: context.owner, scope: context.scope, chatId: context.chatId);

final _composerDraftStoreProvider =
    Provider.family<ComposerDraftStore, AppDatabase>(
      (ref, database) =>
          ComposerDraftStore(database, going: ref.watch(_goingProvider)),
    );

/// The messages of this run that are on their way or wait, in every store.
final _goingProvider = Provider<Set<String>>((_) => {});

/// The store of the drafts in [database].
ComposerDraftStore composerDraftStoreOf(Ref ref, AppDatabase database) =>
    ref.read(_composerDraftStoreProvider(database));

/// The saved connection that a Hermes [chat]'s session is on, whichever is in use;
/// that one where the chat doesn't say, or its own isn't saved any more. A chat's
/// draft goes by it.
HermesConnectionProfile? hermesConnectionOfChat(
  ComposerDraftRead read,
  Conversation? chat,
) {
  final saved = read(hermesConnectionsProvider);
  if (chat?.metadata[kHermesConnectionIdentityMetadataKey]
      case final String identity) {
    final own = read(hermesConfigProvider.notifier)
        .sessionOwners
        .ownerOf(identity, saved);
    if (own != null) return own;
  }
  final inUse = read(hermesActiveConnectionIdProvider);
  return saved.where((profile) => profile.id == inUse).firstOrNull;
}

/// Where the drafts of the Hermes chats of [draftOwner] are.
({String scope, ComposerDraftStore store}) hermesChatDrafts(
  ComposerDraftRead read,
  String draftOwner,
) => (
  scope: 'hermes:$draftOwner',
  store: read(_composerDraftStoreProvider(read(directLocalDatabaseProvider))),
);

/// Reads a provider: `ref.watch` in [composerDraftContextProvider], or a
/// container's `read` for a host that names the chat itself.
typedef ComposerDraftRead = T Function<T>(ProviderListenable<T> provider);

/// Stored chats use the same account/provenance database as their messages.
/// Draft rows stay outside chat history, sync payloads, and the send queue.
final composerDraftContextProvider = Provider<ComposerDraftContext>(
  openChatDraftContext,
);

/// [composerDraftContextProvider] of the chat open where [ref] is: a chat scope
/// makes its own.
ComposerDraftContext openChatDraftContext(Ref ref) =>
    resolveComposerDraftContext(
      ref.watch,
      active: ref.watch(activeConversationProvider),
      selected: ref.watch(selectedModelProvider),
      pendingFolderId: ref.watch(newChatDraftFolderProvider),
      temporaryEnabled: openChatIsTemporary(ref.watch),
    );

/// Where [active]'s composer draft lives (or a new chat's, in
/// [pendingFolderId], when [active] is null): its owner, scope, chat id and
/// store. [read] reads everything else.
///
/// [composerDraftContextProvider] is this for the chat on screen. The desktop
/// daemon, which keeps no chat on screen, asks it for the chat a window
/// names.
ComposerDraftContext resolveComposerDraftContext(
  ComposerDraftRead read, {
  required Conversation? active,
  required Model? selected,
  required String? pendingFolderId,
  required bool temporaryEnabled,
}) {
  final hermes = active != null
      ? isNativeHermesConversation(active)
      : selected != null && isHermesModel(selected);
  final inUse = hermes ? read(hermesDraftOwnerProvider) : null;
  final connection = hermes && active != null
      ? hermesConnectionOfChat(read, active)
      : null;
  final hermesOwner = connection == null
      ? inUse
      : HermesConnectionStore.draftOwner(connection);
  final ComposerDraftOwner owner = hermes
      ? (
          backend: 'hermes',
          account:
              connection?.id ?? read(hermesActiveConnectionIdProvider) ?? '',
          principal: hermesOwner ?? '',
          session: null,
        )
      : _accountDraftOwner(read);
  final userId = _userId(read);
  // Hermes keeps a session of its own: its id here only looks like a temporary
  // chat's.
  final session =
      hermes &&
      (active?.id.startsWith(kHermesSessionConversationIdPrefix) ?? false);
  final temporary = temporaryEnabled || isUnstoredChat(active) && !session;
  final readOnly =
      active != null &&
      (isSharedLinkChatId(active.id) ||
          conversationUsesOpenWebUiStorage(active) &&
              active.userId != null &&
              active.userId != userId);
  final scope = readOnly
      ? 'readonly'
      : active != null
      ? hermes
            ? 'hermes:$hermesOwner'
            : 'chat'
      : '${hermes ? 'new:hermes:$hermesOwner' : 'new'}:${pendingFolderId ?? ''}';
  AppDatabase? database;
  if (!temporary &&
      !readOnly &&
      !(hermes && hermesOwner == null) &&
      !demoIsOn(read)) {
    if (active != null) {
      if (chatStorageKindOf(active) == ChatStorageKind.libreChat) {
        database = read(libreChatDatabaseProvider);
      } else if (hermes || !conversationUsesOpenWebUiStorage(active)) {
        database = read(directLocalDatabaseProvider);
      } else if (active.userId == null || active.userId == userId) {
        database = read(appDatabaseProvider);
      }
    } else {
      database = _newChatDatabase(
        read,
        hermes: hermes,
        onDevice: () => hermes || _isDirect(read, selected),
      );
    }
  }
  final store = database == null
      ? null
      : read(_composerDraftStoreProvider(database));
  if (connection != null &&
      inUse != null &&
      inUse != hermesOwner &&
      !_isListedHere(read, active!.id)) {
    // Once kept with the connection in use, and seen while it was.
    final listedLater = read(_listedHereProvider);
    store?.takesFrom(
      'hermes:$inUse',
      scope,
      active.id,
      staysThere: () => listedLater(active.id),
    );
  }
  return (
    owner: owner,
    scope: scope,
    chatId: active?.id ?? '',
    store: store,
    temporary: temporary,
  );
}

/// Whether the Hermes in use is known to have a session of the chat [chatId]'s id
/// itself: what is kept with it is that one's then.
bool _isListedHere(ComposerDraftRead read, String chatId) =>
    read(hermesSessionsProvider.exists) &&
    read(
      hermesSessionsProvider.select(
        (listed) =>
            !listed.isLoading &&
            (listed.value?.any(
                  (session) =>
                      chatId ==
                      '$kHermesSessionConversationIdPrefix${session.id}',
                ) ??
                false),
      ),
    );

/// [_isListedHere] for a later moment, when the `read` of now may be over.
final _listedHereProvider = Provider<bool Function(String chatId)>(
  (ref) =>
      (chatId) => _isListedHere(ref.container.read, chatId),
);

/// Whether the host's windows keep their drafts: as plain texts, and one for a new
/// chat, whatever model it is for ([newChatDraftOfAnyModel]).
final windowsKeepDraftsProvider = Provider<bool>((_) => false);

/// Where a host whose windows each show a model of their own keeps a new chat's
/// draft in [folderId]: in one place, whatever model that is.
ComposerDraftContext newChatDraftOfAnyModel(
  ComposerDraftRead read, {
  required String? folderId,
}) {
  final database = _newChatDatabase(
    read,
    hermes: false,
    onDevice: () => _accountsSettled(read),
  );
  return (
    owner: _accountDraftOwner(read),
    scope: 'new:${folderId ?? ''}',
    chatId: '',
    store: database == null
        ? null
        : read(_composerDraftStoreProvider(database)),
    temporary: false,
  );
}

/// Moves what was kept apart for new chats of Hermes models into [draft]
/// ([newChatDraftOfAnyModel]), below what is there: what its own database has,
/// and only while [atWrite] doesn't throw. Another database's stays there, as
/// its other new chats' drafts do, and so does what a connection that isn't
/// saved any more left (`hermesGoneDraftsProvider` clears that). While the
/// saved ones can't all be told, nothing moves: the next time, then.
Future<void> bringHermesNewChatDrafts(
  ComposerDraftContext draft, {
  required void Function() atWrite,
}) async {
  final folder = draft.scope.substring('new'.length);
  final saved = HermesConnectionStore.savedDraftOwners();
  if (saved == null) return;
  await draft.store?.bring(
    where: (scope) {
      final owner = ComposerDraftsDao.hermesOwnerOf(scope);
      return scope == 'new:hermes:$owner$folder' && saved.contains(owner);
    },
    to: draft.scope,
    atWrite: atWrite,
  );
}

String _userId(ComposerDraftRead read) => read(currentUserProvider2)?.id ?? '';

/// Whether a new chat on [model] is a Direct connection's: also one whose words
/// wait for one that is looked for, or gone.
bool _isDirect(ComposerDraftRead read, Model? model) => model == null
    ? switch (waitingModel(read)) {
        final own? => ModelService.stored(own.service).isDirect,
        null => false,
      }
    : read(directModelRegistryProvider).resolve(model) != null;

/// The account that has the chats, as the owner of what is no Hermes draft.
ComposerDraftOwner _accountDraftOwner(ComposerDraftRead read) => demoIsOn(read)
    // The demo is nobody's, whichever account it is shown over: that one's session
    // is another after a sign-in that was given up.
    ? (
        backend: 'account',
        account: '$_demoAccount${read(demoRunProvider)}',
        principal: '',
        session: null,
      )
    : (
        backend: 'account',
        // Two LibreChat accounts share the rest of the owner: without its own id,
        // one's unsent text would stay in the other's composer.
        account: read(primaryAccountKindProvider) == PrimaryAccountKind.libreChat
            ? read(activeLibreChatAccountProvider)?.id ?? 'librechat:'
            : read(activeServerProvider).value?.id ?? 'local',
        principal: _userId(read),
        session: read(openWebUiAuthSessionEpochProvider),
      );

/// Where a new chat's draft is kept: with the account that has the chats,
/// or [onDevice], where no Open WebUI account can keep it.
AppDatabase? _newChatDatabase(
  ComposerDraftRead read, {
  required bool hermes,
  required bool Function() onDevice,
}) {
  // Nothing of the demo is kept: it would be there after it.
  if (demoIsOn(read)) return null;
  if (!hermes &&
      read(primaryAccountKindProvider) == PrimaryAccountKind.libreChat) {
    // The account's, whatever model is picked, or none yet (offline after a
    // restart, none may be listed).
    return read(libreChatDatabaseProvider);
  }
  return read(appDatabaseProvider) ??
      (!read(openWebUiAccountAvailableProvider) && onDevice()
          ? read(directLocalDatabaseProvider)
          : null);
}

/// The store of [draft], a new chat's, when there is one by now: its owner's,
/// whatever chat and model are on screen. An open chat's is known only while
/// that chat is shown.
ComposerDraftStore? newChatDraftStore(
  ComposerDraftRead read,
  ComposerDraftContext draft,
) {
  if (draft.temporary || draft.chatId.isNotEmpty) return null;
  final owner = draft.owner;
  final hermes = owner.backend == 'hermes';
  if (!draftOwnerStands(read, owner)) return null;
  final database = _newChatDatabase(
    read,
    hermes: hermes,
    // Not before it is known whether an account is there to keep it.
    onDevice: () =>
        _accountsSettled(read) &&
        (hermes ||
            owner.account == 'local' ||
            _isDirect(read, read(selectedModelProvider))),
  );
  return database == null ? null : read(_composerDraftStoreProvider(database));
}

/// Whether drafts of [owner] are still of who uses the app now: the account that
/// has the chats, or a saved Hermes connection.
bool draftOwnerStands(ComposerDraftRead read, ComposerDraftOwner owner) =>
    owner.backend == 'hermes'
    ? read(hermesConnectionsProvider).any(
        (profile) =>
            profile.id == owner.account &&
            HermesConnectionStore.draftOwner(profile) == owner.principal,
      )
    : owner == _accountDraftOwner(read);

bool _accountsSettled(ComposerDraftRead read) {
  final server = read(activeServerProvider);
  return !server.isLoading &&
      (server.value == null ||
          read(authNavigationStateProvider) != AuthNavigationState.loading);
}

/// Another value whenever a draft left before its owner's storage was open may
/// find it there ([newChatDraftStore]).
final newChatDraftStoresProvider = Provider<Object>(
  (ref) => (
    ref.watch(appDatabaseProvider),
    ref.watch(libreChatDatabaseProvider),
    ref.watch(openWebUiAccountAvailableProvider),
    _accountsSettled(ref.watch),
    _accountDraftOwner(ref.watch),
    ref.watch(hermesConnectionsProvider),
    _directIsSelected(ref),
  ),
);

bool _directIsSelected(Ref ref) {
  final model = ref.watch(selectedModelProvider);
  if (model != null && !isLocallyMintedDirectModel(model)) return false;
  // The registry of Direct models changes without a word: discovery tells.
  ref.watch(directModelDiscoveryProvider);
  return _isDirect(ref.watch, model);
}
