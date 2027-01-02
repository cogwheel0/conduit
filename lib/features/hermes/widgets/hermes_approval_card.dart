import 'package:material_ui/material_ui.dart';

import 'package:conduit_core/features/hermes/models/hermes_approval_cost.dart';

import '../../../l10n/app_localizations.dart';
import '../../../shared/theme/theme_extensions.dart';
import '../../../shared/widgets/composer_prompt_surface.dart';
import '../../../shared/widgets/conduit_components.dart';
import '../../../shared/widgets/room_above_message_box.dart';
import '../../../shared/widgets/sheet_column.dart';
import 'hermes_approval_cost_chip.dart';

/// Resolution state of a Hermes approval gate, mirrored from the assistant
/// message's `metadata['hermesApproval']['state']`.
enum HermesApprovalState { pending, resolving, unsure }

/// Composer prompt shown when a Hermes run pauses for human approval.
///
/// Presentational only: [onDecision] is invoked with the user's choice; the
/// caller performs the POST and updates the message metadata.
class HermesApprovalCard extends StatelessWidget {
  const HermesApprovalCard({
    super.key,
    required this.state,
    required this.onDecision,
    this.summary,
    this.kind,
    this.access,
    this.choices = const <String>[],
    this.onChoice,
    this.given,
    this.onSendAgain,
    this.cost,
  });

  final HermesApprovalState state;
  final String? summary;

  /// A sandbox's request for a folder (`access`) or a site (`network`),
  /// which [summary] names; null for a command.
  final String? kind;

  /// A folder's access: `read` or `read_write`.
  final String? access;
  final void Function(bool approved) onDecision;
  final List<String> choices;
  final void Function(String choice)? onChoice;

  /// The choice on its way, or the one nothing is known of.
  final String? given;

  /// [ComposerPromptAnswered.onSendAgain].
  final VoidCallback? onSendAgain;

  /// A paid tool's price and the chat's spend, shown as chips.
  final HermesApprovalCost? cost;

  @override
  Widget build(BuildContext context) {
    final theme = context.conduitTheme;
    final l10n = AppLocalizations.of(context)!;
    final offered = hermesApprovalChoices(
      choices,
      overLimit: cost?.overLimit == true,
    );

    String label(String choice) => switch (choice) {
      'once' when offered.isEmpty => l10n.hermesApprovalApproveAction,
      'once' when kind != null => l10n.hermesApprovalAllowUntilSandboxOff,
      'once' => l10n.hermesApprovalAllowOnce,
      'session' => l10n.hermesApprovalAllowSession,
      'always' => l10n.hermesApprovalAlwaysAllow,
      'deny' => l10n.hermesApprovalDenyAction,
      _ => choice,
    };
    if (given case final given? when state != HermesApprovalState.pending) {
      return ComposerPromptAnswered(
        title: l10n.hermesApprovalRequired,
        answer: [?summary, label(given)].join('\n'),
        unsure: state == HermesApprovalState.unsure,
        onSendAgain: onSendAgain,
      );
    }

    return ComposerPromptSurface(
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: roomAboveMessageBox(context)),
        // What is approved scrolls between the title and the buttons, and shows
        // by its bar that there is more.
        child: SheetColumn(
          header: [
            Row(
              children: [
                Icon(
                  switch (kind) {
                    'access' => Icons.folder_outlined,
                    'network' => Icons.language,
                    _ => Icons.verified_user_outlined,
                  },
                  size: 18,
                  color: theme.accentGraphic,
                ),
                const SizedBox(width: Spacing.sm),
                Expanded(
                  child: ComposerPromptHeading(l10n.hermesApprovalRequired),
                ),
              ],
            ),
            const SizedBox(height: Spacing.xs),
          ],
          body: (controller) => RawScrollbar(
            controller: controller,
            thumbVisibility: true,
            thumbColor: theme.textSecondary.withValues(alpha: 0.5),
            thickness: 3,
            padding: EdgeInsets.zero,
            radius: const Radius.circular(2),
            child: SingleChildScrollView(
              controller: controller,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  ComposerPromptQuestion(
                    child: Text(
                      [
                        summary ?? l10n.hermesApprovalFallback,
                        if (access == 'read') l10n.hermesApprovalAccessReadOnly,
                        if (access == 'read_write')
                          l10n.hermesApprovalAccessReadWrite,
                      ].join('\n'),
                      style: AppTypography.bodySmallStyle.copyWith(
                        color: theme.textSecondary,
                      ),
                    ),
                  ),
                  // A sandbox's folder or site: Always Allow saves it for good.
                  if (kind != null && offered.contains('always')) ...[
                    const SizedBox(height: Spacing.xs),
                    Text(
                      kind == 'network'
                          ? l10n.hermesApprovalAlwaysSiteNote
                          : l10n.hermesApprovalAlwaysFolderNote,
                      style: AppTypography.bodySmallStyle.copyWith(
                        color: theme.textSecondary,
                      ),
                    ),
                  ],
                  if (cost case final cost? when cost.hasDetails) ...[
                    const SizedBox(height: Spacing.sm),
                    HermesApprovalCostChips(cost: cost),
                  ],
                ],
              ),
            ),
          ),
          footer: [
            const SizedBox(height: Spacing.md),
            if (offered.isNotEmpty && onChoice != null)
              Wrap(
                spacing: Spacing.sm,
                runSpacing: Spacing.sm,
                children: [
                  for (final choice in offered)
                    ConduitButton(
                      text: label(choice),
                      isCompact: true,
                      isSecondary: choice == 'deny',
                      onPressed: state == HermesApprovalState.pending
                          ? () => onChoice!(choice)
                          : null,
                    ),
                ],
              )
            else
              ConduitButtonRow(
                atStart: true,
                children: [
                  ConduitButton(
                    text: l10n.hermesApprovalApproveAction,
                    isCompact: true,
                    isLoading: state == HermesApprovalState.resolving,
                    onPressed: state == HermesApprovalState.pending
                        ? () => onDecision(true)
                        : null,
                  ),
                  ConduitButton(
                    text: l10n.hermesApprovalDenyAction,
                    isCompact: true,
                    isSecondary: true,
                    isLoading: state == HermesApprovalState.resolving,
                    onPressed: state == HermesApprovalState.pending
                        ? () => onDecision(false)
                        : null,
                  ),
                ],
              ),
          ],
        ),
      ),
    );
  }
}
