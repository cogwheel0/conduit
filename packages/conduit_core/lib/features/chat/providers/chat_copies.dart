import 'package:riverpod/riverpod.dart';

/// The chats and Hermes sessions a server is copying now: a second press for
/// one of them makes no second copy.
final chatCopiesProvider = Provider<Set<String>>((_) => {});
