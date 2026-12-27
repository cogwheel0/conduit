import 'package:conduit_core/features/chat/providers/openwebui_ran_out_questions.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show activeConversationProvider;
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../l10n/app_localizations.dart';
import '../../../shared/theme/theme_extensions.dart';
import '../../../shared/utils/ui_utils.dart';
import '../../../shared/widgets/platform_ui/vocabulary.dart';

/// Under answer [answerId] of the open chat, that what its tool asked ran out
/// before the person answered ([openWebUiRanOutQuestionsProvider]); nothing
/// otherwise.
class QuestionRanOutLine extends ConsumerWidget {
  const QuestionRanOutLine({super.key, required this.answerId});

  final String answerId;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final chatId = ref.watch(
      activeConversationProvider.select((chat) => chat?.id),
    );
    final ranOut = ref.watch(
      openWebUiRanOutQuestionsProvider.select(
        (questions) => questions.has(chatId, answerId),
      ),
    );
    if (!ranOut) return const SizedBox.shrink();
    final theme = context.conduitTheme;
    return Padding(
      padding: const EdgeInsets.only(top: Spacing.sm),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            UiUtils.platformIcon(
              ios: CupertinoIcons.clock,
              android: Icons.schedule,
            ),
            size: IconSize.xs,
            color: theme.textSecondary,
          ),
          const SizedBox(width: Spacing.xs),
          Flexible(
            child: Text(
              AppLocalizations.of(context)!.chatQuestionRanOut,
              style: AppTypography.small.copyWith(color: theme.textSecondary),
            ),
          ),
        ],
      ),
    );
  }
}
