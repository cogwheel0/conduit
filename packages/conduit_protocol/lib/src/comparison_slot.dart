import 'package:freezed_annotation/freezed_annotation.dart';

part 'comparison_slot.freezed.dart';
part 'comparison_slot.g.dart';

/// One model's column of a Compare Models answer.
@freezed
abstract class ComparisonSlotDto with _$ComparisonSlotDto {
  const factory ComparisonSlotDto({
    /// Open WebUI's `modelIdx`.
    required int index,

    /// The column's answers, oldest first: regenerating one column adds to
    /// its own. The last is the one it shows.
    @Default(<String>[]) List<String> answerIds,

    /// The model that answered, by id.
    String? model,
  }) = _ComparisonSlotDto;

  factory ComparisonSlotDto.fromJson(Map<String, dynamic> json) =>
      _$ComparisonSlotDtoFromJson(json);
}
