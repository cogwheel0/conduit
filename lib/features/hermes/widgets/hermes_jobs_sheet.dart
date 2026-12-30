import 'dart:async';
import 'dart:io' show Platform;

import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../../core/services/native_sheet_bridge.dart';
import '../../../shared/services/navigation_service.dart';

import 'package:conduit_core/utils/debug_logger.dart';

import '../../../l10n/app_localizations.dart';
import '../../../l10n/app_localizations_en.dart';
import '../../../shared/theme/theme_extensions.dart';
import '../../../shared/utils/ui_utils.dart';
import '../../../shared/utils/utf16_sanitizer.dart';
import '../../../shared/widgets/conduit_components.dart';
import '../../../shared/widgets/themed_sheets.dart';
import '../services/hermes_schedule_text.dart';

import 'package:conduit_core/features/hermes/models/hermes_job.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/utils/hermes_schedule_format.dart';

import 'hermes_list_look.dart';

const _nativeJobTogglePrefix = 'hermes-job-toggle:';
const _nativeJobsSheetId = 'hermes-scheduled-agents';
const _manageJobsActionId = 'hermes-jobs-manage';

enum _HermesJobsSheetAction { manage }

/// Opens the compact scheduled-agents surface. iOS uses the native sheet
/// bridge; other platforms use the matching Flutter bottom sheet.
Future<void> showHermesJobsSheet(BuildContext context) async {
  // The native sheet reads the list once.
  ProviderScope.containerOf(
    context,
    listen: false,
  ).read(hermesJobsProvider.notifier).opened();
  if (Platform.isIOS) {
    try {
      final usedNative = await _showNativeHermesJobsSheet(context);
      if (usedNative) return;
    } catch (error) {
      DebugLogger.error(
        'native-jobs-sheet-failed',
        scope: 'hermes/jobs-sheet',
        data: {'errorType': error.runtimeType.toString()},
      );
      if (!context.mounted) return;
    }
  }

  if (!context.mounted) return;
  final action = await ThemedSheets.showSurface<_HermesJobsSheetAction>(
    context: context,
    routeSettings: const ClosesForChat(),
    isScrollControlled: true,
    useSafeArea: true,
    constraints: BoxConstraints(
      maxHeight: MediaQuery.sizeOf(context).height * 0.78,
    ),
    padding: EdgeInsets.zero,
    builder: (_) => const HermesJobsLook(child: HermesJobsSheet()),
  );
  if (action == _HermesJobsSheetAction.manage && context.mounted) {
    context.pushNamed(RouteNames.hermesJobs);
  }
}

Future<bool> _showNativeHermesJobsSheet(BuildContext context) async {
  final l10n = AppLocalizations.of(context) ?? AppLocalizationsEn();
  final container = ProviderScope.containerOf(context, listen: false);

  List<HermesJob> jobs;
  Object? loadError;
  try {
    jobs = await container.read(hermesJobsProvider.future);
  } catch (error) {
    jobs = const [];
    loadError = error;
  }
  if (!context.mounted) return true;

  final following = loadError == null
      ? null
      : followUnreadNativeJobs(container, l10n: l10n);
  final subscription = NativeSheetBridge.instance.events.listen((event) {
    if (event case NativeSheetControlChanged(:final id, :final value)
        when id.startsWith(_nativeJobTogglePrefix) && value is bool) {
      final encodedId = id.substring(_nativeJobTogglePrefix.length);
      unawaited(
        toggleNativeJob(
          container,
          Uri.decodeComponent(encodedId),
          value,
          l10n: l10n,
        ),
      );
    }
  });

  try {
    final result = await NativeSheetBridge.instance.presentSheet(
      root: NativeSheetDetailConfig(
        id: _nativeJobsSheetId,
        title: l10n.hermesScheduledAgentsTitle,
        subtitle: loadError == null
            ? l10n.hermesJobsSheetReview
            : l10n.hermesJobLoadFailed,
        maxHeightFraction: 0.78,
        items: _nativeJobItems(
          jobs,
          writable: _jobsWritable(container),
          loadError: loadError,
          l10n: l10n,
        ),
      ),
      rethrowErrors: true,
    );
    if (result?.actionId == _manageJobsActionId && context.mounted) {
      context.pushNamed(RouteNames.hermesJobs);
    }
  } finally {
    following?.call();
    await subscription.cancel();
  }
  return true;
}

/// Puts the jobs in the native sheet, which opened without them, once they can
/// be read; asks for them meanwhile. Answers what ends it.
@visibleForTesting
VoidCallback followUnreadNativeJobs(
  ProviderContainer container, {
  required AppLocalizations l10n,
}) {
  final list = container.read(hermesJobsProvider.notifier);
  final sheet = Object();
  List<HermesJob>? latest;
  Timer? again;
  Future<void> show(List<HermesJob> jobs) async {
    final shown = await NativeSheetBridge.instance.applyDetailPatch(
      detailId: _nativeJobsSheetId,
      subtitle: l10n.hermesJobsSheetReview,
      items: _nativeJobItems(
        jobs,
        writable: _jobsWritable(container),
        l10n: l10n,
      ),
    );
    // iOS presents the sheet once the one before it has closed, and until
    // then has nothing to put the jobs in.
    if (!shown && identical(jobs, latest)) {
      again = Timer(const Duration(milliseconds: 300), () => show(jobs));
    }
  }

  final reads = container.listen(hermesJobsProvider, (_, next) {
    final jobs = next.value;
    if (jobs == null || next.hasError || next.isLoading) return;
    again?.cancel();
    latest = jobs;
    unawaited(show(jobs));
  });
  list.looking(sheet, true);
  return () {
    latest = null;
    again?.cancel();
    list.looking(sheet, false);
    reads.close();
  };
}

/// Whether the account may change jobs, as far as is known now: the answer can
/// come after the sheet has opened.
bool _jobsWritable(ProviderContainer container) =>
    container.read(hermesCapabilitiesProvider).asData?.value.jobsAdmin ?? true;

/// Switches job [jobId] on or off. One that may not be, or fails, is drawn
/// again as it is.
@visibleForTesting
Future<void> toggleNativeJob(
  ProviderContainer container,
  String jobId,
  bool enabled, {
  required AppLocalizations l10n,
}) async {
  var changed = false;
  if (_jobsWritable(container)) {
    try {
      await container
          .read(hermesJobsProvider.notifier)
          .setEnabled(jobId, enabled);
      changed = true;
    } catch (_) {
      _logHermesJobToggleFailure(enabled: enabled);
    }
  }
  if (!changed) {
    final jobs = container.read(hermesJobsProvider).asData?.value;
    if (jobs != null) {
      try {
        await NativeSheetBridge.instance.applyDetailPatch(
          detailId: _nativeJobsSheetId,
          title: l10n.hermesScheduledAgentsTitle,
          items: _nativeJobItems(
            jobs,
            writable: _jobsWritable(container),
            l10n: l10n,
          ),
        );
      } catch (_) {
        DebugLogger.error('toggle-rollback-failed', scope: 'hermes/jobs-sheet');
      }
    }
  }
}

List<NativeSheetItemConfig> _nativeJobItems(
  List<HermesJob> jobs, {
  required bool writable,
  required AppLocalizations l10n,
  Object? loadError,
}) {
  return [
    if (loadError != null)
      NativeSheetItemConfig(
        id: 'hermes-jobs-error',
        title: l10n.hermesSchedulesUnavailable,
        subtitle: l10n.hermesJobLoadFailed,
        sfSymbol: 'exclamationmark.triangle',
        kind: NativeSheetItemKind.info,
      )
    else if (jobs.isEmpty)
      NativeSheetItemConfig(
        id: 'hermes-jobs-empty',
        title: l10n.hermesNoSchedulesYet,
        subtitle: l10n.hermesJobsEmptyManageHint,
        sfSymbol: 'calendar.badge.plus',
        kind: NativeSheetItemKind.info,
      )
    else
      for (final job in jobs)
        NativeSheetItemConfig(
          id: '$_nativeJobTogglePrefix${Uri.encodeComponent(job.id)}',
          title: sanitizeUtf16(job.displayName),
          subtitle: sanitizeUtf16(_nativeJobSubtitle(job, l10n)),
          sfSymbol: job.enabled ? 'clock.badge.checkmark' : 'pause.circle',
          kind: writable
              ? NativeSheetItemKind.toggle
              : NativeSheetItemKind.info,
          value: writable ? job.enabled : null,
        ),
    NativeSheetItemConfig(
      id: _manageJobsActionId,
      title: l10n.hermesScheduledAgentsTitle,
      subtitle: l10n.hermesJobsManageDescription,
      sfSymbol: 'slider.horizontal.3',
    ),
  ];
}

String _nativeJobSubtitle(HermesJob job, AppLocalizations l10n) {
  final prompt = job.prompt.trim().replaceAll(RegExp(r'\s+'), ' ');
  final preview = prompt.length <= 110
      ? prompt
      : '${prompt.substring(0, 110)}…';
  final cadence = hermesScheduleText(l10n, job.schedule);
  final timing = hermesJobTimingText(l10n, job);
  final status = job.enabled ? cadence : '$cadence · ${l10n.hermesJobPaused}';
  final rawSchedule = job.schedule.trim();
  return [
    status,
    timing,
    if (job.lastStatus?.trim().isNotEmpty ?? false)
      l10n.hermesLastStatus(job.lastStatus!.trim()),
    if (preview.isNotEmpty) preview,
    if (hermesScheduleNeedsRawDisplay(job.schedule)) 'Cron $rawSchedule',
  ].join('\n');
}

void _logHermesJobToggleFailure({required bool enabled}) {
  // A provider error can contain its request URL (and therefore the opaque
  // job id), so neither the caught object nor the raw id belongs in logs.
  DebugLogger.error(
    'toggle-failed',
    scope: 'hermes/jobs-sheet',
    data: {'enabled': enabled},
  );
}

class HermesJobsSheet extends ConsumerStatefulWidget {
  const HermesJobsSheet({super.key});

  @override
  ConsumerState<HermesJobsSheet> createState() => _HermesJobsSheetState();
}

class _HermesJobsSheetState extends ConsumerState<HermesJobsSheet>
    with HoldsOpen {
  /// The jobs being paused or resumed. Kept here and not in their rows: one
  /// out of sight is gone, and could tell nobody that it failed.
  final _toggling = <String>{};

  @override
  bool get holdsOpen => _toggling.isNotEmpty;

  Future<void> _setEnabled(String jobId, bool enabled) async {
    if (_toggling.contains(jobId)) return;
    final l10n = AppLocalizations.of(context) ?? AppLocalizationsEn();
    setState(() => _toggling.add(jobId));
    try {
      await ref.read(hermesJobsProvider.notifier).setEnabled(jobId, enabled);
    } catch (_) {
      _logHermesJobToggleFailure(enabled: enabled);
      if (mounted) {
        UiUtils.showMessage(
          context,
          enabled ? l10n.hermesJobResumeFailed : l10n.hermesJobPauseFailed,
          isError: true,
        );
      }
    } finally {
      if (mounted) setState(() => _toggling.remove(jobId));
    }
  }

  @override
  Widget build(BuildContext context) {
    final jobsAsync = ref.watch(hermesJobsProvider);
    final writable =
        ref.watch(hermesCapabilitiesProvider).asData?.value.jobsAdmin ?? true;
    final theme = context.conduitTheme;
    final l10n = AppLocalizations.of(context) ?? AppLocalizationsEn();

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(
            Spacing.lg,
            Spacing.xs,
            Spacing.sm,
            Spacing.md,
          ),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      l10n.hermesScheduledAgentsTitle,
                      style: AppTypography.titleMediumStyle.copyWith(
                        color: theme.textPrimary,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    const SizedBox(height: Spacing.xxs),
                    Text(
                      l10n.hermesJobsSheetSubtitle,
                      style: AppTypography.bodySmallStyle.copyWith(
                        color: theme.textSecondary,
                      ),
                    ),
                  ],
                ),
              ),
              ConduitTextButton(
                onPressed: () =>
                    Navigator.of(context).pop(_HermesJobsSheetAction.manage),
                text: l10n.manage,
                isPrimary: true,
              ),
            ],
          ),
        ),
        Divider(height: 1, color: theme.cardBorder),
        Flexible(
          child: jobsAsync.when(
            skipLoadingOnRefresh: true,
            data: (jobs) {
              if (jobs.isEmpty) return const _JobsEmptyState();
              return ListView.separated(
                shrinkWrap: true,
                padding: const EdgeInsets.symmetric(vertical: Spacing.sm),
                itemCount: jobs.length,
                separatorBuilder: (_, _) => Padding(
                  padding: const EdgeInsets.symmetric(horizontal: Spacing.lg),
                  child: Divider(height: 1, color: theme.cardBorder),
                ),
                itemBuilder: (_, index) => _HermesJobSheetRow(
                  key: ValueKey<String>('hermes-job-sheet-${jobs[index].id}'),
                  job: jobs[index],
                  toggling: _toggling.contains(jobs[index].id),
                  onChanged: writable
                      ? (enabled) => _setEnabled(jobs[index].id, enabled)
                      : null,
                ),
              );
            },
            loading: () => const Padding(
              padding: EdgeInsets.all(Spacing.xl),
              child: Center(
                heightFactor: 1,
                child: AdaptiveProgressIndicator(),
              ),
            ),
            error: (_, _) => Center(
              heightFactor: 1,
              child: Padding(
                padding: const EdgeInsets.all(Spacing.xl),
                child: Text(
                  l10n.hermesJobLoadFailed,
                  textAlign: TextAlign.center,
                  style: AppTypography.bodySmallStyle.copyWith(
                    color: theme.error,
                  ),
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }
}

class _HermesJobSheetRow extends StatelessWidget {
  const _HermesJobSheetRow({
    super.key,
    required this.job,
    required this.toggling,
    required this.onChanged,
  });

  final HermesJob job;
  final bool toggling;

  /// Null where the account may not change jobs.
  final ValueChanged<bool>? onChanged;

  @override
  Widget build(BuildContext context) {
    final theme = context.conduitTheme;
    final l10n = AppLocalizations.of(context) ?? AppLocalizationsEn();
    final cadence = hermesScheduleText(l10n, job.schedule);

    return Padding(
      padding: const EdgeInsets.symmetric(
        horizontal: Spacing.lg,
        vertical: Spacing.md,
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: Spacing.xxs),
            // The glyph's color carries the enabled state; no tinted box.
            child: SizedBox(
              width: IconSize.xl,
              height: IconSize.xl,
              child: Icon(
                job.enabled ? Icons.schedule_rounded : Icons.pause_rounded,
                size: IconSize.listItem,
                color: job.enabled ? theme.success : theme.iconSecondary,
              ),
            ),
          ),
          const SizedBox(width: Spacing.md),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                ExcludeSemantics(
                  excluding: !toggling,
                  child: Text(
                    job.displayName,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: AppTypography.standard.copyWith(
                      color: theme.textPrimary,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                const SizedBox(height: Spacing.xxs),
                Text(
                  job.enabled ? cadence : '$cadence · ${l10n.hermesJobPaused}',
                  style: AppTypography.bodySmallStyle.copyWith(
                    color: job.enabled
                        ? theme.textPrimary
                        : theme.textSecondary,
                    fontWeight: FontWeight.w500,
                  ),
                ),
                const SizedBox(height: Spacing.xxs),
                Text(
                  hermesJobTimingText(l10n, job),
                  style: AppTypography.bodySmallStyle.copyWith(
                    color: theme.textSecondary,
                  ),
                ),
                if (job.lastStatus?.trim().isNotEmpty ?? false) ...[
                  const SizedBox(height: Spacing.xxs),
                  Text(
                    l10n.hermesLastStatus(job.lastStatus!.trim()),
                    style: AppTypography.bodySmallStyle.copyWith(
                      color: theme.textSecondary,
                    ),
                  ),
                ],
                if (job.prompt.trim().isNotEmpty) ...[
                  const SizedBox(height: Spacing.xs),
                  Text(
                    job.prompt.trim().replaceAll(RegExp(r'\s+'), ' '),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: AppTypography.bodySmallStyle.copyWith(
                      color: theme.textSecondary,
                    ),
                  ),
                ],
                if (hermesScheduleNeedsRawDisplay(job.schedule)) ...[
                  const SizedBox(height: Spacing.xs),
                  Text(
                    job.schedule,
                    style: AppTypography.codeStyle.copyWith(
                      color: theme.textSecondary,
                    ),
                  ),
                ],
              ],
            ),
          ),
          const SizedBox(width: Spacing.sm),
          if (toggling)
            const Padding(
              padding: EdgeInsets.all(Spacing.sm),
              child: SizedBox(
                width: 20,
                height: 20,
                child: AdaptiveProgressIndicator(strokeWidth: 2),
              ),
            )
          else
            AdaptiveSwitch(
              value: job.enabled,
              semanticLabel: job.displayName,
              onChanged: onChanged,
            ),
        ],
      ),
    );
  }
}

class _JobsEmptyState extends StatelessWidget {
  const _JobsEmptyState();

  @override
  Widget build(BuildContext context) {
    final theme = context.conduitTheme;
    final l10n = AppLocalizations.of(context) ?? AppLocalizationsEn();
    return Center(
      heightFactor: 1,
      child: Padding(
        padding: const EdgeInsets.all(Spacing.xl),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              Icons.event_repeat_rounded,
              size: 36,
              color: theme.iconSecondary,
            ),
            const SizedBox(height: Spacing.md),
            Text(
              l10n.hermesNoSchedulesYet,
              style: AppTypography.standard.copyWith(
                color: theme.textPrimary,
                fontWeight: FontWeight.w600,
              ),
            ),
            const SizedBox(height: Spacing.xs),
            Text(
              l10n.hermesJobsEmptyManageHint,
              textAlign: TextAlign.center,
              style: AppTypography.bodySmallStyle.copyWith(
                color: theme.textSecondary,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
