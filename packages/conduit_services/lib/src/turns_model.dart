part of 'turns_service.dart';

/// Which model a turn runs with, and whether its backend can take it.
extension _TurnModels on TurnsService {
  /// The model a turn runs with.
  ///
  /// The request wins when it names one, as the composer's picker does.
  /// Otherwise the account's selection or default ([currentModel]).
  ///
  /// [asked]: with what the turn was asked for. A turn in the app's open chat
  /// that names no model runs on that chat's own, and goes on in it, where it
  /// [mayLeave], once the app has left it.
  ///
  /// [startsChat]: a new chat is not begun on a model that is no longer offered.
  Future<Model> _resolveModel(
    String? requested, {
    TurnAsked? asked,
    bool mayLeave = false,
    bool startsChat = false,
  }) async {
    final account = AccountScope.capture(_container);
    final left = beginDefaultModelWait();
    List<Model> models;
    try {
      // Awaited, not read: a turn sent before anything loaded the list
      // would otherwise find none.
      models = await readSettled(_container, modelsProvider.future);
    } on Object catch (error) {
      DebugLogger.error(
        'models-unavailable',
        scope: 'daemon/turns',
        error: error,
      );
      models = const <Model>[];
    }
    final id = requested?.trim();
    if (id != null && id.isNotEmpty) {
      final known = models.where((m) => m.id == id).firstOrNull;
      if (known != null) return known;
      // A direct model is the core's own object, bound in its registry; only
      // discovery hands it out, and a connection saved a moment ago may
      // still be being discovered.
      if (DirectModelId.decode(id) != null) {
        final discovered = await _discoveredDirectModel(id);
        if (discovered != null) return discovered;
      }
      // A coding agent is listed by its terminal, never with the models:
      // the one selected carries its controls; any other goes by its id,
      // which names its terminal.
      if (isTerminalAgentModelId(id)) {
        final selected = _container.read(selectedModelProvider);
        if (selected?.id == id) return selected!;
        return Model(id: id, name: terminalAgentDisplayName(id) ?? id);
      }
      final gone = backendRefusal(
        ChatBackendNotReady.modelUnavailable,
        model: id,
      );
      if (DirectModelId.decode(id) != null) throw gone;
      // One the server hides from the picker but still offers (a chat saved
      // on it), with its capabilities, by the core's one rule. A Hermes
      // gateway's is waited for while its list is read.
      final hermes = id.startsWith('hermes:');
      try {
        final usable = await modelForId(
          _container.read,
          id,
          isCurrent: () => account.isCurrent,
        );
        if (usable != null) return usable;
      } on Object {
        if (hermes) {
          throw backendRefusal(ChatBackendNotReady.modelsUnread, model: id);
        }
        // Nobody can say now: taken by its id.
        return Model(id: id, name: id);
      }
      account.require('the model was looked for');
      // A bare id shaped like a Hermes model is not that model. Signed out, no
      // server says what it offers: that is told then, not that a model is gone.
      if (hermes || startsChat && _container.read(apiServiceProvider) != null) {
        throw gone;
      }
      return Model(id: id, name: id);
    }
    final appChat = asked?._chat;
    final current = asked != null && appChat != null
        ? await _appChatModel(asked, appChat, mayLeave: mayLeave)
        : asked?._turn?.now(_container) ??
              await currentModel(_container, forChat: (null,));
    if (current != null) return current;
    // A Hermes session's chat goes on with its gateway's model.
    final unpicked = appChat != null && isNativeHermesConversation(appChat)
        ? hermesChatModelNow(_container.read)
        : await fallbackModel(_container, models);
    if (unpicked != null) return unpicked;
    if (await readOpenWebUiModelsAnew(_container.read, limit: left())) {
      account.require('the models are read again');
      return _resolveModel(
        requested,
        asked: asked,
        mayLeave: mayLeave,
        startsChat: startsChat,
      );
    }
    throw noModelRefusal(_container, 'this server offers no models');
  }

  /// Refuses a turn its backend cannot take, saying why, before the core
  /// starts one ([chatBackendNotReady]): signed out of Open WebUI or
  /// LibreChat, Hermes not set up or waiting for its sign-in. A chat
  /// [chatId] kept on this device may have a reason of its own, which signing
  /// in would not help: it is asked only then, as it is read for it.
  Future<void> _requireBackendFor(Model model, String? chatId) async {
    if (isHermesModel(model)) {
      final config = _container.read(hermesConfigProvider.notifier);
      // Before anything reads the connection: on a cold start the saved
      // tokens are still loading, and loading them rebuilds the service.
      await config.waitForSecretsHydration();
      if (_container.read(hermesConfigProvider).mode ==
          HermesBackendMode.responsesApi) {
        // The long-term memory key, made before the first turn as mobile
        // does; made later it would rebuild the service underneath.
        await config.ensureSessionKey();
      }
    }
    if (chatBackendNotReady(_container, model) case final reason?) {
      final chat = chatId != null && chatId.startsWith('direct-local:')
          ? await readChat(chatId)
          : null;
      throw backendRefusal(
        chatBackendNotReady(_container, model, conversation: chat) ?? reason,
        model: model.id,
      );
    }
  }

  Future<Model?> _discoveredDirectModel(String id) async {
    final deadline = DateTime.now().add(const Duration(seconds: 5));
    while (true) {
      try {
        final state = await readSettled(
          _container,
          directModelDiscoveryProvider.future,
        );
        final model = state.models.where((m) => m.id == id).firstOrNull;
        if (model != null) return model;
      } on Object catch (error) {
        DebugLogger.error(
          'direct-discovery-failed',
          scope: 'daemon/turns',
          error: error,
        );
      }
      if (DateTime.now().isAfter(deadline)) return null;
      await Future<void>.delayed(const Duration(milliseconds: 200));
    }
  }
}
