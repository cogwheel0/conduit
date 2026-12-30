import 'package:freezed_annotation/freezed_annotation.dart';

import 'blocks.dart';
import 'redacted.dart';

part 'embeds.freezed.dart';
part 'embeds.g.dart';

/// Params for `embeds.document`: an HTML or web page embed, as a block or a
/// tool call carried it.
@freezed
abstract class EmbedDocumentQuery with _$EmbedDocumentQuery {
  const factory EmbedDocumentQuery({
    required EmbedDto embed,

    /// Whether the page tells its content's height, for a window that shows it
    /// at that height: it posts `{"type":"height","height":N}`, in points, to
    /// the web view's message handler `conduitHost`, from its main frame.
    @Default(false) bool reportsHeight,

    /// Whether an HTML page is under the rule of the account's server
    /// (`Capabilities.embedRule`), and waits while that isn't known. False only
    /// for one in a chat that isn't that server's: a Direct connection's, an
    /// Apple model's, Hermes's or LibreChat's.
    @Default(true) bool underServerRule,

    /// Whether an HTML page may ask to send a message, for a window that puts
    /// it to the person by the core's rule (`page_messages.json`): it posts
    /// `{"type":"sendMessage","text":"…"}` to `conduitHost`, from its main
    /// frame. Never for a web page's address.
    @Default(false) bool asksToSend,
  }) = _EmbedDocumentQuery;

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

    /// Run this too in every frame, before the page's own scripts: what keeps a
    /// page that may load nothing from loading, and what tells the height when
    /// it was asked for. Empty when there is neither.
    @Default('') String frameScripts,

    /// WebKit content rules (a rule list's JSON) that let the page load
    /// nothing: set them before it loads, and load none where they can't be
    /// set. Null for a page that may load.
    String? contentRules,
  }) = _EmbedDocument;

  factory EmbedDocument.fromJson(Map<String, dynamic> json) =>
      _$EmbedDocumentFromJson(json);
}

/// Params for `embeds.htmlFile`: a file's [text], with the name and type its
/// holder gives it. The text is untrusted.
@freezed
@redactedOutsideDart
abstract class HtmlFileQuery with _$HtmlFileQuery {
  const HtmlFileQuery._();

  const factory HtmlFileQuery({
    required String name,
    @Default('') String contentType,
    required String text,

    /// Whether the page itself is wanted. A UI that draws its own asks only what
    /// there is to say of it, [HtmlFileDocument.tooLong] and
    /// [HtmlFileDocument.missesParts]: a long one, escaped, can be more than a
    /// socket takes in one message.
    @Default(true) bool withPage,
  }) = _HtmlFileQuery;

  factory HtmlFileQuery.fromJson(Map<String, dynamic> json) =>
      _$HtmlFileQueryFromJson(json);

  @override
  String toString() => 'HtmlFileQuery(<redacted>)';
}

/// Reply to `embeds.htmlFile`: the file as a page that loads nothing. Without
/// [html] there is its source alone.
@freezed
@redactedOutsideDart
abstract class HtmlFileDocument with _$HtmlFileDocument {
  const HtmlFileDocument._();

  const factory HtmlFileDocument({
    /// The page, to load as a string. Null for a file that is no HTML, or one
    /// that is [tooLong], or when it wasn't wanted.
    String? html,

    /// The address to load [html] at.
    @Default('') String baseUrl,

    /// Run this in every frame, before the page's own scripts.
    @Default('') String frameScripts,

    /// WebKit content rules (a rule list's JSON) that hold the page to no host:
    /// set them before the page loads, and load none where they can't be set.
    @Default('') String contentRules,

    /// An HTML file too long to be drawn: say so above its source.
    @Default(false) bool tooLong,

    /// It would load something it doesn't hold itself: say that parts of it may
    /// be missing.
    @Default(false) bool missesParts,
  }) = _HtmlFileDocument;

  factory HtmlFileDocument.fromJson(Map<String, dynamic> json) =>
      _$HtmlFileDocumentFromJson(json);

  @override
  String toString() => 'HtmlFileDocument(<redacted>)';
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

    /// Whether the window passes the page's messages on
    /// (`embeds.artifactMessage`), so that it can save. Without it the page
    /// says that changes aren't saved.
    @Default(false) bool saves,
  }) = _ArtifactDocumentQuery;

  factory ArtifactDocumentQuery.fromJson(Map<String, dynamic> json) =>
      _$ArtifactDocumentQueryFromJson(json);
}

/// Reply to `embeds.artifact`: the artifact's page, opened for this account
/// now, and asked for anew at each tap. Shown, and never stored, logged or
/// shared. Refused with `args.reason`: `offline`, `signedOut`, `notAllowed`,
/// `gone`, `tooLarge` or `failed`, and with `args.webAddress` ([webAddress])
/// where it is known.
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
    /// web view to no hosts. Links and windows still go to the user first.
    @Default(false) bool anySite,

    /// Run this in every frame, before the page's own scripts. It is right for
    /// [anySite] or not.
    @Default('') String frameScripts,

    /// WebKit content rules (a rule list's JSON) that hold the page to [hosts]:
    /// set them before the page loads, and load none where they can't be set.
    /// Null with [anySite].
    String? contentRules,

    /// The page asks for files that are not its own, on other sites or elsewhere
    /// on the server, which it does not get: say that parts of it may be missing.
    /// Never with [anySite].
    @Default(false) bool loadsOtherSites,

    /// The artifact in Open WebUI's web client, which asks for a sign-in: what
    /// Open in Browser and sharing use.
    required String webAddress,

    /// Names the open page in `embeds.artifactMessage`.
    required String pageId,
  }) = _ArtifactDocument;

  factory ArtifactDocument.fromJson(Map<String, dynamic> json) =>
      _$ArtifactDocumentFromJson(json);

  @override
  String toString() => 'ArtifactDocument(<redacted>)';
}

/// Params for `embeds.artifactMessage`, about the open page [pageId]
/// ([ArtifactDocument.pageId]): one of [payload], [allow], [link] and [closed].
/// The page is closed as well when the account changes, and then it gets
/// [ArtifactPageAnswer.closed]. A message with nothing in it asks just that, as
/// `accounts.changed` comes for less.
///
/// A page belongs to the window that opened it: it closes with that window, and
/// for another one it is closed.
///
/// It holds what the page saves: no description of it prints that.
@freezed
@redactedOutsideDart
abstract class ArtifactPageMessage with _$ArtifactPageMessage {
  const ArtifactPageMessage._();

  const factory ArtifactPageMessage({
    required String pageId,

    /// What the page posted to the web view's message handler `conduitHost`,
    /// from its main frame. Taken only for a page opened with
    /// [ArtifactDocumentQuery.saves].
    String? payload,

    /// The user's answer to [ArtifactPageAnswer.ask].
    bool? allow,

    /// Where a link or a window of the page leads. Ask the user before
    /// [ArtifactPageAnswer.link] is opened, and show that one.
    String? link,

    /// The window took the page away: what it still wanted to save is not sent.
    @Default(false) bool closed,
  }) = _ArtifactPageMessage;

  factory ArtifactPageMessage.fromJson(Map<String, dynamic> json) =>
      _$ArtifactPageMessageFromJson(json);

  @override
  String toString() => 'ArtifactPageMessage(<redacted>)';
}

/// Reply to `embeds.artifactMessage`.
///
/// It holds what the page saves: no description of it prints that.
@freezed
@redactedOutsideDart
abstract class ArtifactPageAnswer with _$ArtifactPageAnswer {
  const ArtifactPageAnswer._();

  const factory ArtifactPageAnswer({
    /// Hand each to the page's function `conduitDeliver`, in this order.
    @Default(<String>[]) List<String> deliver,

    /// Ask the user whether the page of the artifact with this title, which can
    /// be empty, may save changes for everybody who can open it, and send
    /// [ArtifactPageMessage.allow]. Comes once for an open page.
    String? ask,

    /// The page is no longer open, as its account is gone: take it away.
    @Default(false) bool closed,

    /// What to open for [ArtifactPageMessage.link], as the page's own address
    /// goes nowhere; null for a link the app opens none of.
    String? link,
  }) = _ArtifactPageAnswer;

  factory ArtifactPageAnswer.fromJson(Map<String, dynamic> json) =>
      _$ArtifactPageAnswerFromJson(json);

  @override
  String toString() => 'ArtifactPageAnswer(<redacted>)';
}

/// Params for `embeds.visualization`: a chart or diagram an answer draws
/// ([VisualizationDto]).
@freezed
abstract class VisualizationPageQuery with _$VisualizationPageQuery {
  const factory VisualizationPageQuery({
    /// What the page's frame is called, for a screen reader:
    /// [VisualizationDto.title], or the UI's word for a visualization.
    required String title,
  }) = _VisualizationPageQuery;

  factory VisualizationPageQuery.fromJson(Map<String, dynamic> json) =>
      _$VisualizationPageQueryFromJson(json);
}

/// Reply to `embeds.visualization`: the page a visualization is drawn in, with
/// nothing of it yet. It is the same for each of them, and nothing is kept of it.
/// It is under the rule of the server's admin, and refused while that isn't known,
/// as `embeds.document` is.
///
/// The page posts to the web view's message handler `conduitHost`, from its main
/// frame, and takes messages by its function `conduitDeliver`: the messages of
/// `visualizations/messages.json` in the core's fixtures. It comes from the
/// account's own server and the app; what it draws was written by a model.
///
/// The account's server gives the scripts, these and
/// `embeds.visualizationLibrary`'s: refused with `args.reason`
/// `librariesUnavailable` where it doesn't, as offline.
@freezed
abstract class VisualizationPage with _$VisualizationPage {
  const factory VisualizationPage({
    /// The page, to load as a string, with no address.
    required String html,

    /// Run this in every frame, before the page's own scripts.
    required String frameScripts,

    /// WebKit content rules (a rule list's JSON) that let it load nothing: set
    /// them before the page loads, and load none where they can't be set.
    required String contentRules,

    /// The sanitizer's source, for the page's first message.
    required String purifier,
  }) = _VisualizationPage;

  factory VisualizationPage.fromJson(Map<String, dynamic> json) =>
      _$VisualizationPageFromJson(json);
}

/// Params for `embeds.visualizationLibrary`.
@freezed
abstract class VisualizationLibraryQuery with _$VisualizationLibraryQuery {
  const factory VisualizationLibraryQuery({
    /// `chartjs`, for an accepted visualization with
    /// [VisualizationDto.chartjs].
    required String library,
  }) = _VisualizationLibraryQuery;

  factory VisualizationLibraryQuery.fromJson(Map<String, dynamic> json) =>
      _$VisualizationLibraryQueryFromJson(json);
}

/// Reply to `embeds.visualizationLibrary`: a script the page is handed as text.
@freezed
abstract class VisualizationLibrarySource with _$VisualizationLibrarySource {
  const factory VisualizationLibrarySource({required String source}) =
      _VisualizationLibrarySource;

  factory VisualizationLibrarySource.fromJson(Map<String, dynamic> json) =>
      _$VisualizationLibrarySourceFromJson(json);
}
