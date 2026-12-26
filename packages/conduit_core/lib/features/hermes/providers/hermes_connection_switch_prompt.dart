import 'package:riverpod/riverpod.dart';

/// Asks the user whether to switch to the saved Hermes connection named
/// [connectionName]. Resolves false when declined or when nobody can be asked.
/// With [removed], the chat's own connection is gone, and the question is
/// whether to go on with the one named, which is in use: a no sends nothing.
/// [withoutHistory]: the connection in use starts without the chat so far.
/// [chatId] is the chat it is asked about.
typedef HermesConnectionSwitchPrompt = Future<bool> Function(
  String connectionName, {
  required bool removed,
  required bool withoutHistory,
  required String? chatId,
});

/// Offered before continuing a mixed chat whose Hermes session belongs to an
/// inactive saved connection. The core cannot localize the question, so the
/// host binds it (through its UI request port); the default declines, which
/// keeps starting a new session on the active connection.
final hermesConnectionSwitchPromptProvider =
    Provider<HermesConnectionSwitchPrompt>(
      (ref) =>
          (
            _, {
            required removed,
            required withoutHistory,
            required chatId,
          }) async => false,
    );
