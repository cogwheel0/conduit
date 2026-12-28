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

  /// Any change: the server no longer has it.
  gone,

  /// The folder it was put into: a chat the server has is where it was, a new
  /// one outside any folder.
  folder,
}

/// Payload of `chats.changeRefused`: sent once for each refusal, and a window
/// says so. It changes no list: `chats.changed` does.
@freezed
abstract class ChatChangeRefused with _$ChatChangeRefused {
  const factory ChatChangeRefused({
    required ChatRefusalKind refusal,

    /// The chat's title, empty when it has none. For `folder` the folder's
    /// name.
    required String title,
  }) = _ChatChangeRefused;

  factory ChatChangeRefused.fromJson(Map<String, dynamic> json) =>
      _$ChatChangeRefusedFromJson(json);
}
