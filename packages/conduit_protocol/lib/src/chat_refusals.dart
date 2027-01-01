import 'package:freezed_annotation/freezed_annotation.dart';

part 'chat_refusals.freezed.dart';
part 'chat_refusals.g.dart';

/// What a server refused of a chat.
enum ChatRefusalKind {
  /// A change of it, which stays on this device alone until the chat is
  /// changed again.
  changed,

  /// Its move: it is in the folder it was in.
  moved,

  /// Its delete: it is back.
  deleted,

  /// Any change: the server no longer has it.
  gone,
}

/// Payload of `chats.changeRefused`: sent once for each refusal, and a window
/// says so. It changes no list: `chats.changed` does.
@freezed
abstract class ChatChangeRefused with _$ChatChangeRefused {
  const factory ChatChangeRefused({
    required ChatRefusalKind refusal,

    /// The chat's title. Empty when it has none.
    required String title,

    /// The chat, where its own settings weren't taken. Null where they were, as
    /// its pin, archive, folder or name was refused alone, or its delete.
    String? settingsOf,
  }) = _ChatChangeRefused;

  factory ChatChangeRefused.fromJson(Map<String, dynamic> json) =>
      _$ChatChangeRefusedFromJson(json);
}
