import 'dart:io' show Platform;

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/utils/model_logos.dart'
    show modelLogoCatalogRevisionProvider;

import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/providers/app_providers.dart';

import '../../../core/utils/model_icon_utils.dart';
import '../../../shared/theme/theme_extensions.dart';
import '../../../shared/utils/model_picker_subtitles.dart';
import '../../../shared/widgets/model_avatar.dart';

import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';

import 'skill_suggestion_overlay.dart' show SuggestionSearchFailed;

/// Autocomplete overlay that appears when the user types `@` to
/// switch the active AI model, similar to OpenWebUI.
class ModelSuggestionOverlay extends ConsumerWidget {
  const ModelSuggestionOverlay({
    required this.filteredModels,
    required this.selectionIndex,
    required this.onModelSelected,
    super.key,
  });

  /// Filter function applied to the full model list.
  final List<Model> Function(List<Model>) filteredModels;

  /// Index of the currently highlighted model in the filtered list.
  final int selectionIndex;

  /// Called when the user taps a model to select it.
  final ValueChanged<Model> onModelSelected;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    ref.watch(modelLogoCatalogRevisionProvider);
    final Brightness brightness = Theme.of(context).brightness;
    final overlayColor = context.conduitTheme.cardBackground;
    final borderColor = context.conduitTheme.cardBorder.withValues(
      alpha: brightness == Brightness.dark ? 0.6 : 0.4,
    );

    final AsyncValue<List<Model>> modelsAsync = ref.watch(modelsProvider);
    final Model? currentModel = ref.watch(selectedModelProvider);
    final api = ref.watch(apiServiceProvider);

    return Container(
      decoration: BoxDecoration(
        color: overlayColor,
        borderRadius: BorderRadius.circular(AppBorderRadius.card),
        border: Border.all(color: borderColor, width: BorderWidth.thin),
        boxShadow: [
          BoxShadow(
            color: context.conduitTheme.cardShadow.withValues(
              alpha: brightness == Brightness.dark ? 0.28 : 0.16,
            ),
            blurRadius: 22,
            offset: const Offset(0, 8),
            spreadRadius: -4,
          ),
        ],
      ),
      child: modelsAsync.when(
        data: (models) {
          final List<Model> filtered = filteredModels(models);
          if (filtered.isEmpty) {
            return _OverlayPlaceholder(
              leading: Icon(
                Icons.inbox_outlined,
                size: IconSize.medium,
                color: context.conduitTheme.textSecondary.withValues(
                  alpha: Alpha.medium,
                ),
              ),
              message: AppLocalizations.of(context)!.noResults,
            );
          }

          int activeIndex = selectionIndex;
          if (activeIndex < 0) {
            activeIndex = 0;
          } else if (activeIndex >= filtered.length) {
            activeIndex = filtered.length - 1;
          }

          return ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: 280),
            child: ListView.separated(
              padding: const EdgeInsets.symmetric(vertical: Spacing.xs),
              shrinkWrap: true,
              physics: const ClampingScrollPhysics(),
              itemCount: filtered.length,
              separatorBuilder: (context, index) =>
                  const SizedBox(height: Spacing.xxs),
              itemBuilder: (context, index) {
                final model = filtered[index];
                final description = modelDescriptionText(
                  AppLocalizations.of(context),
                  model,
                );
                final bool isSelected = index == activeIndex;
                final bool isCurrent = currentModel?.id == model.id;
                final Color highlight = isSelected
                    ? context.conduitTheme.navigationSelectedBackground
                          .withValues(alpha: 0.4)
                    : Colors.transparent;

                final profileUrl = resolveModelIconUrlForModel(api, model);

                return Semantics(
                  button: true,
                  selected: isSelected,
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: () => onModelSelected(model),
                    child: Container(
                      decoration: BoxDecoration(
                        color: highlight,
                        borderRadius: BorderRadius.circular(
                          AppBorderRadius.card,
                        ),
                      ),
                      padding: const EdgeInsets.symmetric(
                        horizontal: Spacing.sm,
                        vertical: Spacing.xs,
                      ),
                      child: Row(
                        children: [
                          _ModelAvatar(
                            profileUrl: profileUrl,
                            modelName: model.name,
                          ),
                          const SizedBox(width: Spacing.sm),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  model.name,
                                  style: Theme.of(context).textTheme.bodyMedium
                                      ?.copyWith(
                                        fontWeight: FontWeight.w600,
                                        color: context.conduitTheme.textPrimary,
                                      ),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                ),
                                if (description != null &&
                                    description.trim().isNotEmpty)
                                  Padding(
                                    padding: const EdgeInsets.only(
                                      top: Spacing.xxs,
                                    ),
                                    child: Text(
                                      description,
                                      style: Theme.of(context)
                                          .textTheme
                                          .bodySmall
                                          ?.copyWith(
                                            color: context
                                                .conduitTheme
                                                .textSecondary,
                                          ),
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                    ),
                                  ),
                              ],
                            ),
                          ),
                          if (isCurrent)
                            Padding(
                              padding: const EdgeInsets.only(left: Spacing.xs),
                              child: Icon(
                                !kIsWeb && Platform.isIOS
                                    ? CupertinoIcons.checkmark_alt
                                    : Icons.check,
                                size: IconSize.medium,
                                color: context.conduitTheme.accentText,
                                // The row's `selected` is the highlight.
                                semanticLabel: AppLocalizations.of(
                                  context,
                                )!.accountsAddressInUse,
                              ),
                            ),
                        ],
                      ),
                    ),
                  ),
                );
              },
            ),
          );
        },
        loading: () => _OverlayPlaceholder(
          leading: SizedBox(
            width: IconSize.large,
            height: IconSize.large,
            child: AdaptiveProgressIndicator(
              strokeWidth: BorderWidth.regular,
              color: context.conduitTheme.loadingIndicator,
            ),
          ),
        ),
        error: (_, _) => const SuggestionSearchFailed(),
      ),
    );
  }
}

/// Small circular avatar for a model row.
class _ModelAvatar extends StatelessWidget {
  const _ModelAvatar({required this.profileUrl, required this.modelName});

  final String? profileUrl;
  final String modelName;

  @override
  Widget build(BuildContext context) {
    const double size = 28;

    if (profileUrl != null && profileUrl!.isNotEmpty) {
      return DecoratedBox(
        decoration: BoxDecoration(
          color: _under(context),
          borderRadius: BorderRadius.circular(AppBorderRadius.small),
        ),
        child: ModelAvatar(size: size, imageUrl: profileUrl, label: modelName),
      );
    }
    return _fallback(context);
  }

  /// The card, not the chosen row's colour: the accent on the avatar's tint is
  /// computed for the first.
  Color _under(BuildContext context) => context.conduitTheme.cardBackground;

  Widget _fallback(BuildContext context) {
    const double size = 28;
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        color: Color.alphaBlend(
          context.conduitTheme.buttonPrimary.withValues(alpha: 0.12),
          _under(context),
        ),
      ),
      child: Center(
        child: Icon(
          !kIsWeb && Platform.isIOS
              ? CupertinoIcons.sparkles
              : Icons.auto_awesome,
          size: IconSize.small,
          color: context.conduitTheme.accentTextOnTint,
        ),
      ),
    );
  }
}

/// Placeholder shown when the model list is loading or empty.
class _OverlayPlaceholder extends StatelessWidget {
  const _OverlayPlaceholder({required this.leading, this.message});

  final Widget leading;
  final String? message;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(
        horizontal: Spacing.sm,
        vertical: Spacing.md,
      ),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          leading,
          if (message != null) ...[
            const SizedBox(width: Spacing.sm),
            Flexible(
              child: Text(
                message!,
                style: Theme.of(context).textTheme.bodySmall
                    ?.copyWith(color: context.conduitTheme.textSecondary),
              ),
            ),
          ],
        ],
      ),
    );
  }
}
