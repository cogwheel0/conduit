import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:meta/meta.dart';
import 'package:riverpod/misc.dart' show ProviderListenable;
import 'package:riverpod/riverpod.dart';

import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/app_cache_dao.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:conduit_core/utils/debug_logger.dart';

/// Who last answered a chat stored in an Open WebUI account with [modelId]: a
/// Direct connection kept there, or the account itself. The chat holds only
/// the id, which the server and several connections may all offer. Kept on
/// this device and never sent.
@immutable
final class ChatConnectionNote {
  const ChatConnectionNote({
    required this.modelId,
    required String this.profileId,
    required String this.address,
  });

  /// The account itself: no connection.
  const ChatConnectionNote.account(this.modelId)
    : profileId = null,
      address = null;

  /// The chat is on [model] of a connection saved on this device: the one last
  /// picked in it or last asked there. Its server is not told, and the chat
  /// stores the server's. A Hermes agent's id is the same on every
  /// [connection], which is named then.
  const ChatConnectionNote.onDevice(String model, {String connection = ''})
    : modelId = ownModel,
      profileId = model,
      address = connection;

  /// The key of the note [ChatConnectionNote.onDevice]: no model's id. The
  /// account's own there ends it.
  static const String ownModel = '';

  /// The model as the chat stores it.
  final String modelId;
  final String? profileId;

  /// [hashAddress] of the connection. Its profile id is made from its content,
  /// and changes when its key is edited.
  final String? address;

  static String hashAddress(String baseUrl) => sha256
      .convert(utf8.encode(baseUrl.trim().replaceFirst(RegExp(r'/+$'), '')))
      .toString();

  @override
  bool operator ==(Object other) =>
      other is ChatConnectionNote &&
      other.modelId == modelId &&
      other.profileId == profileId &&
      other.address == address;

  @override
  int get hashCode => Object.hash(modelId, profileId, address);
}

/// One chat's notes, by [ChatConnectionNote.modelId].
typedef ChatNotes = Map<String, ChatConnectionNote>;

String encodeChatNotes(ChatNotes notes) => jsonEncode({
  for (final note in notes.values)
    note.modelId: [?note.profileId, ?note.address],
});

/// [notes] without the end of a note [ChatConnectionNote.onDevice], which is
/// as none.
ChatNotes _withoutEnded(ChatNotes notes) => {
  for (final MapEntry(:key, :value) in notes.entries)
    if (key != ChatConnectionNote.ownModel || value.profileId != null)
      key: value,
};

/// None for a value this app did not write.
ChatNotes decodeChatNotes(String? value) {
  if (value == null) return const {};
  try {
    return {
      for (final MapEntry(key: modelId, value: who)
          in (jsonDecode(value) as Map<String, dynamic>).entries)
        modelId: switch (who) {
          [final String profileId, final String address] => ChatConnectionNote(
            modelId: modelId,
            profileId: profileId,
            address: address,
          ),
          [] => ChatConnectionNote.account(modelId),
          _ => throw const FormatException('not a note'),
        },
    };
  } catch (_) {
    return const {};
  }
}

/// The account's notes by chat id, as its store had them when they were read;
/// in error while they could not be. Ask [ChatConnectionNotes.of], which knows
/// what was noted since.
final chatConnectionNotesProvider =
    AsyncNotifierProvider<ChatConnectionNotes, Map<String, ChatNotes>>(
      ChatConnectionNotes.new,
      // Read again when a chat needs them ([readChatConnectionNotes]).
      retry: (_, _) => null,
    );

/// Completes once the notes are read, again where that failed; throws when it
/// fails now.
Future<void> readChatConnectionNotes(
  T Function<T>(ProviderListenable<T> provider) read,
) async {
  final notes = read(chatConnectionNotesProvider);
  if (notes.hasError && !notes.isLoading) {
    read(chatConnectionNotesProvider.notifier).readAgain();
  }
  await read(chatConnectionNotesProvider.future);
}

/// What was noted since [database] was opened. It counts at once, whether or
/// not it could be stored.
final class _Noted {
  _Noted(this.database);

  final AppDatabase? database;
  final notes = <String, ChatNotes>{};

  /// The chats of [notes] whose store does not have them yet.
  final unsaved = <String>{};

  /// The ids chats have now, and had before.
  final now = <String, String>{};
  final before = <String, String>{};

  void add(String chatId, ChatNotes added) =>
      notes[chatId] = {...?notes[chatId], ...added};

  void moved(String from, String to) {
    now[from] = to;
    before[to] = from;
    if (notes.remove(from) case final own?) {
      notes[to] = {...own, ...?notes[to]};
    }
    if (unsaved.remove(from)) unsaved.add(to);
  }

  /// Stores what is not stored yet, also from a time it failed.
  Future<void> save() async {
    final database = this.database;
    if (database == null) return;
    for (final id in unsaved.toList()) {
      final own = notes[id];
      if (own == null) continue;
      try {
        // Its server may have made the chat since: its note has moved then.
        final stored = await database.transaction(() async {
          final now = await database.syncMetaDao.getChatRemapTarget(id) ?? id;
          final key = '$kChatConnectionKeyPrefix$now';
          final had = decodeChatNotes(await database.appCacheDao.getValue(key));
          await database.appCacheDao.setValue(
            key,
            encodeChatNotes(_withoutEnded({...had, ...own})),
            updatedAt: DateTime.now().millisecondsSinceEpoch,
          );
          return now;
        });
        if (identical(notes[id], own)) unsaved.remove(id);
        if (stored != id) moved(id, stored);
      } catch (error) {
        _failed('write', error);
      }
    }
  }
}

class ChatConnectionNotes extends AsyncNotifier<Map<String, ChatNotes>> {
  var _noted = _Noted(null);

  @override
  FutureOr<Map<String, ChatNotes>> build() {
    final database = ref.watch(appDatabaseProvider);
    if (!identical(database, _noted.database)) _noted = _Noted(database);
    final noted = _noted;
    // `remapRouteSyncProvider` runs in the phones' app only.
    final moves = ref
        .read(syncEngineProvider.notifier)
        .remapEvents
        .where((event) => event.entityKind == 'chat')
        .listen((event) => noted.moved(event.fromId, event.toId));
    ref.onDispose(moves.cancel);
    return database == null ? const {} : _read(database);
  }

  Future<Map<String, ChatNotes>> _read(AppDatabase database) async {
    try {
      return {
        for (final row in await database.appCacheDao.readChatConnections())
          row.key.substring(kChatConnectionKeyPrefix.length): decodeChatNotes(
            row.value,
          ),
      };
    } catch (error) {
      _failed('read', error);
      rethrow;
    }
  }

  void readAgain() => ref.invalidateSelf();

  /// What is noted of [modelId] in chat [chatId]: null while that is not known,
  /// which is not the same as no note.
  ({ChatConnectionNote? note})? of(String chatId, String modelId) {
    final id = _noted.now[chatId] ?? chatId;
    if (_noted.notes[id]?[modelId] case final note?) return (note: note);
    if (state.isLoading || state.hasError) return null;
    return (note: _stored(id)[modelId]);
  }

  /// All that is noted of chat [chatId], once the notes are read.
  ChatNotes allOf(String chatId) {
    final id = _noted.now[chatId] ?? chatId;
    return _withoutEnded({..._stored(id), ...?_noted.notes[id]});
  }

  ChatNotes _stored(String id) =>
      state.value?[id] ?? state.value?[_noted.before[id]] ?? const {};

  /// Notes who answers chat [chatId] of the account whose store is [database]
  /// from now on. What could not be stored before is tried again with it.
  Future<void> put(
    AppDatabase? database,
    String chatId,
    Iterable<ChatConnectionNote> notes,
  ) {
    final noted = ref.mounted && identical(database, _noted.database)
        ? _noted
        // Another account is in use by now: only its own store is told.
        : _Noted(database);
    final id = noted.now[chatId] ?? chatId;
    const none = ChatConnectionNote.account(ChatConnectionNote.ownModel);
    final added = {
      for (final note in notes)
        if (!identical(noted, _noted) || switch (of(id, note.modelId)) {
          (note: null) => note != none,
          final told => told?.note != note,
        })
          note.modelId: note,
    };
    if (added.isNotEmpty) {
      noted
        ..add(id, added)
        ..unsaved.add(id);
      if (identical(noted, _noted)) ref.notifyListeners();
    }
    return noted.save();
  }
}

void _failed(String what, Object error) => DebugLogger.warning(
  'connection-note-$what-failed',
  scope: 'chat/models',
  data: {'errorType': error.runtimeType.toString()},
);
