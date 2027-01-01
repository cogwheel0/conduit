import 'package:riverpod/riverpod.dart';

/// The chats and Hermes sessions a server is copying now, each with the account or
/// connection it was asked in, whose ids are its own: a second press for one of them
/// makes no second copy.
final chatCopiesProvider = Provider<Set<(Object owner, String id)>>((_) => {});
