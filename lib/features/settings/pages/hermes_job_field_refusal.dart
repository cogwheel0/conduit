import 'package:conduit/core/services/native_sheet_bridge.dart';
import 'package:conduit/core/services/native_sheet_refusal.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit_core/features/hermes/utils/hermes_schedule_validation.dart';

/// Why a field of a scheduled agent's editor is refused, if it is: a row under the
/// field, in the colour of an error. A field's own subtitle stands there as a hint
/// does, and on iOS one of several lines has none. [maximum] is the most characters
/// the field takes, [fieldId] its row.
NativeSheetItemConfig? hermesJobFieldRefusal(
  AppLocalizations l10n,
  String fieldId,
  HermesJobFieldError? error,
  int maximum,
) => error == null
    ? null
    : NativeSheetItemConfig(
        id: nativeSheetRefusalId(fieldId),
        title: switch (error) {
          HermesJobFieldError.required => l10n.requiredFieldHelper,
          HermesJobFieldError.tooLong => l10n.hermesJobTooLong(maximum),
          HermesJobFieldError.invalidSchedule => l10n.hermesJobScheduleInvalid,
        },
        sfSymbol: 'exclamationmark.triangle',
        kind: NativeSheetItemKind.info,
        destructive: true,
      );
