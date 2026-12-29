import 'package:freezed_annotation/freezed_annotation.dart';

part 'artifacts.freezed.dart';
part 'artifacts.g.dart';

/// An artifact the account's Open WebUI server keeps, as `artifacts.list`
/// names it. `embeds.artifact` opens it, by [id] and [title].
@freezed
abstract class SavedArtifactDto with _$SavedArtifactDto {
  const factory SavedArtifactDto({
    required String id,

    /// Somebody's words, on one line and not too long: plain text, never
    /// markup. Can be empty.
    @Default('') String title,

    /// Its page or its title was last changed, in milliseconds since the
    /// epoch.
    int? updatedAtMs,

    /// The account's own, which `artifacts.delete` takes.
    @Default(false) bool mine,

    /// Whose it is, as [title], when it is not the account's own.
    String? ownerName,
  }) = _SavedArtifactDto;

  factory SavedArtifactDto.fromJson(Map<String, dynamic> json) =>
      _$SavedArtifactDtoFromJson(json);
}

/// Params for `artifacts.list`. Another search or [shown] starts from the
/// first page; what is null stays as it was. Nothing set answers with the list
/// as it stands.
@freezed
abstract class ArtifactListQuery with _$ArtifactListQuery {
  const factory ArtifactListQuery({
    /// Words the title has, in any order.
    String? query,

    /// `all`, `mine` or `shared` (somebody else's).
    String? shown,

    /// Read again what was read so far.
    @Default(false) bool refresh,

    /// Read the next page.
    @Default(false) bool more,
  }) = _ArtifactListQuery;

  factory ArtifactListQuery.fromJson(Map<String, dynamic> json) =>
      _$ArtifactListQueryFromJson(json);
}

/// Reply to `artifacts.list` and `artifacts.delete`: every page read so far,
/// each artifact once, last changed first.
@freezed
abstract class ArtifactList with _$ArtifactList {
  const factory ArtifactList({
    @Default('') String query,

    /// `all`, `mine` or `shared`.
    @Default('all') String shown,
    @Default(<SavedArtifactDto>[]) List<SavedArtifactDto> items,

    /// How many there are, on pages not read too.
    @Default(0) int total,
    @Default(false) bool hasMore,

    /// Why the server's list could not be read, or not further: `offline`,
    /// `signedOut`, `notAllowed` (switched off, no right, or a server without
    /// artifacts) or `failed`. [items] then hold what was read before.
    String? failure,
  }) = _ArtifactList;

  factory ArtifactList.fromJson(Map<String, dynamic> json) =>
      _$ArtifactListFromJson(json);
}

/// Params for `artifacts.delete`. It goes for everybody it is shared with, so
/// ask first. Refused with `args.reason`: `notOwner` for somebody else's,
/// which the server isn't asked to delete, else as [ArtifactList.failure].
@freezed
abstract class ArtifactRef with _$ArtifactRef {
  const factory ArtifactRef({required String id}) = _ArtifactRef;

  factory ArtifactRef.fromJson(Map<String, dynamic> json) =>
      _$ArtifactRefFromJson(json);
}
