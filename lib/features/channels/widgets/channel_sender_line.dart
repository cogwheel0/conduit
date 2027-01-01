import 'package:conduit_core/models/channel_message.dart';
import 'package:flutter/widgets.dart';

import '../../../shared/theme/theme_extensions.dart';
import '../../../shared/utils/locale_display_formatters.dart';
import '../utils/mention_utils.dart';
import 'channel_app_content.dart';

/// Who wrote [message], with the "App" label for an app, and when.
class ChannelSenderLine extends StatelessWidget {
  const ChannelSenderLine(this.message, {super.key});

  final ChannelMessage message;

  @override
  Widget build(BuildContext context) {
    final color = context.conduitTheme.textSecondary;
    final created = message.createdDateTime;
    return Row(
      children: [
        Flexible(
          child: Text(
            messageDisplayName(message),
            style: AppTypography.bodySmallStyle.copyWith(
              color: color,
              fontWeight: FontWeight.w500,
              letterSpacing: 0.1,
            ),
            overflow: TextOverflow.ellipsis,
          ),
        ),
        if (message.isAppMessage) ...[
          const SizedBox(width: Spacing.xs),
          const ChannelAppBadge(),
        ],
        if (created != null) ...[
          const SizedBox(width: Spacing.sm),
          Text(
            LocaleDisplayFormatters.compactRelativeTime(context, created),
            style: AppTypography.labelSmallStyle.copyWith(color: color),
          ),
        ],
      ],
    );
  }
}
