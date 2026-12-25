import 'package:freezed_annotation/freezed_annotation.dart';

import 'blocks.dart';
import 'redacted.dart';

part 'embeds.freezed.dart';
part 'embeds.g.dart';

/// Params for `embeds.document`: an HTML or web page embed, as a block or a
/// tool call carried it.
@freezed
abstract class EmbedDocumentQuery with _$EmbedDocumentQuery {
  const factory EmbedDocumentQuery({required EmbedDto embed}) =
      _EmbedDocumentQuery;

  factory EmbedDocumentQuery.fromJson(Map<String, dynamic> json) =>
      _$EmbedDocumentQueryFromJson(json);
}

/// Reply to `embeds.document`: the page an embed is shown as, made by the
/// core's one rule under the host's network setting. The embed runs in a
/// sandboxed frame inside it (scripts and forms, no same-origin access, no
/// top-level navigation), filling the view it is loaded into.
@freezed
abstract class EmbedDocument with _$EmbedDocument {
  const factory EmbedDocument({
    /// The page, to load as a string.
    required String html,

    /// The address to load [html] at.
    required String baseUrl,

    /// Runs in every frame before the page's own scripts
    /// (`TailscaleWebViewProxyDto.pageScript`); empty when there is none.
    @Default('') String pageScript,
  }) = _EmbedDocument;

  factory EmbedDocument.fromJson(Map<String, dynamic> json) =>
      _$EmbedDocumentFromJson(json);
}

/// Params for `embeds.artifact`: an artifact as an answer's block named it.
@freezed
abstract class ArtifactDocumentQuery with _$ArtifactDocumentQuery {
  const factory ArtifactDocumentQuery({
    required MadeArtifactDto artifact,

    /// `light` or `dark`.
    @Default('light') String theme,

    /// A BCP 47 tag, such as `en` or `pt-BR`.
    @Default('en') String locale,
  }) = _ArtifactDocumentQuery;

  factory ArtifactDocumentQuery.fromJson(Map<String, dynamic> json) =>
      _$ArtifactDocumentQueryFromJson(json);
}

/// Reply to `embeds.artifact`: the artifact's page, opened for this account
/// now, and asked for anew at each tap. Shown, and never stored, logged or
/// shared. Refused with `args.reason`: `offline`, `signedOut`, `notAllowed`,
/// `gone`, `tooLarge` or `failed`.
///
/// It holds the address it was opened at and what the page saved: no description
/// of it prints them.
@freezed
@redactedOutsideDart
abstract class ArtifactDocument with _$ArtifactDocument {
  const ArtifactDocument._();

  const factory ArtifactDocument({
    /// The page, to load as a string.
    required String html,

    /// The address to load [html] at.
    required String baseUrl,

    /// What the web view may reach, and nothing else, unless [anySite].
    @Default(<String>[]) List<String> hosts,

    /// The page may load from any site, as in Open WebUI's web client: hold the
    /// web view to no hosts, and leave out the scripts that keep a page from
    /// the network. Links and windows still go to the user first.
    @Default(false) bool anySite,

    /// The page asks for files that are not its own, on other sites or elsewhere
    /// on the server, which it does not get: say that parts of it may be missing.
    /// Never with [anySite].
    @Default(false) bool loadsOtherSites,

    /// The artifact in Open WebUI's web client, which asks for a sign-in: what
    /// Open in Browser and sharing use.
    required String webAddress,
  }) = _ArtifactDocument;

  factory ArtifactDocument.fromJson(Map<String, dynamic> json) =>
      _$ArtifactDocumentFromJson(json);

  @override
  String toString() => 'ArtifactDocument(<redacted>)';
}
