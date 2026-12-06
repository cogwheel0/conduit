import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/database/mappers/conversation_assembler.dart'
    show conversationFromSearchHit;
import 'package:conduit_core/features/librechat/models/librechat_message.dart'
    show LibreChatConversation;
import 'package:conduit_core/features/librechat/services/librechat_api_service.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show conversationScopedId, withChatStorageProvenance;
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/conversation_parsing.dart'
    show parseConversationSummaryModels;
import 'package:conduit_core/utils/debug_logger.dart';

/// Where a chat search looks.
final class ChatSearchSources {
  const ChatSearchSources({
    required this.repository,
    this.account,
    this.openWebUi,
    this.libreChat,
    this.hermesOnly = false,
  });

  /// This device's stores: the account in charge's copy, when one is open,
  /// and the chats kept on this device only.
  final ChatDatabaseRepository repository;

  /// The store of the account in charge, signed in; null with none (Direct
  /// and Apple only). Its copy here may still be opening.
  final ChatStorageKind? account;

  /// The server of the Open WebUI account in charge, while one is signed in.
  final ApiService? openWebUi;

  /// The server of the LibreChat account in charge, when it can search
  /// (Meilisearch is set up there); otherwise its stored copy answers.
  final LibreChatApiService? libreChat;

  /// Hermes is the only backend: there is no chat list to search, and its
  /// sessions have a search of their own.
  final bool hermesOnly;
}

/// A chat a search found.
final class FoundChat {
  const FoundChat({required this.conversation, this.snippet});

  /// The chat as a list summary, with the store that holds it recorded on
  /// it (`chatStorageKindOf`).
  final Conversation conversation;

  /// The matching text, the match between U+2068 and U+2069, as this
  /// device's index has it; null where it holds no match for the chat (a
  /// chat only the server found) or the search was a filter.
  final String? snippet;
}

/// A `tag:` search with no Open WebUI account in charge to answer it: this
/// device does not keep chats' tags.
final class TagSearchUnavailable implements Exception {
  const TagSearchUnavailable();

  @override
  String toString() => 'TagSearchUnavailable: no Open WebUI account to ask';
}

/// What a chat search found.
final class ChatSearchAnswer {
  const ChatSearchAnswer({
    this.chats = const <FoundChat>[],
    this.localOnly = false,
  });

  /// Online, the account's chats with changes made here that its server
  /// does not have yet, then the server's hits in its order (its archived
  /// ones after its others, a chat deleted here and not yet there left
  /// out), then the on-device chats it cannot see; offline, this
  /// device's hits by relevance. Archived chats are among them, marked
  /// archived.
  final List<FoundChat> chats;

  /// The account's server was not asked, or did not answer: its chats come
  /// from what this device holds of them.
  final bool localOnly;
}

/// The chat search behind the phone's sidebar and `chats.search`, so every
/// list finds the same chats for the same words.
///
/// The account in charge's server answers while it can (Open WebUI matches
/// titles and messages; LibreChat only with Meilisearch set up), archived
/// chats included, and the chats kept on this device, which no server sees,
/// are added after its hits. Without an answer from it, this device's copy
/// of the account's chats answers instead, with the on-device ones. With no
/// account, only the on-device chats are searched; Hermes-only has no chat
/// list and finds nothing.
///
/// Online, what the person wrote here and the server has not received is
/// still found by those words: an account chat made here and not yet sent,
/// or changed here (renamed, written in) and not yet sent, that this
/// device's copy matches. Such a chat shows even if the server has since
/// deleted it, as it does in the list until the next sync. Every other
/// account chat is found only as the server finds it, and one deleted here
/// whose delete has not reached the server is left out.
///
/// `tag:name` is a filter, not a phrase, as in Open WebUI's own search box:
/// the Open WebUI server answers it (this device does not keep chats'
/// tags), and a failure is thrown, as there is nothing here to fall back to;
/// with no Open WebUI account in charge it throws [TagSearchUnavailable].
///
/// [limit] bounds each part searched on this device and is passed to the
/// server, which may answer a page of its own (Open WebUI's is 60). With
/// [recent], a search of the same words again soon reuses the server's
/// answer.
Future<ChatSearchAnswer> searchChats(
  ChatSearchSources sources,
  String query, {
  int limit = 50,
  RecentServerSearch? recent,
}) async {
  final text = query.trim();
  if (text.isEmpty || limit <= 0 || sources.hermesOnly) {
    return const ChatSearchAnswer();
  }
  if (text.toLowerCase().startsWith('tag:')) {
    return _tagged(sources.openWebUi, text.substring(4).trim(), limit);
  }

  final repository = sources.repository;
  final inCharge = sources.account;
  final account = switch (inCharge) {
    ChatStorageKind.openWebUi => repository.openWebUiLocation,
    ChatStorageKind.libreChat => repository.libreChatLocation,
    _ => null,
  };
  final server = switch (inCharge) {
    ChatStorageKind.openWebUi => switch (sources.openWebUi) {
      final api? => (api, () => _askOpenWebUi(api, text, limit)),
      null => null,
    },
    ChatStorageKind.libreChat => switch (sources.libreChat) {
      final api? => (api, () => _askLibreChat(api, text, limit)),
      null => null,
    },
    _ => null,
  };
  if (server == null) {
    return ChatSearchAnswer(
      chats: await _onThisDevice(repository, text, limit),
      localOnly: inCharge != null,
    );
  }

  // Beside the server's search: the on-device chats it cannot see, and
  // this device's copy of the account's chats, for the matching text and
  // for the chats made here that the server does not have yet. The
  // on-device search has a budget of its own, so cached account chats
  // cannot crowd it out.
  final onDevice = _safely(
    () => repository.searchChatsInStorage(
      text,
      storage: ChatStorageKind.directLocal,
      limit: limit,
    ),
  );
  // The account's copy may still be opening: the server answers alone.
  final copy = account == null
      ? Future<List<LocatedSearchHit>>.value(const [])
      : _safely(
          () => repository.searchChatsInStorage(
            text,
            storage: account.storage,
            limit: limit,
          ),
        );
  // The chats made or changed here that the server cannot know yet, with
  // a budget of their own: stored matches it does find must not crowd them
  // out.
  final unsent = account == null
      ? Future<List<LocatedSearchHit>>.value(const [])
      : _safely(
          () => repository.searchChatsInStorage(
            text,
            storage: account.storage,
            limit: limit,
            unsentOnly: true,
          ),
        );
  final (client, ask) = server;
  final List<Conversation> served;
  try {
    served = await (recent?._answer(client, text, limit, ask) ?? ask());
  } catch (error) {
    DebugLogger.error('server-search-failed', scope: 'search', error: error);
    return ChatSearchAnswer(
      chats: await _onThisDevice(repository, text, limit),
      localOnly: true,
    );
  }

  final stored = await copy;
  // Read after the server answered: a chat deleted here meanwhile is gone.
  final gone = account == null ? const <String>{} : await _deletedHere(account);
  final snippets = <String, String?>{
    for (final located in stored) located.hit.chatId: located.hit.snippet,
  };
  final servedIds = {for (final conversation in served) conversation.id};
  final seen = <String>{};
  final chats = <FoundChat>[
    // What the server cannot know yet comes first, as the newest: a chat
    // made here (an Open WebUI chat keeps its `local:` id until its create
    // reaches the server) or changed here and not yet sent. Any other
    // stored match the server left out was deleted or changed there since
    // the last pull, and stays out.
    for (final located in await unsent)
      if (!servedIds.contains(located.hit.chatId) &&
          !gone.contains(located.hit.chatId))
        if (_found(located) case final found
            when seen.add(conversationScopedId(found.conversation)))
          found,
    for (final conversation in served)
      // Deleted here, the delete not sent yet.
      if (!gone.contains(conversation.id) &&
          seen.add(conversationScopedId(conversation)))
        FoundChat(
          conversation: conversation,
          snippet: snippets[conversation.id],
        ),
  ];
  for (final located in await onDevice) {
    final found = _found(located);
    if (seen.add(conversationScopedId(found.conversation))) chats.add(found);
  }
  return ChatSearchAnswer(chats: chats);
}

/// Open WebUI's search answers live chats, or archived ones only when its
/// words hold `archived:true`, and its answer does not say which: both are
/// asked at once, and the second's marked archived.
Future<List<Conversation>> _askOpenWebUi(
  ApiService api,
  String text,
  int limit,
) {
  Future<List<Conversation>> ask(String words, {required bool archived}) => api
      .searchChats(
        query: words,
        archived: archived,
        limit: limit,
        sortBy: 'updated_at',
        sortOrder: 'desc',
      )
      .then(
        (found) => [
          for (final conversation in found)
            withChatStorageProvenance(
              archived ? conversation.copyWith(archived: true) : conversation,
              ChatStorageKind.openWebUi,
            ),
        ],
      );
  // Open WebUI's own reading of the words: `archived:true` first.
  final words = text.toLowerCase().split(RegExp(r'\s+'));
  if (words.contains('archived:true')) return ask(text, archived: true);
  if (words.contains('archived:false')) return ask(text, archived: false);
  return _liveThenArchived(
    ask(text, archived: false),
    ask('$text archived:true', archived: true),
  );
}

/// LibreChat's search, like its list, answers live conversations or, asked
/// for them, archived ones only: both are asked at once.
Future<List<Conversation>> _askLibreChat(
  LibreChatApiService api,
  String text,
  int limit,
) {
  Future<List<Conversation>> ask({required bool archived}) => api
      .conversations(search: text, limit: limit, archived: archived)
      .then(
        (page) => [
          for (final conversation in page.conversations)
            withChatStorageProvenance(
              _libreChatSummary(conversation, archived: archived),
              ChatStorageKind.libreChat,
            ),
        ],
      );
  return _liveThenArchived(ask(archived: false), ask(archived: true));
}

/// One answer from the two; either failing fails both. A chat in both (one
/// archived between the two requests) is dropped later, after its first.
Future<List<Conversation>> _liveThenArchived(
  Future<List<Conversation>> live,
  Future<List<Conversation>> archived,
) async {
  final answers = await Future.wait([live, archived]);
  return [...answers[0], ...answers[1]];
}

Conversation _libreChatSummary(
  LibreChatConversation conversation, {
  required bool archived,
}) {
  final updated =
      conversation.updatedAt ??
      conversation.createdAt ??
      DateTime.fromMillisecondsSinceEpoch(0, isUtc: true);
  return Conversation(
    id: conversation.conversationId,
    title: conversation.title,
    createdAt: conversation.createdAt ?? updated,
    updatedAt: updated,
    model: conversation.model,
    pinned: conversation.pinned,
    archived: archived || conversation.isArchived,
  );
}

Future<ChatSearchAnswer> _tagged(
  ApiService? api,
  String name,
  int limit,
) async {
  if (api == null) throw const TagSearchUnavailable();
  if (name.isEmpty) return const ChatSearchAnswer();
  final rows = await api.getChatsByTag(name, limit: limit);
  return ChatSearchAnswer(
    chats: [
      for (final conversation in parseConversationSummaryModels(
        <String, dynamic>{'regular': rows},
      ))
        FoundChat(
          conversation: withChatStorageProvenance(
            conversation,
            ChatStorageKind.openWebUi,
          ),
        ),
    ],
  );
}

/// The account's copy on this device and the on-device chats, merged by
/// relevance.
Future<List<FoundChat>> _onThisDevice(
  ChatDatabaseRepository repository,
  String text,
  int limit,
) async => [
  for (final located in await _safely(
    () => repository.searchMergedChats(text, limit: limit),
  ))
    _found(located),
];

FoundChat _found(LocatedSearchHit located) => FoundChat(
  conversation: withChatStorageProvenance(
    conversationFromSearchHit(located.hit),
    located.storage,
  ),
  snippet: located.hit.snippet,
);

/// The account's chats deleted here whose delete has not reached the
/// server: it still lists them until then.
Future<Set<String>> _deletedHere(ChatDatabaseLocation account) async {
  try {
    return await account.database.chatsDao.tombstonedChatIds();
  } catch (error) {
    DebugLogger.error('local-search-failed', scope: 'search', error: error);
    return const <String>{};
  }
}

/// A store that cannot be read (closing for an account change) finds
/// nothing, rather than failing what the other stores found.
Future<List<LocatedSearchHit>> _safely(
  Future<List<LocatedSearchHit>> Function() search,
) async {
  try {
    return await search();
  } catch (error) {
    DebugLogger.error('local-search-failed', scope: 'search', error: error);
    return const <LocatedSearchHit>[];
  }
}

/// The account's server's last answer to a search, kept a few seconds, so
/// a host that runs the same search again on every change of its list (the
/// Mac does, through `chats.search`) asks the server at most once in that
/// time. A search under way is shared; a failure is not kept.
final class RecentServerSearch {
  RecentServerSearch({
    DateTime Function()? now,
    this.keepFor = const Duration(seconds: 5),
  }) : _now = now ?? DateTime.now;

  final DateTime Function() _now;
  final Duration keepFor;
  _Kept? _kept;

  Future<List<Conversation>> _answer(
    Object server,
    String text,
    int limit,
    Future<List<Conversation>> Function() ask,
  ) {
    final now = _now();
    if (_kept case final kept?
        when identical(kept.server, server) &&
            kept.text == text &&
            kept.limit == limit &&
            now.difference(kept.at) < keepFor) {
      return kept.answer;
    }
    final kept = _Kept(server, text, limit, now, ask());
    _kept = kept;
    kept.answer.then<void>(
      (_) {},
      onError: (Object _) {
        if (identical(_kept, kept)) _kept = null;
      },
    );
    return kept.answer;
  }

  /// Asks the server next time: after a change this host made to the
  /// account's chats.
  void forget() => _kept = null;
}

final class _Kept {
  _Kept(this.server, this.text, this.limit, this.at, this.answer);

  /// The client asked: another account's, or another sign-in's, is
  /// another client.
  final Object server;
  final String text;
  final int limit;
  final DateTime at;
  final Future<List<Conversation>> answer;
}
