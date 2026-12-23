import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit_core/features/direct_connections/services/direct_model_registry.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/utils/model_display_name.dart';

/// The line a model picker shows under each of Apple's Foundation Models, in
/// the app's language: where it runs, in a few words, so those rows take one
/// line like the ids under the other models.
///
/// Null without localizations; the picker then keeps the models' own
/// descriptions.
AppleModelPickerSubtitles? appleModelPickerSubtitles(AppLocalizations? l10n) {
  if (l10n == null) return null;
  return (
    onDevice: l10n.modelPickerAppleOnDeviceSubtitle,
    privateCloud: l10n.modelPickerApplePccSubtitle,
  );
}

/// The line under [model]'s name in a model picker.
String? modelPickerSubtitleText(AppLocalizations? l10n, Model model) =>
    _hermesAgentSubtitle(l10n, model) ??
    modelPickerSubtitle(model, apple: appleModelPickerSubtitles(l10n));

/// [model]'s description, in the app's language where the app wrote it.
String? modelDescriptionText(AppLocalizations? l10n, Model model) =>
    isAppleFoundationModel(model)
    ? modelPickerSubtitleText(l10n, model)
    : _hermesAgentSubtitle(l10n, model) ?? model.description;

String? _hermesAgentSubtitle(AppLocalizations? l10n, Model model) =>
    isHermesModel(model) && model.description == kHermesAgentModelDescription
    ? l10n?.modelPickerHermesSubtitle
    : null;
