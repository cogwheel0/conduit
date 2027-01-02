import 'package:conduit_core/features/channels/providers/refused_channel_edits.dart';
import 'package:conduit_core/features/channels/utils/channel_actions.dart';
import 'package:conduit_core/models/channel.dart';
import 'package:conduit/core/services/haptic_service.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/shared/theme/conduit_input_styles.dart';
import 'package:conduit/shared/theme/theme_extensions.dart';
import 'package:conduit/shared/widgets/conduit_components.dart';
import 'package:conduit/shared/widgets/discard_changes.dart';
import 'package:conduit/shared/widgets/themed_dialogs.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:conduit/shared/widgets/platform_ui/src/hint_lines.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart' show ProviderScope;
import 'package:material_ui/material_ui.dart';

/// Submitted values from the channel create/edit form.
class ChannelFormResult {
  /// Creates submitted channel form values.
  const ChannelFormResult({
    required this.name,
    required this.description,
    required this.isPrivate,
  });

  /// Trimmed channel name.
  final String name;

  /// Trimmed channel description.
  final String description;

  /// Whether the channel should be private.
  final bool isPrivate;
}

/// Shows the shared channel create dialog, open until [onSubmit] has made the
/// channel (see [showChannelFormDialog]).
Future<ChannelFormResult?> showCreateChannelFormDialog(
  BuildContext context, {
  Future<String?> Function(ChannelFormResult form)? onSubmit,
}) {
  final l10n = AppLocalizations.of(context)!;
  return showChannelFormDialog(
    context,
    title: l10n.channelCreateTitle,
    submitText: l10n.channelCreateTitle,
    initialName: '',
    initialDescription: '',
    initialIsPrivate: false,
    includePrivacyToggle: true,
    onSubmit: onSubmit,
  );
}

/// Shows the shared channel edit dialog, filled in as it was where the server
/// refused that.
Future<ChannelFormResult?> showEditChannelFormDialog(
  BuildContext context, {
  required Channel channel,
  bool includePrivacyToggle = true,
}) async {
  final l10n = AppLocalizations.of(context)!;
  final refused = ProviderScope.containerOf(
    context,
    listen: false,
  ).read(refusedChannelEditsProvider);
  final before = refused.of(channel.id);
  final result = await showChannelFormDialog(
    context,
    title: l10n.channelEdit,
    submitText: l10n.save,
    initialName: channel.name,
    initialDescription: channel.description,
    initialIsPrivate: channel.isPrivate,
    filledIn: before,
    includePrivacyToggle: includePrivacyToggle || before?.isPrivate != null,
  );
  if (result == null && before != null) refused.forget(channel.id);
  return result;
}

/// Shows the shared channel form dialog.
///
/// [filledIn] is what it shows instead of the initial values, as changed already.
///
/// With [onSubmit] it stays open, and as it was sent, while that runs, and
/// closes once it returns null. What it returns otherwise says why it failed: the form shows it and
/// keeps what was typed.
Future<ChannelFormResult?> showChannelFormDialog(
  BuildContext context, {
  required String title,
  required String submitText,
  required String initialName,
  required String initialDescription,
  required bool initialIsPrivate,
  required bool includePrivacyToggle,
  ChannelEdit? filledIn,
  Future<String?> Function(ChannelFormResult form)? onSubmit,
}) async {
  final l10n = AppLocalizations.of(context)!;
  final nameController = TextEditingController(
    text: filledIn?.name ?? initialName,
  );
  final descriptionController = TextEditingController(
    text: filledIn?.description ?? initialDescription,
  );
  var isPrivate = filledIn?.isPrivate ?? initialIsPrivate;
  var submitting = false;
  String? failure;

  return ThemedDialogs.showCustom<ChannelFormResult>(
    context: context,
    builder: (dialogContext) => StatefulBuilder(
      builder: (dialogContext, setDialogState) {
        final theme = dialogContext.conduitTheme;
        final nameLines = HintLines(
          dialogContext,
          hint: l10n.channelName,
          maxLines: 1,
        );
        return ListenableBuilder(
          listenable: Listenable.merge([nameController, descriptionController]),
          builder: (context, dialog) => DiscardChangesScope(
            dirty:
                isPrivate != initialIsPrivate ||
                nameController.text.trim() != initialName.trim() ||
                descriptionController.text.trim() != initialDescription.trim(),
            busy: submitting,
            child: dialog!,
          ),
          child: ThemedDialogs.buildBase(
            context: dialogContext,
            title: title,
            scrollable: true,
            content: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                TextField(
                  controller: nameController,
                  readOnly: submitting,
                  autofocus: true,
                  maxLines: nameLines.maxLines,
                  minLines: nameLines.minLines,
                  keyboardType: nameLines.keyboardType,
                  inputFormatters: nameLines.inputFormatters,
                  textInputAction: TextInputAction.next,
                  onSubmitted: (_) => FocusScope.of(dialogContext).nextFocus(),
                  magnifierConfiguration: nativeIosTextMagnifierConfiguration,
                  style: AppTypography.bodyMediumStyle.copyWith(
                    color: theme.textPrimary,
                  ),
                  decoration: dialogContext.conduitInputStyles
                      .underline(hint: l10n.channelName)
                      .copyWith(maintainHintSize: nameLines.maintainHintSize),
                ),
                const SizedBox(height: Spacing.md),
                TextField(
                  controller: descriptionController,
                  readOnly: submitting,
                  magnifierConfiguration: nativeIosTextMagnifierConfiguration,
                  style: AppTypography.bodyMediumStyle.copyWith(
                    color: theme.textPrimary,
                  ),
                  decoration: dialogContext.conduitInputStyles.underline(
                    hint: l10n.channelDescription,
                  ),
                  maxLines: 3,
                  minLines: 1,
                ),
                if (includePrivacyToggle) ...[
                  const SizedBox(height: Spacing.sm),
                  MergeSemantics(
                    child: ListTile(
                      contentPadding: EdgeInsets.zero,
                      title: ExcludeSemantics(child: Text(l10n.channelPrivate)),
                      trailing: AdaptiveSwitch(
                        value: isPrivate,
                        semanticLabel: l10n.channelPrivate,
                        onChanged: submitting
                            ? null
                            : (value) =>
                                  setDialogState(() => isPrivate = value),
                      ),
                      onTap: submitting
                          ? null
                          : () {
                              ConduitHaptics.selectionClick();
                              setDialogState(() => isPrivate = !isPrivate);
                            },
                    ),
                  ),
                ],
                if (failure case final failure?) ...[
                  const SizedBox(height: Spacing.sm),
                  Semantics(
                    liveRegion: true,
                    child: Text(
                      failure,
                      style: AppTypography.bodySmallStyle.copyWith(
                        color: theme.error,
                      ),
                    ),
                  ),
                ],
              ],
            ),
            actions: [
              ConduitTextButton(
                text: l10n.cancel,
                onPressed: submitting
                    ? null
                    : () => Navigator.of(dialogContext).maybePop(),
              ),
              ConduitTextButton(
                text: submitText,
                onPressed: submitting
                    ? null
                    : () async {
                        final fields = channelEditFields(
                          nameController.text,
                          descriptionController.text,
                        );
                        if (fields == null) {
                          return;
                        }
                        final form = ChannelFormResult(
                          name: fields.name,
                          description: fields.description!,
                          isPrivate: isPrivate,
                        );
                        if (onSubmit != null) {
                          setDialogState(() {
                            submitting = true;
                            failure = null;
                          });
                          final refused = await onSubmit(form);
                          if (!dialogContext.mounted) return;
                          if (refused != null) {
                            setDialogState(() {
                              submitting = false;
                              failure = refused;
                            });
                            return;
                          }
                        }
                        Navigator.of(dialogContext).pop(form);
                      },
                isPrimary: true,
              ),
            ],
          ),
        );
      },
    ),
  );
}
