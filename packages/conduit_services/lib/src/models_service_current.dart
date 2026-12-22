part of 'models_service.dart';

/// The model a turn that names none runs with: the account's selection, or
/// else its default.
///
/// The default is the one the server's user settings name, or the one last
/// used on this device. Resolving it also selects it, as the mobile chat
/// screen does when it opens. Nothing in the daemon resolved it before, so a
/// fresh sign-in reported no selection, and the first turn ran on whichever
/// model the server happened to list first.
///
/// For a [newChat] the selection does not count while it is what the app's
/// open chat uses.
Future<core.Model?> currentModel(
  ProviderContainer container, {
  bool newChat = false,
}) async {
  core.Model? selection() =>
      newChat &&
          container.read(activeConversationProvider) != null &&
          chatOwnsSelection(container.read)
      ? null
      : container.read(selectedModelProvider);
  if (selection() case final selected?) return selected;
  core.Model? resolved;
  try {
    resolved = await readSettled(
      container,
      defaultModelProvider.future,
    ).timeout(_defaultModelWait);
  } on Object catch (error) {
    DebugLogger.warning(
      'default-model-unresolved',
      scope: 'daemon/models',
      data: <String, Object?>{'error': '$error'},
    );
    return null;
  }
  return selection() ?? resolved;
}

bool _sameInputs(_ModelInputs a, _ModelInputs b) =>
    identical(a.pick, b.pick) &&
    identical(a.selected, b.selected) &&
    identical(a.listed, b.listed) &&
    identical(a.chat, b.chat) &&
    a.defaultId == b.defaultId &&
    a.terminal == b.terminal &&
    identical(a.terminals, b.terminals);
