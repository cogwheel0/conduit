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
    this.openWebUi,
    this.libreChat,
    this.hermesOnly = false,
  });

  /// This device's stores: the account in charge's copy, when one is open,
  /// and the chats kept on this device only.
  final ChatDatabaseRepository repository;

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

/// What a chat search found.
final class ChatSearchAnswer {
  const ChatSearchAnswer({
    this.chats = const <FoundChat>[],
    this.localOnly = false,
  });

  /// The server's hits in its order, then the on-device chats it cannot
  /// see; offline, this device's hits by relevance.
  final List<FoundChat> chats;

  /// The account's server was not asked, or did not answer: its chats come
  /// from what this device holds of them.
  final bool localOnly;
}

/// The chat search behind the phone's sidebar and `chats.search`, so every
/// list finds the same chats for the same words.
///
/// The account in charge's server answers while it can (Open WebUI matches
/// titles and messages; LibreChat only with Meilisearch set up), and the
/// chats kept on this device, which no server sees, are added after its
/// hits. Without an answer from it, this device's copy of the account's
/// chats answers instead, with the on-device ones. With no account, only the
/// on-device chats are searched; Hermes-only has no chat list and finds
/// nothing.
///
/// `tag:name` is a filter, not a phrase, as in Open WebUI's own search box:
/// the Open WebUI server answers it (this device does not keep chats'
/// tags), and a failure is thrown, as there is nothing here to fall back to.
///
/// [limit] bounds each part searched on this device and is passed to the
/// server, which may answer a page of its own (Open WebUI's is 60).
Future<ChatSearchAnswer> searchChats(
  ChatSearchSources sources,
  String query, {
  int limit = 50,
}) async {
  final text = query.trim();
  if (text.isEmpty || limit <= 0 || sources.hermesOnly) {
    return const ChatSearchAnswer();
  }
  if (text.toLowerCase().startsWith('tag:')) {
    return _tagged(sources.openWebUi, text.substring(4).trim(), limit);
  }

  final repository = sources.repository;
  final account = repository.openWebUiLocation ?? repository.libreChatLocation;
  final fromServer = switch (account?.storage) {
    ChatStorageKind.openWebUi => _askOpenWebUi(sources.openWebUi, text, limit),
    ChatStorageKind.libreChat => _askLibreChat(sources.libreChat, text, limit),
    _ => null,
  };
  if (fromServer == null) {
    return ChatSearchAnswer(
      chats: await _onThisDevice(repository, text, limit),
      localOnly: account != null,
    );
  }

  // Beside the server's search: the on-device chats it cannot see, and
  // this device's copy of the account's chats for the matching text. The
  // on-device search has a budget of its own, so cached account chats
  // cannot crowd it out.
  final onDevice = _safely(
    () => repository.searchChatsInStorage(
      text,
      storage: ChatStorageKind.directLocal,
      limit: limit,
    ),
  );
  final copy = _safely(
    () => repository.searchChatsInStorage(
      text,
      storage: account!.storage,
      limit: limit,
    ),
  );
  final List<Conversation> served;
  try {
    served = await fromServer;
  } catch (error) {
    DebugLogger.error('server-search-failed', scope: 'search', error: error);
    return ChatSearchAnswer(
      chats: await _onThisDevice(repository, text, limit),
      localOnly: true,
    );
  }

  final snippets = <String, String?>{
    for (final located in await copy) located.hit.chatId: located.hit.snippet,
  };
  final seen = <String>{};
  final chats = <FoundChat>[
    for (final conversation in served)
      if (seen.add(conversationScopedId(conversation)))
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

Future<List<Conversation>>? _askOpenWebUi(
  ApiService? api,
  String text,
  int limit,
) {
  if (api == null) return null;
  return api
      .searchChats(
        query: text,
        archived: false,
        limit: limit,
        sortBy: 'updated_at',
        sortOrder: 'desc',
      )
      .then(
        (found) => [
          for (final conversation in found)
            withChatStorageProvenance(conversation, ChatStorageKind.openWebUi),
        ],
      );
}

Future<List<Conversation>>? _askLibreChat(
  LibreChatApiService? api,
  String text,
  int limit,
) {
  if (api == null) return null;
  return api
      .conversations(search: text, limit: limit)
      .then(
        (page) => [
          for (final conversation in page.conversations)
            withChatStorageProvenance(
              _libreChatSummary(conversation),
              ChatStorageKind.libreChat,
            ),
        ],
      );
}

Conversation _libreChatSummary(LibreChatConversation conversation) {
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
    archived: conversation.isArchived,
  );
}

Future<ChatSearchAnswer> _tagged(
  ApiService? api,
  String name,
  int limit,
) async {
  if (api == null || name.isEmpty) return const ChatSearchAnswer();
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
