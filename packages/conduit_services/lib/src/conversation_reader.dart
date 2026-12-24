import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:riverpod/misc.dart' show ProviderListenable;
import 'package:riverpod/riverpod.dart';

/// A reader that answers [activeConversationProvider] with one chat and
/// everything else from the account's container: how the daemon asks a
/// core rule written for the open chat about any chat.
final class ConversationReader {
  ConversationReader(this._container, this._conversation);

  final ProviderContainer _container;
  final Conversation _conversation;

  T read<T>(ProviderListenable<T> provider) =>
      identical(provider, activeConversationProvider)
      ? _conversation as T
      : _container.read(provider);
}
