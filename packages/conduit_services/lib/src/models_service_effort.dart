part of 'models_service.dart';

/// The reasoning effort picked for a chat or a new one.
extension _ModelsServiceEffort on ModelsService {
  Future<ModelOptionsDto> _pickEffort(SetReasoningEffort request) async {
    // Picked for the account in use now: the pick's key is that account's,
    // so nothing is written once another one, or another server, is.
    final account = AccountScope.capture(_container);
    void sameAccount() => account.require('the reasoning pick is made');
    final made = _container
        .read(localReasoningEffortsProvider.notifier)
        .picked();

    final model = await _model(request.modelId);
    sameAccount();
    if (model == null) {
      throw RpcError(
        code: ConduitErrorCodes.notFound,
        args: <String, String>{'id': request.modelId},
        debugMessage: 'this server does not offer ${request.modelId}',
      );
    }
    final String effort;
    try {
      effort = normalizeReasoningEffort(request.effort);
    } on FormatException catch (error) {
      throw RpcError(
        code: ConduitErrorCodes.invalidParams,
        args: <String, String>{'reason': 'format'},
        debugMessage: error.message,
      );
    }
    final chatId = request.chatId;
    // The named chat is read before anything changes: one that cannot be
    // read is refused, never taken for a new chat's draft.
    final conversation = chatId == null
        ? null
        : await _conversation(chatId, account);
    if (chatId != null && conversation == null) {
      throw RpcError(
        code: ConduitErrorCodes.notFound,
        args: <String, String>{'id': chatId},
        debugMessage: 'no chat $chatId to save the pick on',
      );
    }
    sameAccount();
    Map<String, dynamic>? draft;
    String? sent;
    try {
      if (chatId == null) {
        await setReasoningEffortForModel(
          _container.read,
          model,
          effort,
          pick: made,
        );
        if (_savedOnChat(model)) {
          draft = <String, dynamic>{...openWebUiChatParamsFrom(request.draft)}
            ..remove(kChatParamReasoningEffort);
          // A first message with settings the account may not change is refused.
          if ((await chatSettingsAccess(_container)).canEditParameters) {
            draft[kChatParamReasoningEffort] =
                effort == kAutomaticReasoningEffort ? null : effort;
          }
        }
      } else {
        // A temporary chat is held open for this; any other is stored.
        final kept = await _temporary?.read(chatId) != null;
        sameAccount();
        final ref = kept ? _scopeOf?.call(chatId) ?? _container : _container;
        final to = captureOpenWebUiReasoningPickTargetFor(ref, conversation);
        acceptedReasoningEffort(_container.read, model, effort);
        await persistOpenWebUiReasoningPick(ref, model, effort, target: to);
        // Deleted meanwhile, it leaves the model's pick alone.
        if (kept) await _temporary!.read(chatId);
        sameAccount();
        final read = _container.read;
        await setReasoningEffortForModel(read, model, effort, pick: made);
        sent = await reasoningEffortSentTo(ref, model, to);
      }
    } on OpenWebUiChatSettingsException catch (error) {
      throw chatSettingsFailure(error.reason);
    } on FormatException catch (error) {
      throw RpcError(
        code: ConduitErrorCodes.invalidParams,
        args: <String, String>{'reason': 'unsupported'},
        debugMessage: error.message,
      );
    }
    final options = await _options(model);
    sameAccount();
    // The model's own pick may be a later one's by now, made in another chat.
    final pick = options.reasoning.current;
    if (draft != null) {
      sent = reasoningEffortSent(model, chatParams: draft, pick: pick);
    }
    return options
        .copyWith(draft: draft)
        .copyWith
        .reasoning(current: sent ?? pick);
  }
}
