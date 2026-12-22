import 'dart:async';
import 'dart:convert';

import 'package:clock/clock.dart';
import 'package:meta/meta.dart';
import 'package:riverpod/riverpod.dart';

import 'package:conduit_core/database/chat_database_repository.dart'
    show ChatStorageKind;
import 'package:conduit_core/features/chat/composer/composer_draft_context.dart';
import 'package:conduit_core/features/chat/providers/chat_model_choice.dart'
    show modelForId;
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart'
    show hermesActiveConnectionIdProvider;
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/chat_entry_readiness_providers.dart';
import 'package:conduit_core/utils/debug_logger.dart';

/// The message box a photo picker was opened for, kept while it is open:
/// Android may close the app behind the camera and hand the photo over only
/// after a restart. Ids and a time, never a path, a picture or any words.
@immutable
final class PendingPhotoPick {
  const PendingPhotoPick({
    required this.backend,
    required this.account,
    required this.principal,
    required this.scope,
    required this.chatId,
    required this.storage,
    required this.modelId,
    required this.openedAt,
  });

  /// The message box on screen, or null where a restart has none to come
  /// back to: a temporary chat, a chat whose draft is not stored, a folder's
  /// new chat, or no model yet.
  static PendingPhotoPick? capture(ComposerDraftRead read) {
    final context = read(composerDraftContextProvider);
    final model = read(selectedModelProvider);
    final active = read(activeConversationProvider);
    if (context.store == null || context.temporary || model == null) {
      return null;
    }
    ChatStorageKind? storage;
    if (active != null) {
      storage =
          chatStorageKindOf(active) ??
          (conversationUsesOpenWebUiStorage(active)
              ? ChatStorageKind.openWebUi
              : null);
      if (storage == null) return null;
    } else if (read(pendingFolderIdProvider) != null) {
      return null;
    }
    return PendingPhotoPick(
      backend: context.owner.backend,
      account: context.owner.account,
      principal: context.owner.principal,
      scope: context.scope,
      chatId: context.chatId,
      storage: storage,
      modelId: model.id,
      openedAt: clock.now(),
    );
  }

  /// A photo older than this is not brought back.
  static const maxAge = Duration(hours: 24);

  final String backend;
  final String account;
  final String principal;
  final String scope;

  /// Empty for a new chat.
  final String chatId;

  /// Where the chat is stored; null for a new chat.
  final ChatStorageKind? storage;
  final String modelId;
  final DateTime openedAt;

  Future<void> remember() => PreferencesStore.put(
    PreferenceKeys.pendingPhotoPick,
    jsonEncode({
      'backend': backend,
      'account': account,
      'principal': principal,
      'scope': scope,
      'chatId': chatId,
      'storage': storage?.name,
      'modelId': modelId,
      'openedAt': openedAt.millisecondsSinceEpoch,
    }),
  );

  static Future<void> forget() =>
      PreferencesStore.remove(PreferenceKeys.pendingPhotoPick);

  /// What the last run left behind, removed as it is read; null when there is
  /// none, or it is too old.
  static PendingPhotoPick? take() {
    final raw = PreferencesStore.getString(PreferenceKeys.pendingPhotoPick);
    if (raw == null) return null;
    unawaited(forget().catchError((Object _) {}));
    try {
      final json = jsonDecode(raw) as Map<String, dynamic>;
      final storage = json['storage'] as String?;
      final pick = PendingPhotoPick(
        backend: json['backend'] as String,
        account: json['account'] as String,
        principal: json['principal'] as String,
        scope: json['scope'] as String,
        chatId: json['chatId'] as String,
        storage: storage == null
            ? null
            : ChatStorageKind.values.byName(storage),
        modelId: json['modelId'] as String,
        openedAt: DateTime.fromMillisecondsSinceEpoch(json['openedAt'] as int),
      );
      final age = clock.now().difference(pick.openedAt);
      return age.isNegative || age > maxAge ? null : pick;
    } catch (error) {
      DebugLogger.warning(
        'pending-photo-unreadable',
        scope: 'chat/attachments',
        data: {'errorType': error.runtimeType.toString()},
      );
      return null;
    }
  }

  /// Whether the message box on screen is this one, its model included: the
  /// model's backend decides where a photo goes.
  bool isShown(ComposerDraftRead read) {
    final context = read(composerDraftContextProvider);
    return _isShownIn(context) && read(selectedModelProvider)?.id == modelId;
  }

  bool _isShownIn(ComposerDraftContext context) =>
      !context.temporary &&
      context.owner.backend == backend &&
      context.owner.account == account &&
      context.owner.principal == principal &&
      context.scope == scope &&
      context.chatId == chatId;

  bool _accountInUse(ComposerDraftRead read) {
    if (backend == 'hermes') {
      return read(hermesActiveConnectionIdProvider) == account;
    }
    final owner = resolveComposerDraftContext(
      read,
      active: null,
      selected: null,
      pendingFolderId: null,
      temporaryEnabled: false,
    ).owner;
    return owner.account == account && owner.principal == principal;
  }
}

/// Shows [pick]'s message box again after a restart, with the model it had.
/// False, with nothing said, when it cannot: signed out or another account in
/// use, the chat gone, the model no longer offered, or the person already
/// somewhere else. [openChat] opens a saved chat as the chat list does.
Future<bool> returnToPhotoPick(
  Ref ref,
  PendingPhotoPick pick, {
  required Future<bool> Function(Conversation chat) openChat,
  Duration timeout = const Duration(seconds: 30),
}) async {
  if (!await waitForChatEntryReady(ref, timeout: timeout)) return false;
  // The account's server and user can still be loading once chat is ready.
  final deadline = clock.now().add(timeout);
  while (ref.mounted && !pick._accountInUse(ref.read)) {
    if (!clock.now().isBefore(deadline)) return false;
    await Future<void>.delayed(const Duration(milliseconds: 100));
  }
  if (!ref.mounted) return false;

  final storage = pick.storage;
  if (ref.read(activeConversationProvider) == null && storage != null) {
    final opened = await openChat(
      withChatStorageProvenance(
        Conversation(
          id: pick.chatId,
          title: '',
          createdAt: pick.openedAt,
          updatedAt: pick.openedAt,
        ),
        storage,
      ),
    );
    if (!opened || !ref.mounted) return false;
  }
  if ((ref.read(activeConversationProvider)?.id ?? '') != pick.chatId) {
    return false;
  }

  final model = await modelForId(ref.read, pick.modelId);
  if (model == null ||
      !ref.mounted ||
      (ref.read(activeConversationProvider)?.id ?? '') != pick.chatId) {
    return false;
  }
  if (ref.read(selectedModelProvider)?.id != model.id) {
    // One the person has picked since the restart stays.
    if (ref.read(isManualModelSelectionProvider)) return false;
    ref.read(isManualModelSelectionProvider.notifier).set(true);
    ref.read(selectedModelProvider.notifier).set(model, allowHidden: true);
  }
  return pick.isShown(ref.read);
}
