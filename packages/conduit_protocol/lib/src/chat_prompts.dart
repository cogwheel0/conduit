import 'package:freezed_annotation/freezed_annotation.dart';

part 'chat_prompts.freezed.dart';
part 'chat_prompts.g.dart';

/// What an Open WebUI prompt asks for.
enum ChatPromptKind {
  /// Questions for the user (Open WebUI's `ask_user`, or a coding agent's
  /// own questions): [ChatPromptDto.questions], answered with
  /// `chatPrompts.answer`.
  askUser,

  /// A tool wants to run: [ChatPromptDto.title] is the tool's name and
  /// [ChatPromptDto.message] its arguments, pretty-printed. Answered with
  /// `chatPrompts.decide`.
  toolApproval,

  /// The server (or a coding agent) asks for a yes or a no:
  /// [ChatPromptDto.title] and [ChatPromptDto.message] are its words.
  /// Answered with `chatPrompts.decide`.
  confirmation,

  /// An MCP server asks for input ([ChatPromptDto.elicitation]):
  /// [ChatPromptDto.title] is the server's name and [ChatPromptDto.message]
  /// its words. Answered with `chatPrompts.elicit`.
  elicitation,
}

/// What a field of an MCP server's form takes.
enum ChatElicitationFieldKind {
  /// Words; [ChatElicitationFieldDto.format] may narrow them.
  text,

  /// A number ([ChatElicitationFieldDto.integer] for a whole one), typed.
  number,

  /// Yes or No.
  boolean,

  /// One of [ChatElicitationFieldDto.options].
  choice,

  /// Any number of [ChatElicitationFieldDto.options].
  choices,
}

/// The form a text field's words must take.
enum ChatElicitationFormat { none, email, uri, date, dateTime }

/// One field of an MCP server's form. Its words are the server's: drawn as
/// plain text.
@freezed
abstract class ChatElicitationFieldDto with _$ChatElicitationFieldDto {
  const factory ChatElicitationFieldDto({
    /// The key its value goes under.
    required String name,

    /// The field's title (its [name] when the server gave none).
    required String title,
    @Default('') String description,
    @Default(false) bool required,
    required ChatElicitationFieldKind kind,
    @Default(ChatElicitationFormat.none) ChatElicitationFormat format,
    @Default(false) bool integer,

    /// A choice field's options, in order; values are answered by index.
    @Default(<String>[]) List<String> options,
    int? minLength,
    int? maxLength,
    double? minimum,
    double? maximum,
    int? minItems,
    int? maxItems,

    /// The server's default: typed for text and number fields.
    String? defaultText,
    bool? defaultBoolean,

    /// The default choices' indices.
    @Default(<int>[]) List<int> defaultChoices,
  }) = _ChatElicitationFieldDto;

  factory ChatElicitationFieldDto.fromJson(Map<String, dynamic> json) =>
      _$ChatElicitationFieldDtoFromJson(json);
}

/// What an MCP server asks for: a form of [fields], or, in URL mode, a page
/// to open ([url]).
@freezed
abstract class ChatElicitationDto with _$ChatElicitationDto {
  const factory ChatElicitationDto({
    /// The page to open instead of a form (http or https); Accept says it
    /// was opened.
    String? url,

    /// Whether the form can be drawn: otherwise it can only be declined or
    /// cancelled.
    @Default(true) bool supported,
    @Default(<ChatElicitationFieldDto>[]) List<ChatElicitationFieldDto> fields,
  }) = _ChatElicitationDto;

  factory ChatElicitationDto.fromJson(Map<String, dynamic> json) =>
      _$ChatElicitationDtoFromJson(json);
}

/// One choice of a [ChatPromptQuestionDto].
@freezed
abstract class ChatPromptOptionDto with _$ChatPromptOptionDto {
  const factory ChatPromptOptionDto({
    required String label,

    /// What choosing it means; a coding agent's choices can come without
    /// one.
    @Default('') String description,
  }) = _ChatPromptOptionDto;

  factory ChatPromptOptionDto.fromJson(Map<String, dynamic> json) =>
      _$ChatPromptOptionDtoFromJson(json);
}

/// One question of an [ChatPromptKind.askUser] prompt.
@freezed
abstract class ChatPromptQuestionDto with _$ChatPromptQuestionDto {
  const factory ChatPromptQuestionDto({
    /// The key its answer goes under. A coding agent's can be the whole
    /// question.
    required String id,

    /// A short title ("Question 1" when the server gave none).
    required String header,
    required String question,

    /// The choices, the recommended one first; none for a question that
    /// can only be answered in words.
    @Default(<ChatPromptOptionDto>[]) List<ChatPromptOptionDto> options,

    /// An answer of the user's own words is accepted.
    @Default(true) bool allowOther,
  }) = _ChatPromptQuestionDto;

  factory ChatPromptQuestionDto.fromJson(Map<String, dynamic> json) =>
      _$ChatPromptQuestionDtoFromJson(json);
}

/// A question or approval Open WebUI is waiting on in a chat: the card
/// docked above that chat's composer.
///
/// Server and agent text is prose as written; the window words the rest.
@freezed
abstract class ChatPromptDto with _$ChatPromptDto {
  const factory ChatPromptDto({
    /// This prompt; an answer names it, so an answer to one that has gone
    /// does not count.
    required String id,
    required String chatId,
    required ChatPromptKind kind,

    /// [ChatPromptKind.toolApproval]: the tool's name ("Tool" when it has
    /// none). [ChatPromptKind.confirmation]: the server's title; may be
    /// empty.
    @Default('') String title,

    /// The tool's arguments, or the confirmation's message; may be empty.
    @Default('') String message,

    /// [ChatPromptKind.askUser]: the questions, in order.
    @Default(<ChatPromptQuestionDto>[]) List<ChatPromptQuestionDto> questions,

    /// When the server stops waiting (milliseconds since the epoch), for a
    /// prompt asked over the live connection; null for one saved in the
    /// chat, which waits until answered.
    int? expiresAtMs,

    /// [ChatPromptKind.elicitation]: the form.
    ChatElicitationDto? elicitation,

    /// A live form whose connection went, waiting for Open WebUI to send it
    /// again: shown as it was, but nothing can be answered
    /// (`chatPrompts.elicit` is refused) until this is false again.
    @Default(false) bool reconnecting,
  }) = _ChatPromptDto;

  factory ChatPromptDto.fromJson(Map<String, dynamic> json) =>
      _$ChatPromptDtoFromJson(json);
}

/// Params for `chatPrompts.get`.
@freezed
abstract class ChatPromptRef with _$ChatPromptRef {
  const factory ChatPromptRef({required String chatId}) = _ChatPromptRef;

  factory ChatPromptRef.fromJson(Map<String, dynamic> json) =>
      _$ChatPromptRefFromJson(json);
}

/// Reply to `chatPrompts.get`, and the payload of `chatPrompts.changed`
/// (scoped to the chat): the prompt waiting in [chatId], or none.
@freezed
abstract class ChatPromptState with _$ChatPromptState {
  const factory ChatPromptState({
    required String chatId,
    @JsonKey(includeIfNull: true) ChatPromptDto? prompt,
  }) = _ChatPromptState;

  factory ChatPromptState.fromJson(Map<String, dynamic> json) =>
      _$ChatPromptStateFromJson(json);
}

/// The answer to one question: an option by its index, or the user's own
/// [text].
@freezed
abstract class ChatPromptAnswerItem with _$ChatPromptAnswerItem {
  const factory ChatPromptAnswerItem({
    required String questionId,

    /// The chosen option's index in the question's options.
    int? optionIndex,

    /// The user's own words, when the question accepts them.
    String? text,
  }) = _ChatPromptAnswerItem;

  factory ChatPromptAnswerItem.fromJson(Map<String, dynamic> json) =>
      _$ChatPromptAnswerItemFromJson(json);
}

/// Params for `chatPrompts.answer`: every question's answer.
@freezed
abstract class ChatPromptAnswer with _$ChatPromptAnswer {
  const factory ChatPromptAnswer({
    required String chatId,
    required String promptId,
    @Default(<ChatPromptAnswerItem>[]) List<ChatPromptAnswerItem> answers,
  }) = _ChatPromptAnswer;

  factory ChatPromptAnswer.fromJson(Map<String, dynamic> json) =>
      _$ChatPromptAnswerFromJson(json);
}

/// Params for `chatPrompts.decide`: an approval or confirmation answered,
/// or questions declined ([approved] false).
@freezed
abstract class ChatPromptDecision with _$ChatPromptDecision {
  const factory ChatPromptDecision({
    required String chatId,
    required String promptId,
    required bool approved,
  }) = _ChatPromptDecision;

  factory ChatPromptDecision.fromJson(Map<String, dynamic> json) =>
      _$ChatPromptDecisionFromJson(json);
}

/// How the user answers an MCP server's request.
enum ChatElicitationAction { accept, decline, cancel }

/// One field's value as the user left it: typed [text] (text and number
/// fields), a [boolean], or the picked [choices]. A field left empty is
/// left out.
@freezed
abstract class ChatElicitationValueDto with _$ChatElicitationValueDto {
  const factory ChatElicitationValueDto({
    required String name,
    String? text,
    bool? boolean,
    List<int>? choices,
  }) = _ChatElicitationValueDto;

  factory ChatElicitationValueDto.fromJson(Map<String, dynamic> json) =>
      _$ChatElicitationValueDtoFromJson(json);
}

/// Params for `chatPrompts.elicit`: an MCP server's request answered.
/// [values] count only with [ChatElicitationAction.accept].
@freezed
abstract class ChatPromptElicitation with _$ChatPromptElicitation {
  const factory ChatPromptElicitation({
    required String chatId,
    required String promptId,
    required ChatElicitationAction action,
    @Default(<ChatElicitationValueDto>[]) List<ChatElicitationValueDto> values,
  }) = _ChatPromptElicitation;

  factory ChatPromptElicitation.fromJson(Map<String, dynamic> json) =>
      _$ChatPromptElicitationFromJson(json);
}

/// Reply to `chatPrompts.elicit`.
@freezed
abstract class ChatPromptElicitResult with _$ChatPromptElicitResult {
  const factory ChatPromptElicitResult({
    /// The answer went; false when the request had already gone (answered
    /// elsewhere, withdrawn, timed out).
    required bool accepted,

    /// An accept that did not go: the first field whose value does not
    /// pass, by name.
    String? invalidField,
  }) = _ChatPromptElicitResult;

  factory ChatPromptElicitResult.fromJson(Map<String, dynamic> json) =>
      _$ChatPromptElicitResultFromJson(json);
}
