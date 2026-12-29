part of 'turns_service.dart';

// ---------------------------------------------------------------------------
// turns.send in the app's open chat -- the app composer's tray
// ---------------------------------------------------------------------------

/// What a turn or a call is asked for with, taken together before its first
/// wait ([OpenChatSend.ask]): the account, and where it is for the app's open
/// chat, that chat and the model it used then. It may go on in that chat
/// though the app leaves it, never under another account.
final class TurnAsked {
  TurnAsked._(
    this.account,
    this._chat,
    this._modelOnceLeft,
    this._wanted,
    this._turn,
  );

  final AccountScope account;
  final bool Function()? _wanted;
  final Conversation? _chat;
  final FutureOr<Model?> Function()? _modelOnceLeft;

  /// Whether it still is, and under its account: a call may end while its
  /// model is looked up. Asked before anything found for it is selected (the
  /// chat's model, another Hermes gateway), which then stays as it is.
  bool get isWanted => account.isCurrent && (_wanted?.call() ?? true);

  /// Whether it is for the app's open chat, whose model the app decides.
  bool get inAppChat => _chat != null;

  /// The model of a turn in the app's open chat, taken as it was asked for.
  final TurnModel? _turn;
}

/// What a send in the app's open chat (`SendTurn.openChat`) may take from
/// the app composer's tray, and how it takes it.
extension OpenChatSend on TurnsService {
  /// Refuses a send that names the app's open chat or its tray where it
  /// may not.
  void _admitOpenChat(SendTurn request) {
    // The app composer's tray is the root's alone, and it is the message's
    // only files and context then; a follow-up takes nothing from it.
    final ownTray =
        request.fileIds.isNotEmpty ||
        request.context.isNotEmpty ||
        request.knowledge.isNotEmpty;
    if (request.shownTray != null &&
        (!request.openChat || ownTray || request.followUp)) {
      throw const RpcError(
        code: ConduitErrorCodes.invalidParams,
        debugMessage:
            'shownTray goes only with openChat, as the message\'s only files '
            'and context',
      );
    }
    if (request.followUp &&
        (!request.openChat || ownTray || request.compareModels.isNotEmpty)) {
      throw const RpcError(
        code: ConduitErrorCodes.invalidParams,
        debugMessage:
            'followUp goes only with openChat, with no files, context or '
            'models of its own',
      );
    }
    if (request.openChat) {
      if (!_followsAppChat) {
        throw const RpcError(
          code: ConduitErrorCodes.unsupported,
          debugMessage: 'this host shows no chat of its own',
        );
      }
      if (request.chatId != _appChatId()) {
        throw const RpcError(
          code: ConduitErrorCodes.conflict,
          args: <String, String>{'reason': 'closed'},
          debugMessage: 'the app has another chat open',
        );
      }
    }
  }

  /// The app's open chat, if it is [chatId].
  Conversation? _openIfNamed(String? chatId) {
    if (chatId == null || chatId != _appChatId()) return null;
    return _container.read(activeConversationProvider);
  }

  /// The model a turn in the app's open chat is asked of now; null in another
  /// chat, whose window names it.
  /// The window may name it by an id it had before.
  TurnModel? _openTurn(String chatId) {
    final chat = _container.read(activeConversationProvider);
    return _followsAppChat &&
            chat != null &&
            (conversationMatchesScopedId(chat, chatId) ||
                isActiveConversationInPlaceRemap(_container, chatId, chat.id))
        ? TurnModel.chosenNow(_container, chat)
        : null;
  }

  /// What a turn or a call in [chatId] (null: a new chat) is asked for with,
  /// and whether it is still [wanted].
  /// A message or an answer asked for again names its [turn]'s model.
  TurnAsked ask(String? chatId, {bool Function()? wanted, TurnModel? turn}) {
    final chat = _openIfNamed(chatId);
    return TurnAsked._(
      AccountScope.capture(_container),
      chat,
      chat == null ? null : chatModelOnceLeft(_container, chat),
      wanted,
      turn,
    );
  }

  /// The model a turn asked for in the app's open chat runs with
  /// ([chatTurnModel]). Once the app has left that chat it is refused, or
  /// where it [mayLeave] runs with what the chat used as it was asked for.
  Future<Model?> _appChatModel(
    TurnAsked asked,
    Conversation chat, {
    required bool mayLeave,
  }) async {
    FutureOr<Model?> model() =>
        asked._turn?.find(
          _container,
          askedAs: captureChatMutationOwner(_container, chat),
          wanted: () => asked.isWanted,
        ) ??
        chatTurnModel(_container, chat, wanted: () => asked.isWanted);
    try {
      try {
        return await model();
      } on ChatBackendNotReadyException {
        // The Hermes connection the chat's session is on may still offer it:
        // the switch to it is offered before the turn is refused.
        await prepareChatTurnBackend(
          _container,
          wanted: () => asked.isWanted,
          model: asked._turn,
        );
        return await model();
      }
    } on ChatBackendNotReadyException catch (error) {
      throw backendRefusal(error.reason, model: chat.model ?? '');
    } on ChatSendNotSent {
      asked.account.require('the chat\'s model was read');
      if (mayLeave) return _leftChatModel(asked, chat);
      throw const RpcError(
        code: ConduitErrorCodes.conflict,
        args: <String, String>{'reason': 'closed'},
        debugMessage: 'the app has another chat open',
      );
    }
  }

  Future<Model?> _leftChatModel(TurnAsked asked, Conversation chat) async {
    try {
      return await asked._modelOnceLeft?.call() ??
          await currentModel(_container, forChat: (chat.id,));
    } on ChatBackendNotReadyException catch (error) {
      throw backendRefusal(error.reason, model: chat.model ?? '');
    }
  }

  /// `composer.setTemporary`: the app composer's temporary chat switch, set
  /// as its bar's switch sets it, and only where the bar offers the switch
  /// ([chatBarActions]). Refused while the open chat's first send has read
  /// it and its chat is not made yet.
  OkResult setTemporary(ComposerTemporary request) {
    if (!_followsAppChat) {
      throw const RpcError(
        code: ConduitErrorCodes.unsupported,
        debugMessage: 'this host shows no chat of its own',
      );
    }
    final app = _container;
    final chat = app.read(activeConversationProvider);
    final model = app.read(selectedModelProvider);
    // The bar as the app's page draws it.
    final bar = chatBarActions(
      chat: chat,
      hasMessages: app.read(hasChatMessagesProvider),
      temporary: openChatIsTemporary(app.read),
      temporaryChatEnforced: app.read(temporaryChatEnforcedProvider),
      temporaryChatAllowed: mayStartTemporaryChat(app.read, model),
      hermes:
          (model != null && isHermesModel(model)) ||
          isNativeHermesConversation(chat),
      libreChat:
          (model != null && isLibreChatModel(model)) ||
          isLibreChatConversation(chat),
      reservedDirect: false,
      computerAvailable: false,
    );
    if (bar.temporaryLocked) {
      throw const RpcError(
        code: ConduitErrorCodes.conflict,
        args: <String, String>{'reason': 'temporaryLocked'},
        debugMessage: 'the open chat\'s first send has read the switch',
      );
    }
    // Save Chat, or nothing (Hermes, a stored chat, a server that keeps
    // every chat temporary): the page offers no switch.
    if (bar.temporary != ChatBarTemporaryAction.toggle) {
      throw const RpcError(
        code: ConduitErrorCodes.conflict,
        args: <String, String>{'reason': 'temporaryNotOffered'},
        debugMessage: 'the open chat offers no temporary chat switch',
      );
    }
    _container.read(temporaryChatEnabledProvider.notifier).set(request.on);
    return const OkResult(ok: true);
  }

  /// The context shown beside the files, as [_takeShownTray] found it in
  /// [tray]; null for a send without one, which names its context itself.
  Set<String>? _contextShown(SendTurn request, ComposerTraySend? tray) =>
      tray == null
      ? null
      : request.shownTray!.toSet().difference(<String>{
          for (final file in tray.files) composerTrayFileKey(file),
        });

  /// Whether [model], which a message in [chat] is handed to, takes context.
  bool _takesContext(
    ProviderContainer scope,
    Conversation? chat,
    Model? model,
  ) => chatSendTakesContext(
    chatSendRouteFactsFor(scope, chat: chat, model: model),
  );

  /// Takes the app composer's tray for a send in its open chat that names
  /// what its page showed ([SendTurn.shownTray]), as the app's own send
  /// takes it: the files that finished uploading, and the context. Refused,
  /// taking nothing, unless that is exactly what was shown: a named item
  /// gone, or one ready to send that was not named, is `trayChanged` (the
  /// page shows the tray again and the person sends what they see); a named
  /// file still uploading or failed is `trayNotReady`. One still uploading
  /// that was not named stays for the next message, as the app's send
  /// leaves it.
  ComposerTraySend _takeShownTray(ProviderContainer scope, List<String> shown) {
    final named = shown.toSet();
    final files = scope.read(attachedFilesProvider);
    final present = <String>{
      for (final file in files) composerTrayFileKey(file),
      ..._shownContextKeys(scope),
    };
    final unshownReady =
        files.any(
          (file) =>
              isSendableTrayFile(file) &&
              !named.contains(composerTrayFileKey(file)),
        ) ||
        _shownContextKeys(scope).any((key) => !named.contains(key));
    if (!present.containsAll(named) || unshownReady) {
      throw const RpcError(
        code: ConduitErrorCodes.conflict,
        args: <String, String>{'reason': 'trayChanged'},
        debugMessage: 'the app\'s composer tray is not the one shown',
      );
    }
    if (files.any(
      (file) =>
          !isSendableTrayFile(file) &&
          named.contains(composerTrayFileKey(file)),
    )) {
      throw const RpcError(
        code: ConduitErrorCodes.conflict,
        args: <String, String>{'reason': 'trayNotReady'},
        debugMessage: 'a file shown in the tray has not finished uploading',
      );
    }
    return scope.read(composerTraySendProvider)();
  }

  Iterable<String> _shownContextKeys(ProviderContainer scope) =>
      scope.read(contextAttachmentsProvider).map(composerTrayContextKey);

  /// Sends a message in the app's open chat with the composer tray's files
  /// [tray] took and the context shown beside them ([namedContext]), as the
  /// app's own send does. The core takes the context from the tray, which it
  /// may do after waits of its own: what it takes is checked then, before
  /// anything is written, and refused (`trayChanged`, or `contextNotOffered`
  /// for a model that takes none) unless it is exactly what was shown;
  /// [onRefused] runs first. [tray] is retired when the app's send retires
  /// its files (an Open WebUI message once it and its outbox operation are
  /// stored, whatever its drain then does; a Hermes or device Direct turn
  /// once it reaches its run; any other once the send returns), and the
  /// context it took leaves the tray with it; [tray] is released when the
  /// send is done.
  Future<void> _sendShownTray(
    ProviderContainer scope,
    String text,
    ComposerTraySend tray, {
    required Set<String> namedContext,
    required List<String> toolIds,
    required void Function(ChatSendPlaceholderHandle) onPlaceholder,
    void Function()? onRefused,
    String? folderId,
    ChatSendOwner? askedBy,
    EarlierMessagesYes? agreed,
    SentMessage? sent,
  }) async {
    // What the core takes from the context tray, as it takes it.
    var taken = const <ChatContextAttachment>[];
    final retire = _shownTrayRetirer(scope, tray, () => taken);

    try {
      final fileIds = <String>[for (final file in tray.files) file.fileId!];
      // The route the core takes, read as it reads it.
      final facts = chatSendRouteFactsFor(
        scope,
        chat: scope.read(activeConversationProvider),
        temporary: askedBy?.temporary,
        model: turnModelNow(scope, agreed, askedBy?.model),
      );
      final takesContext = chatSendTakesContext(facts);
      final signalsTurnStart = chatSendSignalsTurnStart(facts);
      var started = false;
      await durableSend(
        scope,
        text,
        fileIds.isEmpty ? null : fileIds,
        toolIds: toolIds.isEmpty ? null : toolIds,
        attachmentStates: tray.files,
        onAssistantPlaceholderCreated: onPlaceholder,
        pendingFolderIdOverride: folderId,
        askedBy: askedBy,
        agreed: agreed,
        sent: sent,
        // The core may wait (a Hermes switch to confirm, a Direct route to
        // load) between the check above and taking the context: what it
        // takes must be what was shown, or nothing is written.
        onContextTaken: (context) {
          if (context.isNotEmpty && !takesContext) {
            onRefused?.call();
            throw TurnsService._contextNotOffered;
          }
          final keys = context.map(composerTrayContextKey).toSet();
          if (keys.length != context.length ||
              keys.length != namedContext.length ||
              !keys.containsAll(namedContext)) {
            onRefused?.call();
            throw const RpcError(
              code: ConduitErrorCodes.conflict,
              args: <String, String>{'reason': 'trayChanged'},
              debugMessage: 'the context changed before the send took it',
            );
          }
          taken = context;
        },
        // Only on the outbox route: any other refuses a send that asks.
        onAdmissionCommitted: chatSendRoute(facts) == ChatSendRoute.outbox
            ? (_) => retire()
            : null,
        onTurnStarted: () {
          started = true;
          retire();
        },
      );
      if (started || !signalsTurnStart) retire();
    } on HermesFilesRefusedException catch (error) {
      onRefused?.call();
      throw _hermesFilesRefused(error);
    } finally {
      unawaited(tray.release());
    }
  }

  /// A message sent in the app's open chat goes through the core's send,
  /// which takes and then clears what the app's composer has attached for
  /// its own next message. Refused while it holds any, so nothing the person
  /// cannot see goes with this message or is lost.
  void _refuseWhileAppComposerHolds(ProviderContainer scope) {
    if (scope.read(attachedFilesProvider).isEmpty &&
        scope.read(contextAttachmentsProvider).isEmpty) {
      return;
    }
    throw const RpcError(
      code: ConduitErrorCodes.conflict,
      args: <String, String>{'reason': 'composerHolds'},
      debugMessage: 'the app\'s composer holds files or context',
    );
  }

  /// Retires [tray]'s files and the context the message took ([taken]) once
  /// the message holding them is stored: they leave the tray, and only they
  /// do, so context attached meanwhile stays. Its first call does it.
  void Function() _shownTrayRetirer(
    ProviderContainer scope,
    ComposerTraySend tray,
    List<ChatContextAttachment> Function() taken,
  ) {
    var retired = false;
    return () {
      if (retired) return;
      retired = true;
      unawaited(tray.retire());
      final context = scope.read(contextAttachmentsProvider.notifier);
      for (final attachment in taken()) {
        if (scope.read(contextAttachmentsProvider).contains(attachment)) {
          context.remove(attachment.id);
        }
      }
    };
  }

  /// A comparison the core refused, told with its reason and the models it
  /// is about (`models`, a JSON array of ids: an id may hold any character);
  /// a settings conflict also says where it comes from (`source`:
  /// `chatOverride`, the chat's own saved value, or `modelPicker`), which
  /// the windows word differently.
  static RpcError comparisonRefused(ComparisonAdmissionException error) =>
      RpcError(
        code: ConduitErrorCodes.invalidParams,
        args: <String, String>{
          'reason': error.reason.name,
          if (error.modelIds.isNotEmpty) 'models': jsonEncode(error.modelIds),
          if (error.conflict case final conflict?)
            'source': conflict.source.name,
        },
        debugMessage: 'the comparison was refused: ${error.reason.name}',
      );

  /// A file not taken for a message: its reason and what the sentence names,
  /// for the windows to say (`fileRefusal…` in the ARB files). `limit` is a
  /// count, or megabytes.
  static RpcError fileRefused(FileRefusal refusal) => RpcError(
    code: ConduitErrorCodes.invalidParams,
    args: <String, String>{
      'reason': 'fileRefused',
      'refusal': refusal.reason.name,
      'name': ?refusal.name,
      if (refusal.limit case final limit?) 'limit': '$limit',
    },
    debugMessage: '$refusal',
  );

  /// A turn whose picked tool server or terminal is in settings that could not
  /// be read: no answer was asked for.
  static const RpcError settingsUnread = RpcError(
    code: ConduitErrorCodes.serverError,
    args: <String, String>{'reason': 'settingsUnread'},
    debugMessage: 'the account settings could not be read',
  );

  /// The tray's files refused as read for Hermes, outside a Hermes chat.
  static RpcError _hermesFilesRefused(HermesFilesRefusedException error) =>
      RpcError(
        code: ConduitErrorCodes.conflict,
        args: <String, String>{
          'reason': 'hermesFiles',
          'refusal': error.reason.name,
        },
        debugMessage: 'files read for Hermes go only to a Hermes chat',
      );
}
