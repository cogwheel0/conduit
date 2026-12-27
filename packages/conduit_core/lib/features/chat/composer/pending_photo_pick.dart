import 'dart:async';
import 'dart:convert';

import 'package:clock/clock.dart';
import 'package:meta/meta.dart';
import 'package:riverpod/riverpod.dart';

import 'package:conduit_core/database/chat_database_repository.dart'
    show ChatStorageKind;
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart'
    show AuthNavigationState;
import 'package:conduit_core/features/chat/composer/composer_availability.dart'
    show modelTakesPictures;
import 'package:conduit_core/features/chat/composer/composer_draft_context.dart';
import 'package:conduit_core/features/chat/composer/launch_hold.dart';
import 'package:conduit_core/features/chat/providers/chat_model_choice.dart'
    show modelForId;
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart'
    show hermesActiveConnectionIdProvider, hermesConnectionsProvider;
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart'
    show libreChatRegistryProvider;
import 'package:conduit_core/features/navigation/providers/conversation_selection.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/chat_entry_readiness_providers.dart';
import 'package:conduit_core/providers/primary_account_providers.dart'
    show primaryAuthNavigationStateProvider;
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
    this.waitsFrom,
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
        ? read(pendingFolderIdProvider) != read(newChatFolderProvider)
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

  /// How long one from a new chat waits, once the app is back, for the next
  /// new chat with its model: any such chat is its message box.
  static const newChatWait = Duration(minutes: 10);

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

  /// When the start that brings it back read it ([left]).
  final DateTime? waitsFrom;

  /// When it is dropped.
  DateTime get _until {
    final aged = openedAt.add(maxAge);
    final waited = chatId.isEmpty ? waitsFrom?.add(newChatWait) : null;
    return waited != null && waited.isBefore(aged) ? waited : aged;
  }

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

  static const _key = PreferenceKeys.pendingPhotoPick;

  /// Whether a note may be on the disk: a removal that failed leaves one that
  /// the preferences' own copy no longer shows.
  static bool _mayBeStored = false;

  /// Tells a waiting pick ([shown]) that the note changed.
  static final _changes = StreamController<void>.broadcast();

  /// Notes what the picker about to open is for: [pick], or null when its
  /// photo is not brought back. Every picker does this, so that a photo found
  /// after a restart is always the noted one's.
  ///
  /// Throws when an earlier note may still be on the disk and cannot be
  /// replaced. That picker must not open: its photo could reach the earlier
  /// one's chat.
  static Future<void> note(PendingPhotoPick? pick) async {
    final earlier = _mayBeStored || PreferencesStore.containsKey(_key);
    if (pick == null && !earlier) return;
    _mayBeStored = true;
    try {
      await PreferencesStore.putChecked(_key, pick?._record);
      _mayBeStored = pick != null;
      _changes.add(null);
    } catch (error) {
      _logFailure('pending-photo-not-stored', error);
      if (earlier) rethrow;
    }
  }

  bool get _isStored => PreferencesStore.getString(_key) == _record;

  /// Whether the photo is still to go in: no picker has opened since, and it
  /// has not waited too long.
  bool get isNoted => _isStored && !clock.now().isAfter(_until);

  /// Lets go of it for good, unless a later picker's note took its place.
  Future<void> drop() async {
    if (_isStored) await note(null);
  }

  /// What the last run left behind; null when there is none, or it is too
  /// old. It stays until the next [note]: Android may close the app again
  /// while the photo is still being copied.
  static PendingPhotoPick? left() {
    final raw = PreferencesStore.getString(_key);
    if (raw == null) return null;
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
        waitsFrom: clock.now(),
      );
      final age = clock.now().difference(pick.openedAt);
      if (!age.isNegative && age <= maxAge) return pick;
    } catch (error) {
      _logFailure('pending-photo-unreadable', error);
    }
    unawaited(note(null).catchError((Object _) {}));
    return null;
  }

  static void _logFailure(String event, Object error) => DebugLogger.warning(
    event,
    scope: 'chat/attachments',
    data: {'errorType': error.runtimeType.toString()},
  );

  /// Whether the message box on screen is this one, its model included: the
  /// model's backend decides where a photo goes.
  bool isShown(ComposerDraftRead read) {
    final selected = read(selectedModelProvider);
    return selected?.id == modelId && _isBoxWith(read, selected);
  }

  /// Whether the message box on screen, with [model] chosen, is this one. A
  /// new chat's account follows from its model.
  bool _isBoxWith(ComposerDraftRead read, Model? model) {
    final active = read(activeConversationProvider);
    final context = resolveComposerDraftContext(
      read,
      active: active,
      selected: model,
      pendingFolderId: read(pendingFolderIdProvider),
      temporaryEnabled: openChatIsTemporary(read),
    );
    return !context.temporary &&
        context.owner.backend == backend &&
        context.owner.account == account &&
        context.owner.principal == principal &&
        context.scope == scope &&
        context.chatId == chatId &&
        _storageOf(active) == storage;
  }

  /// Lets go of this pick for good once its account is signed out of or
  /// removed, for as long as [ref] lives.
  void endWithAccount(Ref ref) {
    // Not [Ref.listen]: a provider that is only read has its listeners
    // paused.
    final watch = ref.container.listen<bool>(_keptProvider(this), (_, kept) {
      if (!kept) unawaited(drop().catchError((Object _) {}));
    }, fireImmediately: true);
    ref.onDispose(watch.close);
  }

  static final _keptProvider = Provider.autoDispose
      .family<bool, PendingPhotoPick>(
        (ref, pick) => pick._accountKept(ref.watch),
      );

  /// Waits until this message box is shown ([isShown]), whoever opens it, or
  /// the photo is no longer to go in ([isNoted]), or [ref] is disposed.
  Future<void> shown(Ref ref) async {
    final over = Completer<void>();
    void end() {
      if (!over.isCompleted) over.complete();
    }

    final watch = ref.container.listen<bool>(_shownProvider(this), (_, now) {
      if (now) end();
    }, fireImmediately: true);
    final changes = _changes.stream.listen((_) {
      if (!isNoted) end();
    });
    final expiry = Timer(_until.difference(clock.now()), end);
    final undo = ref.onDispose(end);
    await over.future;
    undo();
    expiry.cancel();
    unawaited(changes.cancel());
    watch.close();
  }

  static final _shownProvider = Provider.autoDispose
      .family<bool, PendingPhotoPick>((ref, pick) => pick.isShown(ref.watch));

  bool _accountKept(ComposerDraftRead read) {
    if (backend == 'hermes') {
      return read(hermesConnectionsProvider).any((c) => c.id == account);
    }
    // A Direct connection alone names no user, and has none to sign out.
    if (principal.isNotEmpty &&
        read(primaryAuthNavigationStateProvider) ==
            AuthNavigationState.needsLogin) {
      return false;
    }
    final openWebUi = read(serverConfigsProvider).value;
    final libreChat = read(libreChatRegistryProvider).value;
    return openWebUi == null ||
        libreChat == null ||
        account == 'local' ||
        openWebUi.any((saved) => saved.id == account) ||
        libreChat.accounts.any((saved) => saved.id == account) ||
        libreChat.unread.any((saved) => saved.accountId == account);
  }

  /// Waits after a start until chat can be used in this pick's account. False
  /// when another is in use, or none.
  Future<bool> accountReady(
    Ref ref, {
    Duration timeout = const Duration(seconds: 30),
  }) async {
    const step = Duration(milliseconds: 100);
    for (var waited = Duration.zero; ref.mounted; waited += step) {
      if (ref.read(chatEntryReadyProvider) && _accountInUse(ref.read)) {
        return true;
      }
      if (waited >= timeout) return false;
      await Future<void>.delayed(step);
    }
    return false;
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

  /// Shows this message box again, with the model it had, for as long as
  /// [hold] lasts. Nothing opens for a model that is gone or takes no
  /// pictures, or that nobody can say about now.
  Future<void> show(
    Ref ref,
    LaunchHold hold,
    ConversationSelectionController selection,
  ) async {
    Model? model;
    try {
      model = await modelForId(
        ref.read,
        modelId,
        isCurrent: () => hold.lasts,
      );
    } catch (error) {
      _logFailure('pending-photo-model-unread', error);
    }
    if (model == null ||
        !await modelTakesPictures(ref.read, model) ||
        !hold.lasts ||
        // Something outside may have started the app on a chat of its own.
        ref.read(activeConversationProvider) != null ||
        ref.read(isLoadingConversationProvider)) {
      return;
    }
    if (storage case final storage?) {
      hold.onEnd = selection.cancel;
      await selection.select(
        withChatStorageProvenance(
          Conversation(
            id: chatId,
            title: '',
            createdAt: openedAt,
            updatedAt: openedAt,
          ),
          storage,
        ),
      );
      hold.onEnd = null;
    }
    // A load the hold's end cancelled has shown nothing.
    if (!_isBoxWith(ref.read, model)) return;
    ref.read(isManualModelSelectionProvider.notifier).set(true);
    ref.read(selectedModelProvider.notifier).set(model, allowHidden: true);
  }
}
