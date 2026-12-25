part of 'app_providers.dart';

/// Whether the server makes every new chat temporary for this account.
///
/// Open WebUI 0.12 refuses to create chats for a non-admin whose
/// `chat.temporary` and `chat.temporary_enforced` permissions are both on, and
/// its web client then keeps temporary chat on with no toggle. Chats that
/// already exist go on as before.
final temporaryChatEnforcedProvider = Provider<bool>((ref) {
  if (ref.watch(apiServiceProvider) == null) return false;
  final user = ref.watch(currentUserProvider2);
  if (user == null || user.role == 'admin') return false;
  final chat = ref.watch(accountPermissionsProvider)?['chat'];
  return chat is Map &&
      chat['temporary'] != false &&
      chat['temporary_enforced'] == true;
});

/// Whether the account may have temporary chats.
///
/// Open WebUI's web client shows a non-admin without `chat.temporary` no
/// switch, and starts no chat as one. The server refuses none by itself, so a
/// temporary chat that is open goes on. Rights not known yet, or without a word
/// about it, allow them.
final temporaryChatAllowedProvider = Provider<bool>((ref) {
  if (ref.watch(apiServiceProvider) == null) return true;
  final user = ref.watch(currentUserProvider2);
  if (user == null || user.role == 'admin') return true;
  final chat = ref.watch(accountPermissionsProvider)?['chat'];
  return chat is! Map || chat['temporary'] != false;
});

/// Whether a new chat with [model] may be a temporary one. The account's right
/// ([temporaryChatAllowedProvider]) is about what goes through its server: not
/// a model that runs from this device, nor Hermes's and LibreChat's, which
/// have rules of their own.
bool mayStartTemporaryChat(
  T Function<T>(ProviderListenable<T>) read,
  Model? model,
) =>
    directBindingOf(model)?.source == DirectModelSource.device ||
    model != null && (isHermesModel(model) || isLibreChatModel(model)) ||
    read(temporaryChatAllowedProvider);

/// Whether a new chat with [model] starts as a temporary one: the server
/// enforces it, or the user's setting asks for it where it may be one.
bool newChatStartsTemporary(
  T Function<T>(ProviderListenable<T>) read,
  Model? model,
) =>
    read(temporaryChatEnforcedProvider) ||
    read(appSettingsProvider).temporaryChatByDefault &&
        mayStartTemporaryChat(read, model);

/// Whether the message box on show holds words, or is hearing them, as the host
/// that draws it says. Its files and context are the core's to see.
final messageBoxHoldsWordsProvider = NotifierProvider<MessageBoxWords, bool>(
  MessageBoxWords.new,
);

class MessageBoxWords extends Notifier<bool> {
  @override
  bool build() => false;

  void set(bool holds) => state = holds;
}

/// Whether the current chat session is temporary (not persisted to server).
///
/// When true, conversations use `local:{socketId}` IDs and skip all
/// server persistence. Resets on app restart unless the user has
/// `temporaryChatByDefault` enabled in settings, or the server enforces
/// temporary chats ([newChatStartsTemporary]).
@riverpod
class TemporaryChatEnabled extends _$TemporaryChatEnabled {
  /// The setting asked for a temporary chat as this one began, and nothing of
  /// the user's is in it yet. What they begin to write is written for the
  /// switch they see: from then on it is theirs, and only they change it, so
  /// that nothing begun as temporary is ever saved unasked.
  bool _bySetting = false;

  bool get _begun =>
      ref.read(messageBoxHoldsWordsProvider) ||
      ref.read(attachedFilesProvider).isNotEmpty ||
      ref.read(contextAttachmentsProvider).isNotEmpty;

  @override
  bool build() {
    // The account's permissions arrive after sign-in. Once they enforce
    // temporary chats, a chat not yet saved becomes temporary too, since the
    // server would refuse to create it.
    ref.listen(temporaryChatEnforcedProvider, (_, enforced) {
      final active = ref.read(activeConversationProvider);
      if (enforced && (active == null || isTemporaryChat(active.id))) {
        state = true;
      }
    });
    void begin() {
      if (_begun) _bySetting = false;
    }

    // The model and the rights arrive after a new chat began, or change
    // before anything is in it.
    void follow() {
      begin();
      if (_bySetting && ref.read(activeConversationProvider) == null) {
        state =
            ref.read(temporaryChatEnforcedProvider) ||
            mayStartTemporaryChat(ref.read, ref.read(selectedModelProvider));
      }
    }

    ref
      ..listen(messageBoxHoldsWordsProvider, (_, _) => begin())
      ..listen(attachedFilesProvider, (_, _) => begin())
      ..listen(contextAttachmentsProvider, (_, _) => begin())
      ..listen(temporaryChatAllowedProvider, (_, _) => follow())
      ..listen(selectedModelProvider, (_, _) => follow());
    return _newChatValue();
  }

  // Use ref.read (not watch) so settings changes don't reset
  // the ephemeral toggle state mid-conversation.
  bool _newChatValue() {
    _bySetting = ref.read(appSettingsProvider).temporaryChatByDefault;
    return newChatStartsTemporary(ref.read, ref.read(selectedModelProvider));
  }

  void set(bool value) {
    _bySetting = false;
    state = value;
  }

  /// Sets the state a new chat starts in: temporary when the user's setting
  /// asks for it or the server enforces it.
  void startNewChat() => state = _newChatValue();
}

/// Whether the chat on show is a temporary one. An open chat answers for itself;
/// the switch is the next new chat's, and may differ. [read] watches or reads.
bool openChatIsTemporary(T Function<T>(ProviderListenable<T>) read) {
  final chat = read(activeConversationProvider);
  if (chat == null) return read(temporaryChatEnabledProvider);
  return isUnstoredChat(chat) && !isHermesSessionConversation(chat);
}
