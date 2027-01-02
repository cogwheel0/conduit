import 'package:freezed_annotation/freezed_annotation.dart';

part 'answer_presentation.freezed.dart';
part 'answer_presentation.g.dart';

/// The current answer, with its model resolved against the local catalog.
@freezed
abstract class AnswerPresentationDto with _$AnswerPresentationDto {
  const factory AnswerPresentationDto({
    String? displayName,
    String? matchedModelId,

    /// An enabled Regenerate or Retry action is present.
    required bool canRegenerate,

    /// In display order. Hosts omit unsupported ids and never infer missing actions.
    required List<AnswerFooterActionDto> footerActions,

    /// Ordered by the core's messageActionLayout, including disabled actions.
    /// Together these lists partition [footerActions] by id exactly once.
    /// Preferences naming unavailable actions add nothing. Clients look up
    /// each id in [footerActions] and skip actions they cannot present.
    /// If either list is absent, use the previous [footerActions] layout.
    /// An empty list is intentional. Re-read after settings.changed.
    List<String>? inlineActionIds,

    /// The More menu in display order. See [inlineActionIds].
    List<String>? moreActionIds,

    /// What this answer asks that a button can answer, while it is the chat's
    /// last message. Draw a button for each answer: pressed, its words go as a
    /// message of their own, unless it takes [AnswerQuestionDto.several]. Hosts offer none while another message follows or
    /// waits to be sent.
    AnswerQuestionDto? question,
  }) = _AnswerPresentationDto;

  factory AnswerPresentationDto.fromJson(Map<String, dynamic> json) =>
      _$AnswerPresentationDtoFromJson(json);
}

/// A question an answer asks. Its words are a model's: plain text.
@freezed
abstract class AnswerQuestionDto with _$AnswerQuestionDto {
  const factory AnswerQuestionDto({
    /// Empty for a yes or a no, which the host says in its language.
    required List<String> options,

    /// A yes does harm.
    @Default(false) bool danger,

    /// It takes more than one of [options], which go in one message: the ones
    /// chosen in their order, a line each.
    @Default(false) bool several,
  }) = _AnswerQuestionDto;

  factory AnswerQuestionDto.fromJson(Map<String, dynamic> json) =>
      _$AnswerQuestionDtoFromJson(json);
}

@freezed
abstract class AnswerFooterActionDto with _$AnswerFooterActionDto {
  const factory AnswerFooterActionDto({
    /// The action id used by Message Actions, e.g. retry-without-effort.
    required String id,
    required bool enabled,
    required bool showsStop,
  }) = _AnswerFooterActionDto;

  factory AnswerFooterActionDto.fromJson(Map<String, dynamic> json) =>
      _$AnswerFooterActionDtoFromJson(json);
}
