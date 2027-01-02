import 'package:freezed_annotation/freezed_annotation.dart';

import 'chats.dart';

part 'folders.freezed.dart';
part 'folders.g.dart';

/// Params for `chats.folder`.
@freezed
abstract class FolderRef with _$FolderRef {
  const factory FolderRef({required String folderId}) = _FolderRef;

  factory FolderRef.fromJson(Map<String, dynamic> json) =>
      _$FolderRefFromJson(json);
}

/// An automation that files its chats in a folder (Open WebUI's folder
/// page), whoever made it.
@freezed
abstract class FolderAutomationDto with _$FolderAutomationDto {
  const factory FolderAutomationDto({
    required String id,
    required String name,

    /// Who made it.
    @Default('') String userName,

    /// It runs on its schedule (not paused).
    @Default(true) bool active,

    /// When it last ran, in epoch milliseconds, and how that run ended
    /// (`success`, `error`, ...).
    int? lastRunAt,
    String? lastRunStatus,

    /// When it runs next, in epoch milliseconds.
    int? nextRunAt,

    /// This account made it, so may edit it.
    @Default(false) bool canEdit,
  }) = _FolderAutomationDto;

  factory FolderAutomationDto.fromJson(Map<String, dynamic> json) =>
      _$FolderAutomationDtoFromJson(json);
}

/// Someone who owns or wrote in a folder's chats, and in how many.
@freezed
abstract class FolderParticipantDto with _$FolderParticipantDto {
  const factory FolderParticipantDto({
    required String id,
    required String name,
    @Default(0) int count,

    /// The signed-in account.
    @Default(false) bool you,
  }) = _FolderParticipantDto;

  factory FolderParticipantDto.fromJson(Map<String, dynamic> json) =>
      _$FolderParticipantDtoFromJson(json);
}

/// A tag on a folder's chats, and on how many.
@freezed
abstract class FolderTagCountDto with _$FolderTagCountDto {
  const factory FolderTagCountDto({
    required String id,
    required String name,
    @Default(0) int count,
  }) = _FolderTagCountDto;

  factory FolderTagCountDto.fromJson(Map<String, dynamic> json) =>
      _$FolderTagCountDtoFromJson(json);
}

/// Reply to `folders.overview`: what a folder's page shows beside its
/// settings. A list the server does not offer (an older server, automations
/// turned off or not allowed) is empty and its flag false.
@freezed
abstract class FolderOverview with _$FolderOverview {
  const factory FolderOverview({
    required String folderId,
    @Default(false) bool automationsAvailable,
    @Default(<FolderAutomationDto>[]) List<FolderAutomationDto> automations,
    @Default(false) bool participantsAvailable,
    @Default(<FolderParticipantDto>[]) List<FolderParticipantDto> participants,
    @Default(false) bool tagsAvailable,
    @Default(<FolderTagCountDto>[]) List<FolderTagCountDto> tags,
  }) = _FolderOverview;

  factory FolderOverview.fromJson(Map<String, dynamic> json) =>
      _$FolderOverviewFromJson(json);
}

/// One of the icons a folder may take.
@freezed
abstract class FolderIconChoice with _$FolderIconChoice {
  const factory FolderIconChoice({
    /// The shortcode alias the folder saves.
    required String alias,

    /// What it draws as.
    required String emoji,
  }) = _FolderIconChoice;

  factory FolderIconChoice.fromJson(Map<String, dynamic> json) =>
      _$FolderIconChoiceFromJson(json);
}

/// A model a folder may start its chats on.
@freezed
abstract class FolderModelChoice with _$FolderModelChoice {
  const factory FolderModelChoice({required String id, required String name}) =
      _FolderModelChoice;

  factory FolderModelChoice.fromJson(Map<String, dynamic> json) =>
      _$FolderModelChoiceFromJson(json);
}

/// One item of a folder's project knowledge.
@freezed
abstract class FolderKnowledgeItem with _$FolderKnowledgeItem {
  const factory FolderKnowledgeItem({
    /// `collection`, `file` or `note`.
    @Default('file') String type,
    required String id,
    @Default('') String name,

    /// The server says the file is gone.
    @Default(false) bool missing,
  }) = _FolderKnowledgeItem;

  factory FolderKnowledgeItem.fromJson(Map<String, dynamic> json) =>
      _$FolderKnowledgeItemFromJson(json);
}

/// Settings returned by `folders.get` and `folders.update`.
@freezed
abstract class FolderSettings with _$FolderSettings {
  const factory FolderSettings({
    required String id,
    required String name,
    String? icon,

    /// Applied by the server to every chat in the folder.
    @Default('') String systemPrompt,

    /// The models new chats in the folder start on, in slot order.
    @Default(<String>[]) List<String> modelIds,

    /// Knowledge applied to every chat in the folder.
    @Default(<FolderKnowledgeItem>[]) List<FolderKnowledgeItem> knowledge,

    /// Owned by another user and shared with this account.
    @Default(false) bool shared,
    String? ownerName,

    /// The name and icon may be changed (the account owns the folder).
    @Default(false) bool canRename,

    /// The owner or a writer can change the models and knowledge.
    @Default(false) bool canWrite,

    /// System prompts also require the account's chat permission.
    @Default(false) bool canEditSystemPrompt,

    /// Its access may be changed (Share Folder).
    @Default(false) bool canShare,

    @Default(<FolderIconChoice>[]) List<FolderIconChoice> iconChoices,

    /// Only server models can be folder defaults.
    @Default(<FolderModelChoice>[]) List<FolderModelChoice> modelChoices,
  }) = _FolderSettings;

  factory FolderSettings.fromJson(Map<String, dynamic> json) =>
      _$FolderSettingsFromJson(json);
}

/// Params for `folders.update`: what changed; a null field stays as it is.
@freezed
abstract class FolderUpdate with _$FolderUpdate {
  const factory FolderUpdate({
    required String id,
    String? name,

    /// An alias of [FolderSettings.iconChoices], or any one emoji, which is
    /// saved as Open WebUI's own picker saves it. An empty one clears the icon.
    String? icon,
    String? systemPrompt,
    List<String>? modelIds,
    List<FolderKnowledgeItem>? knowledge,
  }) = _FolderUpdate;

  factory FolderUpdate.fromJson(Map<String, dynamic> json) =>
      _$FolderUpdateFromJson(json);
}

/// Payload of `folders.changeRefused`: a change of a folder that the server
/// refused after it was answered as saved. The folder is as the server has it
/// again, and [change] is what was asked for, kept nowhere else: a window says
/// so and offers it again.
@freezed
abstract class FolderChangeRefused with _$FolderChangeRefused {
  const factory FolderChangeRefused({
    /// The folder's name.
    required String name,
    required FolderUpdate change,
  }) = _FolderChangeRefused;

  factory FolderChangeRefused.fromJson(Map<String, dynamic> json) =>
      _$FolderChangeRefusedFromJson(json);
}

/// Reply to `folders.draftModel`: what a new chat in the folder starts on.
@freezed
abstract class FolderDraftModel with _$FolderDraftModel {
  const factory FolderDraftModel({
    required String folderId,

    /// Available slots in order; the first is the chat's. Empty while no model of the
    /// account is known: the chat then has none, whatever is selected elsewhere.
    @Default(<String>[]) List<String> modelIds,

    /// The folder has no model of its own: [modelIds] is the account's, which changes
    /// with the Default Model and the selection. Ask again on `models.changed`.
    @Default(false) bool fromAccount,

    /// The folder saved models, but the server offers none of them.
    @Default(false) bool missing,

    /// Start a stored draft with both slots, even with Advanced off.
    @Default(false) bool compare,

    /// Warn that some saved slots could not be used, even if two remain.
    @Default(false) bool comparisonFallback,
  }) = _FolderDraftModel;

  factory FolderDraftModel.fromJson(Map<String, dynamic> json) =>
      _$FolderDraftModelFromJson(json);
}

/// Reply to `chats.folder`: every conversation in a folder, newest first.
///
/// All of them, rather than the part of the sidebar's list that happens to
/// be loaded: a folder page that stops at the sidebar's page size would
/// look complete and not be. The account's own chats come from the local
/// database; other users' chats in a folder shared with the account, or
/// written into one of its own by a user with a write grant, come from the
/// server, as a phone lists them, and are [ChatSummary.readOnly].
@freezed
abstract class FolderContents with _$FolderContents {
  const factory FolderContents({
    required FolderSummary folder,
    @Default(<ChatSummary>[]) List<ChatSummary> chats,
  }) = _FolderContents;

  factory FolderContents.fromJson(Map<String, dynamic> json) =>
      _$FolderContentsFromJson(json);
}

/// Params for `folders.create`.
@freezed
abstract class CreateFolder with _$CreateFolder {
  const factory CreateFolder({
    required String name,

    /// The folder it goes in, or null for the top level. Another user's
    /// folder takes one only with a write grant
    /// ([FolderSummary.canWrite]).
    String? parentId,
  }) = _CreateFolder;

  factory CreateFolder.fromJson(Map<String, dynamic> json) =>
      _$CreateFolderFromJson(json);
}

/// Reply to `folders.create`: the folder as the server made it, and the
/// list afterwards (which holds it).
@freezed
abstract class FolderCreated with _$FolderCreated {
  const factory FolderCreated({
    required FolderSummary folder,
    required ChatList list,
  }) = _FolderCreated;

  factory FolderCreated.fromJson(Map<String, dynamic> json) =>
      _$FolderCreatedFromJson(json);
}

/// Params for `folders.rename`.
@freezed
abstract class RenameFolder with _$RenameFolder {
  const factory RenameFolder({required String id, required String name}) =
      _RenameFolder;

  factory RenameFolder.fromJson(Map<String, dynamic> json) =>
      _$RenameFolderFromJson(json);
}

/// Params for `folders.move`.
@freezed
abstract class MoveFolder with _$MoveFolder {
  const factory MoveFolder({
    required String id,

    /// Another of the account's own folders, or null for the top level.
    String? parentId,
  }) = _MoveFolder;

  factory MoveFolder.fromJson(Map<String, dynamic> json) =>
      _$MoveFolderFromJson(json);
}

/// Params for `folders.setExpanded`.
@freezed
abstract class SetFolderExpanded with _$SetFolderExpanded {
  const factory SetFolderExpanded({
    required String id,
    required bool expanded,
  }) = _SetFolderExpanded;

  factory SetFolderExpanded.fromJson(Map<String, dynamic> json) =>
      _$SetFolderExpandedFromJson(json);
}
