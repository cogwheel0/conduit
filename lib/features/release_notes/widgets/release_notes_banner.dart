import 'dart:io' show Platform;

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../l10n/app_localizations.dart';
import '../../../shared/theme/theme_extensions.dart';
import '../../../shared/widgets/conduit_components.dart';
import '../release_notes_banner_controller.dart';
import '../release_notes_presenter.dart';

const releaseNotesBannerKey = ValueKey<String>('release-notes-banner');
const releaseNotesBannerCloseKey = ValueKey<String>(
  'release-notes-banner-close',
);

class ReleaseNotesBanner extends ConsumerWidget {
  const ReleaseNotesBanner({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final data = ref.watch(releaseNotesBannerProvider);
    final theme = context.conduitTheme;
    final l10n = AppLocalizations.of(context)!;
    final motionDuration = context.motionDuration(
      const Duration(milliseconds: 220),
    );

    return AnimatedSwitcher(
      duration: motionDuration,
      switchInCurve: Curves.easeOutCubic,
      switchOutCurve: Curves.easeInCubic,
      child: data == null
          ? const SizedBox.shrink()
          : Builder(
              builder: (context) {
                final title = l10n.releaseNotesAnnouncementTitle(
                  data.currentVersion,
                );
                final learnMore = l10n.releaseNotesLearnMore;
                final large = MediaQuery.textScalerOf(context).scale(1) > 1.3;
                return Padding(
                  padding: const EdgeInsets.only(top: Spacing.xl),
                  child: ConstrainedBox(
                    key: releaseNotesBannerKey,
                    constraints: const BoxConstraints(maxWidth: 480),
                    child: Semantics(
                      button: true,
                      label: '$title. $learnMore',
                      child: ConduitCard(
                        isCompact: true,
                        isElevated: true,
                        padding: const EdgeInsetsDirectional.fromSTEB(
                          Spacing.lg,
                          Spacing.sm,
                          Spacing.sm,
                          Spacing.sm,
                        ),
                        backgroundColor: theme.cardBackground,
                        borderColor: theme.cardBorder,
                        onTap: () => showReleaseNotesSheet(
                          context: context,
                          currentVersion: data.currentVersion,
                          notes: data.notes,
                        ),
                        child: Row(
                          children: [
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  // Wraps so the full version stays readable
                                  // at large text sizes and in long locales.
                                  Text(
                                    title,
                                    maxLines: large ? null : 2,
                                    overflow: large
                                        ? null
                                        : TextOverflow.ellipsis,
                                    style: theme.bodyMedium?.copyWith(
                                      color: theme.textPrimary,
                                      fontWeight: FontWeight.w700,
                                      letterSpacing: -0.2,
                                    ),
                                  ),
                                  const SizedBox(height: 2),
                                  Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Flexible(
                                        child: Text(
                                          learnMore,
                                          style: theme.bodySmall?.copyWith(
                                            color: theme.textSecondary,
                                          ),
                                        ),
                                      ),
                                      const SizedBox(width: Spacing.xs),
                                      Icon(
                                        Icons.arrow_forward_rounded,
                                        size: IconSize.xs,
                                        color: theme.textSecondary,
                                      ),
                                    ],
                                  ),
                                ],
                              ),
                            ),
                            ConduitIconButton(
                              key: releaseNotesBannerCloseKey,
                              tooltip: MaterialLocalizations.of(context)
                                  .closeButtonTooltip,
                              onPressed: () => ref
                                  .read(releaseNotesBannerProvider.notifier)
                                  .dismiss(),
                              icon: Platform.isIOS
                                  ? CupertinoIcons.xmark
                                  : Icons.close_rounded,
                              iconColor: theme.textSecondary,
                              isCompact: true,
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                );
              },
            ),
    );
  }
}
