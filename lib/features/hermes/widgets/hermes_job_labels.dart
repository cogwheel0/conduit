import 'package:conduit_core/features/hermes/models/hermes_job.dart';
import 'package:conduit_core/features/hermes/models/hermes_job_delivery.dart';

import '../../../l10n/app_localizations.dart';

String hermesJobCatchUpLabel(AppLocalizations l10n, HermesJobCatchUp value) =>
    switch (value) {
      HermesJobCatchUp.hermesDefault => l10n.hermesJobCatchUpDefault,
      HermesJobCatchUp.runOnce => l10n.hermesJobCatchUpRunOnce,
      HermesJobCatchUp.skip => l10n.hermesJobCatchUpSkip,
    };

/// A delivery target's label on its own: "Save in Hermes", a platform,
/// bot, or room name, or the stored token for anything unrecognised.
String hermesDeliveryOptionLabel(
  AppLocalizations l10n,
  HermesDeliveryOption option,
) => switch (option.kind) {
  HermesDeliveryKind.local => l10n.hermesJobDeliverLocal,
  HermesDeliveryKind.other => option.target,
  _ => option.name,
};

/// A job's `deliver` value for its card: each target with its kind, such as
/// "Bot Chat: Research", in stored order.
String describeHermesJobDelivery(
  AppLocalizations l10n,
  String? deliver, {
  HermesDeliveryOptions? options,
}) => [
  for (final target in parseHermesDeliveryTargets(deliver))
    _targetSummary(
      l10n,
      options?.optionFor(target) ?? describeHermesDeliveryTarget(target),
    ),
].join(', ');

String _targetSummary(AppLocalizations l10n, HermesDeliveryOption option) =>
    switch (option.kind) {
      HermesDeliveryKind.botChat => l10n.hermesJobDeliverBotChat(option.name),
      HermesDeliveryKind.room => l10n.hermesJobDeliverGroupChat(option.name),
      _ => hermesDeliveryOptionLabel(l10n, option),
    };
