import 'package:freezed_annotation/freezed_annotation.dart';

part 'chat_sharing.freezed.dart';
part 'chat_sharing.g.dart';

/// Who may open a chat's link, beyond the people and groups given access:
/// nobody else, every user on the server, or anyone with the link (the
/// core's `ResourceAudience`).
enum ShareAudience { private, public, open }

/// Why a chat has no link to share here (the core's
/// `ShareLinkUnavailable`).
enum ChatShareUnavailable {
  /// A Direct or Apple chat kept on this device: no server holds it.
  onDevice,

  /// A temporary chat: never stored, so no server holds it either.
  temporary,

  /// A Hermes session's chat: Hermes makes no links.
  hermes,

  /// Another user's chat, reached through a shared folder: its server
  /// refuses every change to it.
  readOnly,

  /// A chat its Open WebUI server does not have yet: it can be shared once
  /// the server has made it.
  unsent,
}

/// Params for `chats.share`.
@freezed
abstract class ShareChat with _$ShareChat {
  const factory ShareChat({
    required String id,

    /// Makes the link, or updates it to the chat as it is now. False only
    /// reads what the chat has (and sets [audience], when given).
    @Default(true) bool publish,

    /// Who may open it, chosen on purpose; null leaves it as it is.
    ShareAudience? audience,

    /// For a publish after a read that was not [ChatShare.confirmed]: the
    /// share id that read gave, empty for none. The server is asked first,
    /// and a link other than this one is handed out as it is rather than
    /// updated, which would show its recipients newer messages unasked; the
    /// publish is refused while the server still cannot say. Null after a
    /// confirmed read.
    String? unconfirmedShareId,
  }) = _ShareChat;

  factory ShareChat.fromJson(Map<String, dynamic> json) =>
      _$ShareChatFromJson(json);
}

/// Reply to `chats.share` and `chats.unshare`.
@freezed
abstract class ChatShare with _$ChatShare {
  const factory ChatShare({
    required String chatId,

    /// The share id, or null once unshared.
    String? shareId,

    /// The link to copy, built by the core from the account's server (Open
    /// WebUI serves it at `/s/{shareId}`); null without a link.
    String? url,

    /// Who may open it, when the server said.
    ShareAudience? audience,

    /// Why the chat has no link to share here; null when it can have one.
    /// Every other field is then empty, and no server was asked.
    ChatShareUnavailable? unavailable,

    /// The chat's server said just now whether the chat has a link (Open
    /// WebUI's chat, LibreChat's link for the chat). False when it could
    /// not answer in time (`chats.share` waits five seconds): [shareId] is
    /// then what this device holds, and a publish sends it back as
    /// [ShareChat.unconfirmedShareId].
    @Default(false) bool confirmed,

    /// This account may make a link, or update the one there is: an Open
    /// WebUI chat of its own where the account is an admin or has
    /// `chat.share`, or a LibreChat chat where the role may make public
    /// links. A permission that cannot be read reads as no. A link there is
    /// still shows, to copy as it is, and can be deleted either way.
    @Default(false) bool canPublish,

    /// Who may open the link can be chosen ([audience]): an Open WebUI
    /// chat's. A LibreChat link opens for whoever has it.
    @Default(false) bool audienceOffered,
  }) = _ChatShare;

  factory ChatShare.fromJson(Map<String, dynamic> json) =>
      _$ChatShareFromJson(json);
}
