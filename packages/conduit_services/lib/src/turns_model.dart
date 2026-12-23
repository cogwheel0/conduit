part of 'turns_service.dart';

/// Which model a turn runs with.
extension _TurnModels on TurnsService {
  /// The model a turn runs with.
  ///
  /// The request wins when it names one, as the composer's picker does.
  /// Otherwise the account's selection or default ([currentModel]), and
  /// failing that the core's [modelForUnpickedSend], as on mobile.
  ///
  /// [appChat]: the app's open chat, when the turn runs in it. A turn there
  /// that names no model runs on that chat's own.
  Future<Model> _resolveModel(
    String? requested, {
    Conversation? appChat,
    bool mayLeave = false,
  }) async {
    final account = AccountScope.capture(_container);
    // What the open chat uses as the turn is asked for, should the app leave
    // it: the pick made in it goes with it.
    final saved = appChat?.model?.trim() ?? '';
    final own = !mayLeave || appChat == null
        ? null
        : _container
                  .read(isManualModelSelectionProvider.notifier)
                  .pickIn(appChat)
                  ?.id ??
              (saved.isNotEmpty
                  ? saved
                  : _container.read(selectedModelProvider)?.id);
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
      // A bare id shaped like a direct or Hermes model is not that model.
      if (DirectModelId.decode(id) != null || id.startsWith('hermes:')) {
        throw RpcError(
          code: ConduitErrorCodes.notFound,
          args: <String, String>{'model': id},
          debugMessage: 'that model is not available',
        );
      }
      // One the server hides from the picker but still offers (a chat saved
      // on it), with its capabilities, by the core's one rule.
      try {
        final usable = await modelForId(
          _container.read,
          id,
          isCurrent: () => account.isCurrent,
        );
        if (usable != null) return usable;
      } on Object {
        // Not found past the list: taken by its id, as before.
      }
      return Model(id: id, name: id);
    }
    final Model? current;
    try {
      current = appChat != null
          ? await _appChatModel(appChat)
          : await currentModel(_container, forChat: (null,));
    } on RpcError catch (error) {
      if (!mayLeave || error.args['reason'] != 'closed') rethrow;
      final left =
          own ??
          (await currentModel(_container, forChat: (appChat?.id,)))?.id;
      if (left == null) rethrow;
      return _resolveModel(left);
    }
    if (current != null) return current;
    Model? unpicked;
    try {
      unpicked = await modelForUnpickedSend(_container.read);
    } on Object {
      // The list failed (logged above): none to take.
    }
    if (unpicked != null) return unpicked;
    throw const RpcError(
      code: ConduitErrorCodes.unsupported,
      debugMessage: 'this server offers no models',
    );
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
