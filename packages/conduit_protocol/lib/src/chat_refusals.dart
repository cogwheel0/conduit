import 'package:freezed_annotation/freezed_annotation.dart';

part 'chat_refusals.freezed.dart';
part 'chat_refusals.g.dart';

/// What became of a chat whose change its server refused.
enum ChatRefusalKind {
  /// Its title, pin, archive or settings are the server's again.
  changed,

  /// It is in the folder it was in.
  moved,

  /// It was not deleted, and is back.
  deleted,

  /// The server no longer has it, and it is gone here too.
  gone,

  /// The server no longer has it. It stays here for a message never sent.
  goneKept,
}

/// Payload of `chats.changeRefused`: sent once for each refusal, and a window
/// says so. The lists show the chat as it is now by themselves
/// (`chats.changed`).
@freezed
abstract class ChatChangeRefused with _$ChatChangeRefused {
  const factory ChatChangeRefused({
    required ChatRefusalKind refusal,

    /// The chat's title as it is now, or was last. Empty when it has none.
    required String title,
  }) = _ChatChangeRefused;

  factory ChatChangeRefused.fromJson(Map<String, dynamic> json) =>
      _$ChatChangeRefusedFromJson(json);
}
