import 'package:freezed_annotation/freezed_annotation.dart';

part 'shared_links.freezed.dart';
part 'shared_links.g.dart';

/// Params for `chats.openShared`: a link as the user pasted or clicked it.
@freezed
abstract class SharedLinkRef with _$SharedLinkRef {
  const factory SharedLinkRef({required String url}) = _SharedLinkRef;

  factory SharedLinkRef.fromJson(Map<String, dynamic> json) =>
      _$SharedLinkRefFromJson(json);
}

/// What `chats.openShared` found for a link.
enum SharedLinkOutcome {
  /// The shared chat, read-only, under [SharedLinkOpened.chatId].
  opened,

  /// The link is to a chat of the account's own, or to a share that goes on
  /// in one it may write in: [SharedLinkOpened.chatId] opens as any chat.
  ownChat,

  /// The server is one another of the user's accounts is on
  /// ([SharedLinkOpened.accountId]); nothing was fetched.
  otherAccount,

  /// No account of the user's is on that server; nothing was fetched. The
  /// link opens in the browser if the user asks.
  noAccount,
}

/// Reply to `chats.openShared`.
@freezed
abstract class SharedLinkOpened with _$SharedLinkOpened {
  const factory SharedLinkOpened({
    required SharedLinkOutcome outcome,

    /// The chat to open: a `shared:` id, or the account's own chat.
    String? chatId,

    /// The account on the link's server ([SharedLinkOutcome.otherAccount]).
    String? accountId,

    /// That server's address as the user knows it (its host), for the
    /// message.
    String? server,
  }) = _SharedLinkOpened;

  factory SharedLinkOpened.fromJson(Map<String, dynamic> json) =>
      _$SharedLinkOpenedFromJson(json);
}

/// A shared chat opened from its link ([ChatDetail.sharedLink]).
@freezed
abstract class SharedLinkChatDto with _$SharedLinkChatDto {
  const factory SharedLinkChatDto({
    /// The link it was opened from.
    required String url,

    /// Clone Chat is offered: the account may import chats.
    @Default(false) bool canClone,
  }) = _SharedLinkChatDto;

  factory SharedLinkChatDto.fromJson(Map<String, dynamic> json) =>
      _$SharedLinkChatDtoFromJson(json);
}

/// A chat the account has made a link for, in `chats.shared`.
@freezed
abstract class SharedChatDto with _$SharedChatDto {
  const factory SharedChatDto({
    required String chatId,

    /// As [ChatSummary.title].
    @Default('') String title,

    /// The link to copy, as [ChatShare.url] builds it; null when the server
    /// sent no share id or its address is not one a link can be made from.
    String? url,

    /// When the link last took the chat as it was (made or updated).
    @Default(0) int updatedAtMs,
  }) = _SharedChatDto;

  factory SharedChatDto.fromJson(Map<String, dynamic> json) =>
      _$SharedChatDtoFromJson(json);
}

/// Reply to `chats.shared`.
@freezed
abstract class SharedChatList with _$SharedChatList {
  const factory SharedChatList({
    @Default(<SharedChatDto>[]) List<SharedChatDto> chats,
  }) = _SharedChatList;

  factory SharedChatList.fromJson(Map<String, dynamic> json) =>
      _$SharedChatListFromJson(json);
}
