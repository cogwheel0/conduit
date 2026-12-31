part of 'chat_providers.dart';

/// Whether an answer that this device runs is in a chat that belongs to the account
/// in charge, open or not: it ends with the account's session, whoever writes it.
///
/// An Open WebUI answer in a chat that was left is no run of this device's: its server
/// writes that to its end.
final accountChatRunsProvider = Provider<bool Function()>((ref) {
  final libreChat = ref.read(_libreChatLiveRunsProvider);
  final directly =
      '$_directStoredRunOwnerPrefix${ChatStorageKind.openWebUi.name}/';
  return () =>
      libreChat._runs.any((run) => !run.isDone && !run._stopRequested) ||
      ref
          .read(directRunRegistryProvider)
          .liveOwners
          .any((owner) => owner.startsWith(directly)) ||
      ref.read(hermesRunRegistryProvider).runsInAccountChat;
});
