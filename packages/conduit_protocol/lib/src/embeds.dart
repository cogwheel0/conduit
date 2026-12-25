import 'package:freezed_annotation/freezed_annotation.dart';

import 'blocks.dart';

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
