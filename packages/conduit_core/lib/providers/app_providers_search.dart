part of 'app_providers.dart';

// Search query provider
@Riverpod(keepAlive: true)
class SearchQuery extends _$SearchQuery {
  @override
  String build() => '';

  void set(String query) => state = query;
}

/// How long the stores a search reads must stay quiet before it reruns.
const Duration _searchRerunDelay = Duration(milliseconds: 250);

/// Reruns an on-device search whenever the stores it reads change: a pull
/// brings chats in, a chat is renamed or deleted, or the index is built
/// after the first pull. Otherwise a search typed before history arrived
/// would keep showing nothing. A burst of writes, such as a pull storing
/// chat after chat, reruns it once.
void _rerunWhenChatsChange(Ref ref, ChatDatabaseRepository repository) {
  Timer? rerun;
  final subscriptions = [
    for (final location in [
      ?repository.openWebUiLocation,
      ?repository.libreChatLocation,
      repository.directLocalLocation,
    ])
      location.database.tableUpdates().listen((updates) {
        final database = location.database;
        final watched = {
          database.chats.actualTableName,
          // An account's index is built by its sync. The on-device one is
          // built by the search itself, which must not rerun it.
          if (location.storage != ChatStorageKind.directLocal)
            database.syncMeta.actualTableName,
        };
        if (updates.any((update) => watched.contains(update.table))) {
          rerun?.cancel();
          rerun = outsideTransaction(
            () => Timer(_searchRerunDelay, () {
              if (ref.mounted) ref.invalidateSelf();
            }),
          );
        }
      }),
  ];
  ref.onDispose(() {
    rerun?.cancel();
    for (final subscription in subscriptions) {
      unawaited(subscription.cancel());
    }
  });
}

/// Where the sidebar's search looks, for the account in charge now.
///
/// LibreChat's server is asked only once its capabilities say it can
/// search; until they load, its stored copy answers, and this changes
/// when they do, which runs the search again.
final chatSearchSourcesProvider = Provider<ChatSearchSources>((ref) {
  final repository = ref.watch(chatDatabaseRepositoryProvider);
  if (ref.watch(primaryAccountKindProvider) != PrimaryAccountKind.libreChat) {
    final api = ref.watch(apiServiceProvider);
    return ChatSearchSources(
      repository: repository,
      account: api == null ? null : ChatStorageKind.openWebUi,
      openWebUi: api,
      hermesOnly: ref.watch(hermesOnlyModeProvider),
    );
  }
  // A LibreChat account owns the Chats tab, whatever Hermes-only says: it
  // reads only that no Open WebUI server is active.
  final api = ref.watch(libreChatApiServiceProvider);
  final searches =
      api != null &&
      (ref.watch(libreChatCapabilitiesProvider).asData?.value.serverSearch ??
          false);
  return ChatSearchSources(
    repository: repository,
    account: api == null ? null : ChatStorageKind.libreChat,
    libreChat: searches ? api : null,
  );
});

/// The account a search now would ask, null with none.
String? _searchedAccount(T Function<T>(ProviderListenable<T>) read) =>
    read(primaryAccountKindProvider) == PrimaryAccountKind.libreChat
    ? 'librechat:${read(libreChatActiveAccountIdProvider)}'
    : read(apiServiceProvider)?.serverConfig.id ??
          read(settledActiveAccountIdProvider);

/// The account a query was typed in, for as long as it is searched for.
final _askedInProvider = Provider.autoDispose.family<String?, String>(
  (ref, query) => _searchedAccount(ref.read),
);

/// The sidebar's chat search ([searchChats]).
@riverpod
Future<List<Conversation>> serverSearch(Ref ref, String query) async {
  final trimmedQuery = query.trim();
  if (trimmedQuery.isEmpty) {
    // Return empty list for empty query instead of all conversations
    return [];
  }

  if (ref.watch(reviewerModeProvider)) {
    final conversations =
        ref.watch(conversationsProvider).asData?.value ??
        const <Conversation>[];
    final lowerQuery = trimmedQuery.toLowerCase();
    return conversations
        .where((conversation) {
          return conversation.title.toLowerCase().contains(lowerQuery) ||
              conversation.messages.any(
                (message) => message.content.toLowerCase().contains(lowerQuery),
              );
        })
        .toList(growable: false);
  }

  // Watching the sources reruns the search when what can be asked changes, and
  // a search finishing after that is dropped. Never of another account than the
  // words were typed in: they are not for its server, and the list says so
  // before the field is emptied.
  final askedIn = ref.watch(_askedInProvider(query));
  final sources = ref.watch(chatSearchSourcesProvider);
  if (_searchedAccount(ref.read) != askedIn) return const [];
  if (sources.openWebUi == null && sources.libreChat == null) {
    _rerunWhenChatsChange(ref, sources.repository);
  }
  final answer = await searchChats(sources, trimmedQuery);
  if (!ref.mounted ||
      !identical(ref.read(chatSearchSourcesProvider), sources)) {
    return const [];
  }
  return [for (final found in answer.chats) found.conversation];
}

final filteredConversationsProvider = Provider<List<Conversation>>((ref) {
  final conversations = ref.watch(conversationsProvider);
  final query = ref.watch(searchQueryProvider);

  // Use server-side search when there's a query
  if (query.trim().isNotEmpty) {
    final searchResults = ref.watch(serverSearchProvider(query));
    return searchResults.maybeWhen(
      data: (results) => results,
      loading: () {
        // While server search is loading, show local filtered results
        return conversations.maybeWhen(
          data: (convs) => convs.where((conv) {
            return !conv.archived &&
                (conv.title.toLowerCase().contains(query.toLowerCase()) ||
                    conv.messages.any(
                      (msg) => msg.content.toLowerCase().contains(
                        query.toLowerCase(),
                      ),
                    ));
          }).toList(),
          orElse: () => [],
        );
      },
      error: (_, stackTrace) {
        // On error, fallback to local search
        return conversations.maybeWhen(
          data: (convs) => convs.where((conv) {
            return !conv.archived &&
                (conv.title.toLowerCase().contains(query.toLowerCase()) ||
                    conv.messages.any(
                      (msg) => msg.content.toLowerCase().contains(
                        query.toLowerCase(),
                      ),
                    ));
          }).toList(),
          orElse: () => [],
        );
      },
      orElse: () => [],
    );
  }

  // When no search query, show all non-archived conversations
  return conversations.maybeWhen(
    data: (convs) {
      if (ref.watch(reviewerModeProvider)) {
        return convs; // Already filtered above for demo
      }
      // Filter out archived conversations (they should be in a separate view)
      final filtered = convs.where((conv) => !conv.archived).toList();

      // Sort: pinned conversations first, then by updated date
      filtered.sort((a, b) {
        // Pinned conversations come first
        if (a.pinned && !b.pinned) return -1;
        if (!a.pinned && b.pinned) return 1;

        // Within same pin status, sort by updated date (newest first)
        return b.updatedAt.compareTo(a.updatedAt);
      });

      return filtered;
    },
    orElse: () => [],
  );
});

// Provider for archived conversations
final archivedConversationsProvider = Provider<List<Conversation>>((ref) {
  final conversations = ref.watch(conversationsProvider);

  return conversations.maybeWhen(
    data: (convs) {
      if (ref.watch(reviewerModeProvider)) {
        return convs.where((c) => c.archived).toList();
      }
      // Only show archived conversations
      final archived = convs.where((conv) => conv.archived).toList();

      // Sort by updated date (newest first)
      archived.sort((a, b) => b.updatedAt.compareTo(a.updatedAt));

      return archived;
    },
    orElse: () => [],
  );
});
