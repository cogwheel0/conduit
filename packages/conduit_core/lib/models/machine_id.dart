/// The terminal that a folder's or a chat's [data] names, stored as `machine_id`
/// (Open WebUI 0.13.5) or by its former name `terminal_id`. A present `machine_id`
/// wins even when empty, as the server reads it.
String? machineIdIn(Map<dynamic, dynamic>? data) {
  if (data == null) return null;
  final value = data.containsKey('machine_id')
      ? data['machine_id']
      : data['terminal_id'];
  return value is String && value.trim().isNotEmpty ? value.trim() : null;
}

/// What a server keeps with a saved [chat] of its terminal (Open WebUI 0.13.4 and
/// later): its id, or '' where it was left on none. Null where it keeps nothing.
String? chatMachineIn(Object? chat) =>
    chat is Map &&
        (chat.containsKey('machine_id') || chat.containsKey('terminal_id'))
    ? machineIdIn(chat) ?? ''
    : null;

/// Under which a chat's metadata has [chatMachineIn].
const String kChatMachineMetadataKey = 'openwebui_machine';
