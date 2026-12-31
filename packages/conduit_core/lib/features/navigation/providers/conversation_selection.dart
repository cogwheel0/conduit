import 'dart:async';

import 'package:dio/dio.dart' show DioException;
import 'package:meta/meta.dart';
import 'package:riverpod/misc.dart' show ProviderListenable;
import 'package:riverpod/riverpod.dart';

import 'package:conduit_core/database/account_storage_isolation.dart';
import 'package:conduit_core/database/chat_database_repository.dart'
    show ChatStorageKind;
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/chat/composer/draft_boxes.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    as chat;
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart'
    show libreChatDatabaseProvider;
import 'package:conduit_core/features/librechat/providers/librechat_sync_providers.dart'
    show LibreChatAccountChangedException, LibreChatChatUnavailableException;
import 'package:conduit_core/features/librechat/services/librechat_errors.dart'
    show LibreChatApiException, LibreChatSessionExpiredException;
import 'package:conduit_core/features/navigation/providers/chat_opening.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/primary_account_providers.dart';
import 'package:conduit_core/utils/debug_logger.dart';

final conversationSelectionTimeoutProvider = Provider<Duration>(
  (ref) => const Duration(seconds: 10),
);

/// How long a chat that is read from its server is waited for while its page
/// is shown ([ChatOpenings]): as long as a request may take.
final conversationFetchTimeoutProvider = Provider<Duration>(
  (ref) => const Duration(seconds: 30),
);

@immutable
class ConversationSelectionState {
  const ConversationSelectionState({
    this.generation = 0,
    this.pendingConversationId,
    this.pendingTitle,
    this.isLoading = false,
  });

  final int generation;
  final String? pendingConversationId;

  /// What the list it was chosen from calls that chat; null where nothing did,
  /// as for a link.
  final String? pendingTitle;
  final bool isLoading;
}

enum ConversationSelectionDisposition { committed, canceled, failed }

/// What came of opening a chat's link
/// ([ConversationSelectionController.selectLink]).
enum SharedLinkOpening {
  /// The linked chat is open, or the account's own chat a share goes on in.
  opened,

  /// Something else was opened meanwhile, or another account is in charge.
  canceled,

  /// No saved Open WebUI account is on its server, which was not asked.
  noAccount,

  /// Another saved account is, not the one in charge. Not asked either.
  otherAccount,

  /// See [chat.SharedChatRefusal].
  unavailable,
  signedOut,

  /// The server could not be reached.
  offline,
  failed,
}

@immutable
class ConversationSelectionResult {
  const ConversationSelectionResult._(
    this.disposition, {
    this.error,
    this.stackTrace,
  });

  const ConversationSelectionResult.committed()
    : this._(ConversationSelectionDisposition.committed);

  const ConversationSelectionResult.canceled()
    : this._(ConversationSelectionDisposition.canceled);

  const ConversationSelectionResult.failed(Object error, StackTrace stackTrace)
    : this._(
        ConversationSelectionDisposition.failed,
        error: error,
        stackTrace: stackTrace,
      );

  final ConversationSelectionDisposition disposition;
  final Object? error;
  final StackTrace? stackTrace;
}

/// A host records its navigation state immediately before publication.
class ConversationSelectionController
    extends Notifier<ConversationSelectionState> {
  void beforePublish(Conversation selected) {}

  Completer<void>? _superseded;

  /// Links asked about so far: only the last one opens.
  int _sharedAsked = 0;

  /// The last generation whose chat was opened.
  int? _committed;

  /// The generation a linked chat is being opened under.
  int? _sharedGeneration;

  @override
  ConversationSelectionState build() {
    ref.onDispose(() {
      final cancellation = _superseded;
      if (cancellation != null && !cancellation.isCompleted) {
        cancellation.complete();
      }
    });
    return const ConversationSelectionState();
  }

  bool _ownsGeneration(int generation) =>
      ref.mounted && state.generation == generation;

  bool _ownsIntent(int generation, OpenWebUiConversationSelectionOwner owner) =>
      _ownsGeneration(generation) &&
      openWebUiConversationSelectionOwnerIsCurrent(ref, owner);

  /// Supersedes the pending selection without opening another conversation.
  void cancel() {
    ref.read(chatOpeningProvider.notifier).givesWay();
    cancelForAccount();
  }

  /// [cancel] as the account changes: nothing else was chosen, and the change
  /// may be a step of opening a chat ([ChatOpenAttempt.entering]).
  void cancelForAccount() {
    final cancellation = _superseded;
    _superseded = null;
    state = ConversationSelectionState(generation: state.generation + 1);
    ref.read(chat.isLoadingConversationProvider.notifier).set(false);
    if (cancellation != null && !cancellation.isCompleted) {
      cancellation.complete();
    }
  }

  /// Supersedes the linked chat being opened ([selectLink]), if one is: the
  /// person went elsewhere meanwhile. Another chat's opening goes on.
  void cancelShared() {
    _sharedAsked++;
    if (state.isLoading && _sharedGeneration == state.generation) cancel();
  }

  ({Future<void> departed, bool Function() didDepart, void Function() close})
  _watchOwnerDeparture(OpenWebUiConversationSelectionOwner owner) {
    final departed = Completer<void>();
    final closeSubscriptions = <void Function()>[];

    void signal() {
      if (!departed.isCompleted) departed.complete();
    }

    void checkCurrent() {
      if (!openWebUiConversationSelectionOwnerIsCurrent(ref, owner)) {
        signal();
      }
    }

    final authSubscription = ref.listen<Object>(
      openWebUiAuthSessionEpochProvider,
      (_, next) {
        if (!identical(next, owner.authSessionEpoch)) signal();
      },
    );
    closeSubscriptions.add(authSubscription.close);

    void watch<T>(ProviderListenable<T> provider) {
      final subscription = ref.listen<T>(provider, (_, _) => checkCurrent());
      closeSubscriptions.add(subscription.close);
    }

    watch(activeServerProvider);
    watch(apiServiceProvider);
    checkCurrent();

    return (
      departed: departed.future,
      didDepart: () => departed.isCompleted,
      close: () {
        for (final close in closeSubscriptions) {
          close();
        }
      },
    );
  }

  /// For a chat with a [page], that is told once the chat has to be waited for:
  /// it is not on this device, or its account's store is not open yet. Its
  /// server may take as long as a request may then. Any other page gives way.
  Future<ConversationSelectionResult> select(
    Conversation summary, {
    ChatOpenAttempt? page,
  }) async {
    // Another choice can have come since its page was asked for.
    if (!(page?.stillWanted ?? true)) {
      return const ConversationSelectionResult.canceled();
    }
    if (page == null) ref.read(chatOpeningProvider.notifier).givesWay();
    final previousCancellation = _superseded;
    if (previousCancellation != null && !previousCancellation.isCompleted) {
      previousCancellation.complete();
    }
    final cancellation = Completer<void>();
    _superseded = cancellation;

    final scopedId = conversationScopedId(summary);
    final generation = state.generation + 1;
    final storage = chatStorageKindOf(summary);
    // The demo's chats are no account's, and here.
    final usesOpenWebUiStorage =
        chat.conversationUsesOpenWebUiStorage(summary) && !demoIsOn(ref.read);
    state = ConversationSelectionState(
      generation: generation,
      pendingConversationId: scopedId,
      pendingTitle: summary.title.isEmpty ? null : summary.title,
      isLoading: true,
    );
    ref.read(chat.isLoadingConversationProvider.notifier).set(true);

    // Another chat can take the page's place without being selected here.
    page?.over.then((_) {
      if (_ownsGeneration(generation) && _committed != generation) {
        cancelForAccount();
      }
    });

    DebugLogger.log(
      'selection-start',
      scope: 'navigation/conversation-selection',
      data: {
        'id': scopedId,
        'generation': generation,
        'storage': storage?.name ?? 'unknown',
      },
    );

    try {
      final result = usesOpenWebUiStorage
          ? await _selectOpenWebUi(
              summary,
              scopedId: scopedId,
              generation: generation,
              canceled: cancellation.future,
              page: page,
            )
          : await _selectLocal(
              summary,
              scopedId: scopedId,
              generation: generation,
              canceled: cancellation.future,
              page: page,
            );
      return result;
    } catch (error, stackTrace) {
      if (!_ownsGeneration(generation)) {
        return const ConversationSelectionResult.canceled();
      }
      DebugLogger.error(
        'selection-failed',
        scope: 'navigation/conversation-selection',
        error: error,
        stackTrace: stackTrace,
        data: {'id': scopedId, 'generation': generation},
      );
      return ConversationSelectionResult.failed(error, stackTrace);
    } finally {
      if (_ownsGeneration(generation)) {
        state = ConversationSelectionState(generation: generation);
        ref.read(chat.isLoadingConversationProvider.notifier).set(false);
      }
      if (identical(_superseded, cancellation)) {
        _superseded = null;
      }
    }
  }

  /// Opens the chat [link] names, through the account in charge: a shared one
  /// read-only, one of the account's own as [select] does, from this device
  /// when it is here. Whatever is opened last stays open.
  ///
  /// Nothing is asked of a server the account in charge is not on; what kept
  /// it from opening is the answer.
  Future<SharedLinkOpening> selectLink(
    chat.ChatLink link, {
    ChatOpenAttempt? page,
  }) async {
    final asked = ++_sharedAsked;
    final before = state.generation;
    final account = await chat.chatLinkAccount(ref, link);
    if (!ref.mounted || asked != _sharedAsked || state.generation != before) {
      return SharedLinkOpening.canceled;
    }
    switch (account.kind) {
      case chat.SharedLinkAccountKind.none:
        return SharedLinkOpening.noAccount;
      case chat.SharedLinkAccountKind.other:
        return SharedLinkOpening.otherAccount;
      case chat.SharedLinkAccountKind.inCharge:
    }
    return switch (link) {
      chat.SharedChatLink() => _openShared(link),
      chat.OwnChatLink(:final chatId) => _openOwn(
        chatId,
        ChatStorageKind.openWebUi,
        page,
      ),
    };
  }

  /// Opens the chat under [chatId], from a link that names no server
  /// (`conduit://chat/{id}`): a chat of the account in charge as [selectLink]
  /// opens one, else one kept on this device alone. Never
  /// [SharedLinkOpening.noAccount] or [SharedLinkOpening.otherAccount].
  Future<SharedLinkOpening> selectById(
    String chatId, {
    ChatOpenAttempt? page,
  }) async {
    final asked = ++_sharedAsked;
    final before = state.generation;
    final storage = await _storageOf(chatId);
    if (!ref.mounted || asked != _sharedAsked || state.generation != before) {
      return SharedLinkOpening.canceled;
    }
    return storage == null
        ? SharedLinkOpening.unavailable
        : _openOwn(chatId, storage, page);
  }

  /// Where the chat under [chatId] is read from, or null when it is not on
  /// this device and no server can be asked for it.
  Future<ChatStorageKind?> _storageOf(String chatId) async {
    final libreChat =
        ref.read(primaryAccountKindProvider) == PrimaryAccountKind.libreChat;
    if (!libreChat) {
      // As in [chat.chatLinkAccount]: chat is ready before the server is read.
      try {
        await ref.read(activeServerProvider.future);
      } catch (_) {
        // Unread, it leaves no client either.
      }
      if (!ref.mounted) return null;
    } else {
      await _libreChatStoreOpened();
      if (!ref.mounted) return null;
    }
    final account = libreChat
        ? ChatStorageKind.libreChat
        : ChatStorageKind.openWebUi;
    final stored = ref.read(chatDatabaseRepositoryProvider);
    for (final storage in [account, ChatStorageKind.directLocal]) {
      if (await stored.resolveChat(chatId, preferred: storage) != null) {
        return storage;
      }
    }
    if (!ref.mounted || !chat.isLinkedChatId(chatId)) return null;
    return libreChat || ref.read(apiServiceProvider) != null ? account : null;
  }

  /// Waits for the LibreChat account's store while it is still opening, as
  /// [_selectOpenWebUi] waits for Open WebUI's, and no longer.
  Future<void> _libreChatStoreOpened() async {
    if (ref.read(libreChatDatabaseProvider) != null) return;
    final opened = Completer<void>();
    final watch = ref.container.listen(libreChatDatabaseProvider, (_, next) {
      if (next != null && !opened.isCompleted) opened.complete();
    });
    try {
      await opened.future.timeout(
        ref.read(conversationSelectionTimeoutProvider),
        onTimeout: () {},
      );
    } finally {
      watch.close();
    }
  }

  Future<SharedLinkOpening> _openShared(chat.SharedChatLink link) async {
    final owner = captureOpenWebUiConversationSelectionOwner(ref);
    if (owner == null) return SharedLinkOpening.failed;

    cancel();
    final cancellation = _superseded = Completer<void>();
    final generation = _sharedGeneration = state.generation;
    state = ConversationSelectionState(
      generation: generation,
      pendingConversationId: link.chatId,
      isLoading: true,
    );
    ref.read(chat.isLoadingConversationProvider.notifier).set(true);
    final ownerWatch = _watchOwnerDeparture(owner);
    final String? own;
    try {
      final read = await Future.any<chat.SharedChatRead?>([
        chat.readSharedChatLink(ref, link),
        cancellation.future.then((_) => null),
        ownerWatch.departed.then((_) => null),
      ]);
      if (read == null ||
          ownerWatch.didDepart() ||
          !_ownsIntent(generation, owner)) {
        return SharedLinkOpening.canceled;
      }
      own = read.ownChatId;
      if (read.conversation case final shared?) {
        _commit(shared, shared, scopedId: shared.id);
        return SharedLinkOpening.opened;
      }
    } on DioException catch (error) {
      if (!_ownsIntent(generation, owner)) return SharedLinkOpening.canceled;
      return whyNot(error);
    } catch (error, stackTrace) {
      if (!_ownsIntent(generation, owner)) return SharedLinkOpening.canceled;
      DebugLogger.error(
        'shared-link-failed',
        scope: 'navigation/conversation-selection',
        error: error.runtimeType,
        stackTrace: stackTrace,
      );
      return SharedLinkOpening.failed;
    } finally {
      ownerWatch.close();
      if (_ownsGeneration(generation)) {
        state = ConversationSelectionState(generation: generation);
        ref.read(chat.isLoadingConversationProvider.notifier).set(false);
      }
      if (identical(_superseded, cancellation)) _superseded = null;
    }
    // The share goes on in a chat the account may write in: that chat.
    return _openOwn(own!, ChatStorageKind.openWebUi, null);
  }

  Future<SharedLinkOpening> _openOwn(
    String id,
    ChatStorageKind storage,
    ChatOpenAttempt? page,
  ) async {
    final summary = withChatStorageProvenance(
      Conversation(
        id: id,
        title: '',
        createdAt: DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
        updatedAt: DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
      ),
      storage,
    );
    // Read again, the chat on screen would lose what is not stored yet.
    if (isSameStoredConversation(
      ref.read(activeConversationProvider),
      summary,
    )) {
      cancel();
      return SharedLinkOpening.opened;
    }
    final selecting = select(summary, page: page);
    _sharedGeneration = state.generation;
    final result = await selecting;
    return switch (result.disposition) {
      ConversationSelectionDisposition.committed => SharedLinkOpening.opened,
      ConversationSelectionDisposition.canceled => SharedLinkOpening.canceled,
      ConversationSelectionDisposition.failed => whyNot(result.error),
    };
  }

  /// Why a chat did not open, for its [error].
  static SharedLinkOpening whyNot(Object? error) => switch (error) {
    TimeoutException() => SharedLinkOpening.offline,
    DioException() => switch (chat.sharedChatRefusal(error)) {
      chat.SharedChatRefusal.unavailable => SharedLinkOpening.unavailable,
      chat.SharedChatRefusal.signedOut => SharedLinkOpening.signedOut,
      null when error.response == null => SharedLinkOpening.offline,
      null => SharedLinkOpening.failed,
    },
    LibreChatChatUnavailableException() ||
    LibreChatApiException(statusCode: 404) => SharedLinkOpening.unavailable,
    LibreChatSessionExpiredException() => SharedLinkOpening.signedOut,
    LibreChatApiException(unanswered: _?) => SharedLinkOpening.offline,
    _ => SharedLinkOpening.failed,
  };

  Future<ConversationSelectionResult> _selectLocal(
    Conversation summary, {
    required String scopedId,
    required int generation,
    required Future<void> canceled,
    ChatOpenAttempt? page,
  }) async {
    // Switching away and back while the read is outstanding still retires
    // this selection. Comparing the account only at completion misses it.
    final primary = ref.read(personInChargeProvider);
    final departed = Completer<void>();
    // Each by itself: one made of both would not hear of a way there and back.
    final subscriptions = [
      for (final owner in <ProviderListenable<Object>>[
        primaryAccountProvider,
        activeAccountHolderProvider,
      ])
        ref.listen(owner, (previous, next) {
          if (previous != next && !departed.isCompleted) departed.complete();
        }),
    ];
    final Conversation? full;
    try {
      ref.invalidate(loadConversationProvider(scopedId));
      full = await _loadUntilCanceled(
        scopedId,
        Future.any([canceled, departed.future]),
        page: page,
      );
    } on LibreChatAccountChangedException {
      _logCanceled(scopedId, generation, reason: 'owner-changed');
      return const ConversationSelectionResult.canceled();
    } finally {
      for (final subscription in subscriptions) {
        subscription.close();
      }
    }
    if (!_ownsGeneration(generation)) {
      _logCanceled(scopedId, generation, reason: 'superseded');
      return const ConversationSelectionResult.canceled();
    }
    if (full == null ||
        departed.isCompleted ||
        ref.read(personInChargeProvider) != primary) {
      _logCanceled(scopedId, generation, reason: 'owner-changed');
      return const ConversationSelectionResult.canceled();
    }
    if (!(page?.stillWanted ?? true)) {
      _logCanceled(scopedId, generation, reason: 'not-wanted');
      return const ConversationSelectionResult.canceled();
    }
    _commit(summary, full, scopedId: scopedId);
    _logCommitted(scopedId, generation, attempt: 1);
    return const ConversationSelectionResult.committed();
  }

  Future<ConversationSelectionResult> _selectOpenWebUi(
    Conversation summary, {
    required String scopedId,
    required int generation,
    required Future<void> canceled,
    ChatOpenAttempt? page,
  }) async {
    final owner = captureOpenWebUiConversationSelectionOwner(ref);
    if (owner == null) {
      throw StateError('OpenWebUI account ownership is unavailable');
    }

    final ownerWatch = _watchOwnerDeparture(owner);
    final operationCanceled = Future.any<void>([canceled, ownerWatch.departed]);
    try {
      final timeout = ref.read(conversationSelectionTimeoutProvider);
      final deadline = DateTime.now().add(timeout);
      final readable = captureOpenWebUiConversationRead(ref);
      if (readable == null ||
          !openWebUiConversationReadIsCertifiedForPublication(ref, readable)) {
        page?.waits();
      }
      await _awaitInitialIsolation(
        owner,
        generation,
        deadline,
        operationCanceled,
      );

      var attempt = 0;
      while (true) {
        if (ownerWatch.didDepart() || !_ownsIntent(generation, owner)) {
          _logCanceled(scopedId, generation, reason: 'owner-changed');
          return const ConversationSelectionResult.canceled();
        }

        final ownership = await _waitForCertifiedRead(
          owner,
          generation,
          deadline,
          operationCanceled,
        );
        if (ownership == null) {
          if (ownerWatch.didDepart() || !_ownsIntent(generation, owner)) {
            _logCanceled(scopedId, generation, reason: 'owner-changed');
            return const ConversationSelectionResult.canceled();
          }
          throw TimeoutException(
            'Timed out waiting for OpenWebUI conversation storage',
            timeout,
          );
        }

        attempt += 1;
        DebugLogger.log(
          'selection-load-attempt',
          scope: 'navigation/conversation-selection',
          data: {'id': scopedId, 'generation': generation, 'attempt': attempt},
        );

        Conversation full;
        try {
          ref.invalidate(loadConversationProvider(scopedId));
          final loaded = await _loadUntilCanceled(
            scopedId,
            operationCanceled,
            deadline: deadline,
            timeout: timeout,
            page: page,
          );
          if (loaded == null) {
            _logCanceled(
              scopedId,
              generation,
              reason: ownerWatch.didDepart() ? 'owner-changed' : 'superseded',
            );
            return const ConversationSelectionResult.canceled();
          }
          full = loaded;
        } on OpenWebUiConversationOwnershipException catch (error, stackTrace) {
          if (ownerWatch.didDepart() || !_ownsIntent(generation, owner)) {
            _logCanceled(scopedId, generation, reason: 'owner-changed');
            return const ConversationSelectionResult.canceled();
          }
          if (!DateTime.now().isBefore(deadline)) {
            Error.throwWithStackTrace(error, stackTrace);
          }
          DebugLogger.warning(
            'selection-retry-ownership',
            scope: 'navigation/conversation-selection',
            data: {
              'id': scopedId,
              'generation': generation,
              'attempt': attempt,
              'reason': error.reason.name,
            },
          );
          await _paceRetry(deadline, operationCanceled);
          continue;
        }

        if (ownerWatch.didDepart() || !_ownsIntent(generation, owner)) {
          _logCanceled(scopedId, generation, reason: 'owner-changed');
          return const ConversationSelectionResult.canceled();
        }
        if (!openWebUiConversationReadIsCertifiedForPublication(
          ref,
          ownership,
        )) {
          if (!DateTime.now().isBefore(deadline)) {
            throw TimeoutException(
              'OpenWebUI conversation ownership did not stabilize',
              timeout,
            );
          }
          DebugLogger.log(
            'selection-read-snapshot-replaced',
            scope: 'navigation/conversation-selection',
            data: {
              'id': scopedId,
              'generation': generation,
              'attempt': attempt,
            },
          );
          await _paceRetry(deadline, operationCanceled);
          continue;
        }

        if (!(page?.stillWanted ?? true)) {
          _logCanceled(scopedId, generation, reason: 'not-wanted');
          return const ConversationSelectionResult.canceled();
        }
        _commit(summary, full, scopedId: scopedId);
        _logCommitted(scopedId, generation, attempt: attempt);
        return const ConversationSelectionResult.committed();
      }
    } finally {
      ownerWatch.close();
    }
  }

  Future<void> _awaitInitialIsolation(
    OpenWebUiConversationSelectionOwner owner,
    int generation,
    DateTime deadline,
    Future<void> canceled,
  ) async {
    final settled = ref
        .read(openWebUiAccountStorageIsolationProvider.notifier)
        .settled;
    final remaining = deadline.difference(DateTime.now());
    if (remaining <= Duration.zero) return;

    final ownerChanged = Completer<void>();
    final closeSubscriptions = <void Function()>[];

    void signal() {
      if (!ownerChanged.isCompleted) ownerChanged.complete();
    }

    void watch<T>(ProviderListenable<T> provider) {
      final subscription = ref.listen<T>(provider, (_, _) => signal());
      closeSubscriptions.add(subscription.close);
    }

    watch(openWebUiAuthSessionEpochProvider);
    watch(activeServerProvider);
    final timer = Timer(remaining, signal);
    try {
      await Future.any<void>([settled, ownerChanged.future, canceled]);
    } finally {
      timer.cancel();
      for (final close in closeSubscriptions) {
        close();
      }
    }

    if (!_ownsIntent(generation, owner)) return;
  }

  Future<OpenWebUiConversationReadSnapshot?> _waitForCertifiedRead(
    OpenWebUiConversationSelectionOwner owner,
    int generation,
    DateTime deadline,
    Future<void> canceled,
  ) async {
    while (_ownsIntent(generation, owner)) {
      final ownership = captureOpenWebUiConversationRead(ref);
      if (ownership != null &&
          openWebUiConversationReadIsCertifiedForPublication(ref, ownership)) {
        return ownership;
      }
      if (!DateTime.now().isBefore(deadline)) return null;

      DebugLogger.log(
        'selection-waiting-for-ownership',
        scope: 'navigation/conversation-selection',
        data: {
          'generation': generation,
          'phase': ref.read(openWebUiDatabaseAccessProvider).name,
        },
      );
      await _waitForReadinessChange(owner, generation, deadline, canceled);
    }
    return null;
  }

  Future<void> _waitForReadinessChange(
    OpenWebUiConversationSelectionOwner owner,
    int generation,
    DateTime deadline,
    Future<void> canceled,
  ) async {
    final completer = Completer<void>();
    final closeSubscriptions = <void Function()>[];
    Timer? timer;

    void signal() {
      if (!completer.isCompleted) completer.complete();
    }

    void watch<T>(ProviderListenable<T> provider) {
      final subscription = ref.listen<T>(provider, (_, _) => signal());
      closeSubscriptions.add(subscription.close);
    }

    watch(openWebUiDatabaseAccessProvider);
    watch(openWebUiCertifiedDatabaseServerProvider);
    watch(appDatabaseProvider);
    watch(apiServiceProvider);
    watch(activeServerProvider);
    watch(openWebUiAuthSessionEpochProvider);

    final remaining = deadline.difference(DateTime.now());
    timer = Timer(
      remaining > Duration.zero ? remaining : Duration.zero,
      signal,
    );

    final ownership = captureOpenWebUiConversationRead(ref);
    if (!_ownsIntent(generation, owner) ||
        (ownership != null &&
            openWebUiConversationReadIsCertifiedForPublication(
              ref,
              ownership,
            ))) {
      signal();
    }

    try {
      await Future.any<void>([completer.future, canceled]);
    } finally {
      timer.cancel();
      for (final close in closeSubscriptions) {
        close();
      }
    }
  }

  Future<Conversation?> _loadUntilCanceled(
    String scopedId,
    Future<void> canceled, {
    DateTime? deadline,
    Duration? timeout,
    ChatOpenAttempt? page,
  }) async {
    Timer? timer;
    final timedOut = Completer<Conversation?>();
    void giveUpAfter(Duration wait, Duration? limit) {
      timer?.cancel();
      timer = Timer(wait > Duration.zero ? wait : Duration.zero, () {
        timedOut.completeError(
          TimeoutException('Timed out loading conversation', limit),
        );
      });
    }

    if (deadline != null) {
      giveUpAfter(deadline.difference(DateTime.now()), timeout);
    }
    final reads = ref.read(conversationReadsProvider);
    final unwatch = page == null
        ? null
        : reads.whenFromServer(scopedId, () {
            page.waits();
            final limit = ref.read(conversationFetchTimeoutProvider);
            giveUpAfter(limit, limit);
          });
    try {
      return await Future.any(<Future<Conversation?>>[
        loadConversationOnce(
          ref.container,
          scopedId,
        ).then<Conversation?>((conversation) => conversation),
        canceled.then<Conversation?>((_) => null),
        timedOut.future,
      ]);
    } finally {
      timer?.cancel();
      unwatch?.call();
    }
  }

  Future<void> _paceRetry(DateTime deadline, Future<void> canceled) async {
    final remaining = deadline.difference(DateTime.now());
    if (remaining <= Duration.zero) return;
    const retryDelay = Duration(milliseconds: 25);
    final delay = remaining < retryDelay ? remaining : retryDelay;
    final elapsed = Completer<void>();
    final timer = Timer(delay, elapsed.complete);
    try {
      await Future.any<void>([elapsed.future, canceled]);
    } finally {
      timer.cancel();
    }
  }

  void _commit(
    Conversation summary,
    Conversation full, {
    required String scopedId,
  }) {
    _committed = state.generation;
    ref.read(draftBoxesProvider).opening(full);
    ref.read(temporaryChatEnabledProvider.notifier).set(false);
    final outgoing = ref.read(activeConversationProvider);
    if (!isSameStoredConversation(outgoing, summary)) {
      chat.clearSelectedFiltersForConversationBoundary(ref);
      if (outgoing != null) {
        markConversationRead(ref, conversationScopedId(outgoing));
      }
    }

    final selectedReadAt = DateTime.now();
    markConversationRead(ref, scopedId, readAt: selectedReadAt);
    final currentReadAt = full.lastReadAt;
    final selected =
        currentReadAt == null || selectedReadAt.isAfter(currentReadAt)
        ? full.copyWith(lastReadAt: selectedReadAt)
        : full;
    ref.read(pendingFolderIdProvider.notifier).clear();
    beforePublish(selected);
    ref.read(activeConversationProvider.notifier).set(selected);
  }

  void _logCanceled(String scopedId, int generation, {required String reason}) {
    DebugLogger.log(
      'selection-canceled',
      scope: 'navigation/conversation-selection',
      data: {'id': scopedId, 'generation': generation, 'reason': reason},
    );
  }

  void _logCommitted(String scopedId, int generation, {required int attempt}) {
    DebugLogger.log(
      'selection-committed',
      scope: 'navigation/conversation-selection',
      data: {'id': scopedId, 'generation': generation, 'attempt': attempt},
    );
  }
}
