import 'dart:async';
import 'dart:convert';

import 'package:clock/clock.dart';
import 'package:meta/meta.dart';
import 'package:riverpod/misc.dart' show ProviderListenable;
import 'package:riverpod/riverpod.dart';

import 'package:conduit_core/database/chat_database_repository.dart'
    show ChatStorageKind;
import 'package:conduit_core/features/chat/composer/composer_draft_context.dart';
import 'package:conduit_core/features/chat/providers/chat_model_choice.dart'
    show modelForId;
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart'
    show hermesActiveConnectionIdProvider, hermesOpeningSessionIdProvider;
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/chat_entry_readiness_providers.dart';
import 'package:conduit_core/services/settings_service.dart'
    show appSettingsProvider;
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
    final storage = _storageOf(active);
    if (active == null
        ? read(pendingFolderIdProvider) != null
        : storage == null) {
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

  static ChatStorageKind? _storageOf(Conversation? chat) =>
      chatStorageKindOf(chat) ??
      (chat != null && conversationUsesOpenWebUiStorage(chat)
          ? ChatStorageKind.openWebUi
          : null);

  String get _record => jsonEncode({
    'backend': backend,
    'account': account,
    'principal': principal,
    'scope': scope,
    'chatId': chatId,
    'storage': storage?.name,
    'modelId': modelId,
    'openedAt': openedAt.microsecondsSinceEpoch,
  });

  Future<void> remember() =>
      PreferencesStore.put(PreferenceKeys.pendingPhotoPick, _record);

  /// Removes this pick's record; a later picker's stays.
  Future<void> forget() async {
    const key = PreferenceKeys.pendingPhotoPick;
    if (PreferencesStore.getString(key) == _record) {
      await PreferencesStore.remove(key);
    }
  }

  /// What the last run left behind, removed as it is read; null when there is
  /// none, or it is too old.
  static PendingPhotoPick? take() {
    final raw = PreferencesStore.getString(PreferenceKeys.pendingPhotoPick);
    if (raw == null) return null;
    unawaited(
      PreferencesStore.remove(PreferenceKeys.pendingPhotoPick)
          .catchError((Object _) {}),
    );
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
        openedAt: DateTime.fromMicrosecondsSinceEpoch(json['openedAt'] as int),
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
  bool isShown(ComposerDraftRead read) =>
      _boxShown(read) && read(selectedModelProvider)?.id == modelId;

  bool _boxShown(ComposerDraftRead read) {
    final context = read(composerDraftContextProvider);
    return !context.temporary &&
        context.owner.backend == backend &&
        context.owner.account == account &&
        context.owner.principal == principal &&
        context.scope == scope &&
        context.chatId == chatId &&
        _storageOf(read(activeConversationProvider)) == storage;
  }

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

/// Brings a [PendingPhotoPick] back after a restart, made as the app starts:
/// anything the person does from then on ends it, even once undone.
final class PhotoPickReturn {
  PhotoPickReturn(this._ref, this.pick) {
    _watch(activeConversationProvider, (chat) => chat != null);
    _watch(pendingFolderIdProvider, (folder) => folder != null);
    _watch(hermesOpeningSessionIdProvider, (session) => session != null);
    _watch(isLoadingConversationProvider, (loading) => loading && !_opening);
    _watch(isManualModelSelectionProvider, (picked) => picked);
  }

  final Ref _ref;
  final PendingPhotoPick pick;
  bool _touched = false;

  /// The chat being opened is the pick's own.
  bool _opening = false;

  void _watch<T>(ProviderListenable<T> provider, bool Function(T) touches) =>
      _ref.listen<T>(
        provider,
        (_, next) => _touched = _touched || touches(next),
        fireImmediately: true,
      );

  /// Whether the app is as it started, in the pick's account. Asked before
  /// each step that changes something.
  bool _untouched() =>
      _ref.mounted &&
      !_touched &&
      _ref.read(temporaryChatEnabledProvider) ==
          (_ref.read(temporaryChatEnforcedProvider) ||
              _ref.read(appSettingsProvider).temporaryChatByDefault) &&
      pick._accountInUse(_ref.read);

  /// Shows the pick's message box again, with the model it had. False, with
  /// nothing said, when it cannot. [openChat] opens a saved chat as the chat
  /// list does, if it is still wanted once loaded.
  Future<bool> show({
    required Future<bool> Function(
      Conversation chat,
      bool Function() stillWanted,
    )
    openChat,
    Duration timeout = const Duration(seconds: 30),
  }) async {
    if (!await waitForChatEntryReady(_ref, timeout: timeout)) return false;
    // The account's server and user can still be loading once chat is ready.
    final deadline = clock.now().add(timeout);
    while (_ref.mounted && !pick._accountInUse(_ref.read)) {
      if (!clock.now().isBefore(deadline)) return false;
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    if (!_untouched()) return false;
    final model = await modelForId(
      _ref.read,
      pick.modelId,
      isCurrent: _untouched,
    );
    if (model == null || !_untouched()) return false;
    if (pick.storage case final storage?) {
      _opening = true;
      final chat = withChatStorageProvenance(
        Conversation(
          id: pick.chatId,
          title: '',
          createdAt: pick.openedAt,
          updatedAt: pick.openedAt,
        ),
        storage,
      );
      if (!await openChat(chat, _untouched) || !_ref.mounted) return false;
    }
    if (!pick._boxShown(_ref.read)) return false;
    _ref.read(isManualModelSelectionProvider.notifier).set(true);
    _ref.read(selectedModelProvider.notifier).set(model, allowHidden: true);
    return pick.isShown(_ref.read);
  }
}
