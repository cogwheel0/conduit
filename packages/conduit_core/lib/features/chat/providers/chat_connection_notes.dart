import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:meta/meta.dart';
import 'package:riverpod/riverpod.dart';

import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/app_cache_dao.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:conduit_core/utils/debug_logger.dart';

/// Which Direct connection kept in Open WebUI last answered a chat stored in
/// that account. The chat holds only the provider's id of the model, which
/// another connection or the server itself may offer too. Kept on this device
/// and never sent.
@immutable
final class ChatConnectionNote {
  const ChatConnectionNote({
    required this.modelId,
    required this.profileId,
    required this.address,
  });

  /// The model as the chat stores it. A chat saved with another one since,
  /// here or elsewhere, is no longer what this note is about.
  final String modelId;
  final String profileId;

  /// [hashAddress] of the connection. Its profile id is made from its content,
  /// and changes when its key is edited.
  final String address;

  static String hashAddress(String baseUrl) => sha256
      .convert(utf8.encode(baseUrl.trim().replaceFirst(RegExp(r'/+$'), '')))
      .toString();

  String encode() =>
      jsonEncode({'model': modelId, 'profile': profileId, 'address': address});

  static ChatConnectionNote? decode(String value) {
    try {
      if (jsonDecode(value) case {
        'model': final String modelId,
        'profile': final String profileId,
        'address': final String address,
      }) {
        return ChatConnectionNote(
          modelId: modelId,
          profileId: profileId,
          address: address,
        );
      }
    } catch (_) {
      // Unreadable: as if the chat had none.
    }
    return null;
  }
}

/// The account's notes by chat id, read once and then kept up to date here:
/// a chat's model is worked out without a wait.
final chatConnectionNotesProvider =
    AsyncNotifierProvider<ChatConnectionNotes, Map<String, ChatConnectionNote>>(
      ChatConnectionNotes.new,
    );

class ChatConnectionNotes
    extends AsyncNotifier<Map<String, ChatConnectionNote>> {
  AppDatabase? _database;

  @override
  FutureOr<Map<String, ChatConnectionNote>> build() {
    final database = _database = ref.watch(appDatabaseProvider);
    if (database == null) return const {};
    // `remapRouteSyncProvider` runs in the phones' app only.
    final moves = ref
        .read(syncEngineProvider.notifier)
        .remapEvents
        .where((event) => event.entityKind == 'chat')
        .listen((event) => _moved(event.fromId, event.toId));
    ref.onDispose(moves.cancel);
    return database.appCacheDao
        .entriesWithPrefix(kChatConnectionKeyPrefix)
        .then(
          (rows) => {
            for (final row in rows)
              row.key.substring(kChatConnectionKeyPrefix.length):
                  ?ChatConnectionNote.decode(row.value),
          },
          onError: (Object error) {
            _failed('read', error);
            return const <String, ChatConnectionNote>{};
          },
        );
  }

  /// Notes that [note]'s connection answers chat [chatId] from now on; null
  /// once a model of the account does.
  Future<void> put(String chatId, ChatConnectionNote? note) async {
    final database = _database;
    if (!state.hasValue) await future;
    if (!ref.mounted || !identical(database, _database)) return;
    final notes = state.value ?? const {};
    if (note == null && !notes.containsKey(chatId)) return;
    state = AsyncData(
      {...notes, chatId: ?note}
        ..removeWhere((id, _) => note == null && id == chatId),
    );
    if (database == null) return;
    try {
      // The chat may have got its server's id since, and its note has moved.
      final id = await database.transaction(() async {
        final id =
            await database.syncMetaDao.getChatRemapTarget(chatId) ?? chatId;
        final key = '$kChatConnectionKeyPrefix$id';
        await (note == null
            ? database.appCacheDao.deleteKey(key)
            : database.appCacheDao.setValue(
                key,
                note.encode(),
                updatedAt: DateTime.now().millisecondsSinceEpoch,
              ));
        return id;
      });
      if (id != chatId && ref.mounted && identical(database, _database)) {
        _moved(chatId, id);
      }
    } catch (error) {
      _failed('write', error);
    }
  }

  void _moved(String fromId, String toId) {
    final notes = state.value;
    final note = notes?[fromId];
    if (note == null) return;
    state = AsyncData({...?notes, toId: note}..remove(fromId));
  }

  /// Chat [to] is a copy of [from]: it goes on where that one was.
  Future<void> copy(String from, String to) async {
    if (!state.hasValue) await future;
    final note = ref.mounted ? state.value![from] : null;
    if (note != null) await put(to, note);
  }

  void _failed(String what, Object error) => DebugLogger.warning(
    'connection-note-$what-failed',
    scope: 'chat/models',
    data: {'errorType': error.runtimeType.toString()},
  );
}
