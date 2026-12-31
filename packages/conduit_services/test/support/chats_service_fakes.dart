import 'dart:async';

import 'package:conduit_core/auth/api_auth_interceptor.dart'
    show ApiAuthSnapshot;
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/folder.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/sync/pull_sync.dart' show PullResult;
import 'package:conduit_core/sync/sync_engine.dart';

/// A sync engine whose pulls fail while [reachable] is false, as they do
/// with the server out of reach.
final class PullCountingEngine extends SyncEngine {
  var reachable = false;
  var pulls = 0;

  /// Why each of those cycles was asked for.
  final reasons = <String>[];

  /// The chats pulled one at a time, by the id each was fetched under.
  final pulled = <String>[];

  /// The client in use as each of those was.
  final clients = <ApiService?>[];

  /// Runs while one is.
  void Function()? whilePulling;

  /// Runs while a cycle is.
  void Function()? whileCycling;

  @override
  SyncStatus build() => const SyncStatus();

  @override
  Future<PullResult?> requestPull({required String reason}) async {
    pulls++;
    reasons.add(reason);
    whileCycling?.call();
    state = SyncStatus(lastError: reachable ? null : 'pull failed');
    return PullResult(success: reachable, watermarkAdvanced: reachable);
  }

  /// Leaves the engine's last cycle failed, as one of Open WebUI's own
  /// pulls with its server out of reach does.
  void failed() => state = const SyncStatus(lastError: 'pull failed');

  @override
  Future<Conversation?> pullChatNow(String chatId) async {
    pulled.add(chatId);
    clients.add(ref.read(apiServiceProvider));
    whilePulling?.call();
    return null;
  }
}

final class ListedConversations extends Conversations {
  ListedConversations([this.listed = const <Conversation>[]]);

  final List<Conversation> listed;

  @override
  Future<List<Conversation>> build() async => listed;
}

final class NoFolders extends Folders {
  @override
  Future<List<Folder>> build() async => const <Folder>[];
}

final class NoModels extends Models {
  @override
  Future<List<Model>> build() async => const <Model>[];
}

/// Open WebUI's client, which takes no LibreChat chat's pin or archive.
final class NotingOwuiApi extends ApiService {
  NotingOwuiApi()
    : super(
        serverConfig: const ServerConfig(
          id: 'server-owui',
          name: 'Garden server',
          url: 'https://garden.invalid',
        ),
        workerManager: WorkerManager(),
      );

  final toggles = <String>[];

  /// Thrown by Mark All as Read when set.
  Object? markAllRefused;

  /// Holds the answer to Mark All as Read, when set.
  Completer<void>? markAllGate;

  /// Completes as Mark All as Read comes.
  final markAllArrived = Completer<void>();

  @override
  Future<void> markAllConversationsRead() async {
    toggles.add('mark all read');
    if (!markAllArrived.isCompleted) markAllArrived.complete();
    await markAllGate?.future;
    if (markAllRefused case final refused?) throw refused;
  }

  /// Runs while the server takes a pin or archive of chat `id`.
  void Function(String id)? whileWriting;

  /// Thrown by a pin when set.
  Object? pinRefused;

  /// Completes as the server is asked for a pin, which waits for
  /// [pinHeld].
  final Completer<void> pinAsked = Completer<void>();
  Completer<void>? pinHeld;

  @override
  Future<void> pinConversation(String id, bool pinned) async {
    if (!pinAsked.isCompleted) pinAsked.complete();
    await pinHeld?.future;
    whileWriting?.call(id);
    if (pinRefused case final refused?) throw refused;
    toggles.add('pin $id');
  }

  @override
  Future<void> markConversationUnread(String id) async =>
      toggles.add('unread $id');

  /// Holds the answer to a tag.
  Completer<void>? whileTagging;

  /// Runs while the server reads tags.
  void Function()? whileReadingTags;

  @override
  Future<List<Map<String, dynamic>>> getAllChatTags() async {
    whileReadingTags?.call();
    toggles.add('read all tags');
    return const [];
  }

  @override
  Future<List<Map<String, dynamic>>> getChatTags(String chatId) async {
    whileReadingTags?.call();
    toggles.add('read tags $chatId');
    return const [];
  }

  @override
  Future<List<Map<String, dynamic>>> addChatTag(
    String chatId,
    String name, {
    ApiAuthSnapshot? authSnapshot,
  }) async {
    toggles.add('tag $chatId');
    await whileTagging?.future;
    return [
      {'id': name, 'name': name},
    ];
  }

  @override
  Future<List<Map<String, dynamic>>> removeChatTag(
    String chatId,
    String name,
  ) async {
    toggles.add('untag $chatId');
    return const [];
  }

  @override
  Future<Map<String, dynamic>> createFolder({
    ApiAuthSnapshot? authSnapshot,
    required String name,
    String? parentId,
    Map<String, dynamic>? data,
    Map<String, dynamic>? meta,
  }) async {
    toggles.add('new folder $name');
    return {'id': 'made', 'name': name, 'parent_id': parentId};
  }

  @override
  Future<void> deleteConversation(String id) async => toggles.add('delete $id');

  @override
  Future<void> moveConversationToFolder(String id, String? folderId) async =>
      toggles.add('move $id');

  @override
  Future<void> archiveConversation(String id, bool archived) async {
    whileWriting?.call(id);
    toggles.add('archive $id');
  }

  /// Runs while the server takes a new title.
  void Function()? whileTitling;

  @override
  Future<void> updateConversation(
    String id, {
    String? title,
    String? systemPrompt,
    List<String>? models,
    ApiAuthSnapshot? authSnapshot,
  }) async {
    whileTitling?.call();
    toggles.add('rename $id');
  }

  @override
  Future<Map<String, dynamic>?> getChatRaw(
    String id, {
    ApiAuthSnapshot? authSnapshot,
  }) async => {
    'title': 'Seeds',
    'chat': {
      'title': 'Seeds',
      'models': ['llama3'],
      'history': {
        'currentId': 'm1',
        'messages': {
          'm1': {
            'id': 'm1',
            'parentId': null,
            'childrenIds': <String>[],
            'role': 'user',
            'content': 'Which seeds go in first?',
            'timestamp': 1000,
          },
        },
      },
    },
  };

  /// The model last asked for a title.
  String? titledBy;

  /// Runs while the model writes a title.
  void Function()? whileModelWrites;

  @override
  Future<String?> generateChatTitle({
    required String model,
    required List<Map<String, dynamic>> messages,
    String? chatId,
    ApiAuthSnapshot? authSnapshot,
  }) async {
    titledBy = model;
    whileModelWrites?.call();
    return 'Seed swap';
  }
}
