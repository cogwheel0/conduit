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

/// Whether a new chat with [model], as the switch is now, would be a temporary
/// one the account may not have: its message is refused, and so are its files.
bool refusedAsTemporary(
  T Function<T>(ProviderListenable<T>) read,
  Model? model,
) => !mayStartTemporaryChat(read, model) && read(temporaryChatEnabledProvider);

/// Whether a new chat with [model] starts as a temporary one: the server
/// enforces it, or the user's setting asks for it where it may be one.
bool newChatStartsTemporary(
  T Function<T>(ProviderListenable<T>) read,
  Model? model,
) =>
    read(temporaryChatEnforcedProvider) ||
    read(appSettingsProvider).temporaryChatByDefault &&
        mayStartTemporaryChat(read, model);

/// Whether the current chat session is temporary (not persisted to server).
///
/// When true, conversations use `local:{socketId}` IDs and skip all
/// server persistence. Resets on app restart unless the user has
/// `temporaryChatByDefault` enabled in settings, or the server enforces
/// temporary chats ([newChatStartsTemporary]).
@riverpod
class TemporaryChatEnabled extends _$TemporaryChatEnabled {
  /// The switch is the user's own in this new chat: it follows nothing.
  bool _moved = false;

  /// Whether the user turned the switch of this new chat themselves.
  bool get setByHand => _moved;

  /// A new chat starts: what the switch showed is the last one's.
  bool _fresh = false;

  /// The chat that was open when this was last worked out.
  String? _openId;

  /// Worked out from what it follows, never set by a listener: the first to read
  /// it after a change can be a widget that is being built.
  @override
  bool build() {
    final openId = ref.watch(
      activeConversationProvider.select((chat) => chat?.id),
    );
    final enforced = ref.watch(temporaryChatEnforcedProvider);
    final boxes = ref.read(messageBoxesProvider);
    ref.onDispose(boxes.whenEmpty(ref.invalidateSelf));
    // Asked, not watched: whose items the boxes hold depends on this switch.
    final beside = ref.read(draftBoxesProvider);
    ref.onDispose(beside.whenEmpty(ref.invalidateSelf));

    // Another chat on show ends the new one.
    if (openId != null && openId != _openId) _moved = false;
    _openId = openId;

    final shown = _fresh ? null : stateOrNull;
    _fresh = false;
    // The account's permissions arrive after sign-in. Once they enforce
    // temporary chats, a chat not yet saved becomes temporary too, since the
    // server would refuse to create it.
    if (enforced && (openId == null || isTemporaryChat(openId))) return true;
    // The model and the rights arrive after a new chat began, or change
    // before its first message. What is in it by then was written for the
    // switch as it shows, which stays: nothing begun as temporary is ever saved
    // unasked. Emptied, it follows them again.
    final begun = beside.heldInNewChat || boxes.beginNewChat;
    if (shown != null && (openId != null || _moved || begun)) return shown;
    // Read, not watched: a change of the setting is for the next new chat.
    return ref.read(appSettingsProvider).temporaryChatByDefault &&
        mayStartTemporaryChat(ref.watch, ref.watch(selectedModelProvider));
  }

  void set(bool value) {
    _moved = true;
    _fresh = false;
    state = value;
  }

  /// The switch as a new chat starts: temporary when the user's setting asks for
  /// it or the server enforces it.
  void startNewChat() {
    _moved = false;
    _fresh = true;
    ref.invalidateSelf();
  }
}

/// Whether the chat on show is a temporary one. An open chat answers for itself;
/// the switch is the next new chat's, and may differ. [read] watches or reads.
bool openChatIsTemporary(T Function<T>(ProviderListenable<T>) read) {
  final chat = read(activeConversationProvider);
  if (chat == null) return read(temporaryChatEnabledProvider);
  return isUnstoredChat(chat) && !isHermesSessionConversation(chat);
}

/// Whether an empty page may say that its chat stays out of the history: not a
/// new one with a model of Hermes's or LibreChat's, which keep every chat,
/// though the switch is on.
bool emptyChatStaysOutOfHistory(T Function<T>(ProviderListenable<T>) read) {
  if (!openChatIsTemporary(read)) return false;
  final model = read(selectedModelProvider);
  return read(activeConversationProvider) != null ||
      model == null ||
      !isHermesModel(model) && !isLibreChatModel(model);
}
