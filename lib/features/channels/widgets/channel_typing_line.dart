import 'dart:math' as math;

import 'package:conduit_core/features/channels/providers/channel_providers.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/shared/theme/theme_extensions.dart';

/// Who is writing in the open channel, in one line over the messages' last strip, on the
/// page's own colour. The strip is there without it, too, so that no message moves.
class ChannelTypingLine extends ConsumerWidget {
  const ChannelTypingLine({super.key});

  static const _padding = EdgeInsets.symmetric(
    horizontal: Spacing.md,
    vertical: Spacing.xxs,
  );

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final typing = ref.watch(channelTypingUsersProvider).values.toList();
    final theme = context.conduitTheme;
    final l10n = AppLocalizations.of(context)!;
    final style = DefaultTextStyle.of(context).style.merge(
      AppTypography.bodySmallStyle.copyWith(
        color: theme.textSecondary,
        fontStyle: FontStyle.italic,
      ),
    );
    // Every line as high as the strip has it, whatever letters a name has.
    final strut = StrutStyle.fromTextStyle(style, forceStrutHeight: true);
    final scaler = MediaQuery.textScalerOf(context);
    Size measured(String text) {
      final painter = TextPainter(
        text: TextSpan(text: text, style: style),
        textDirection: Directionality.of(context),
        textScaler: scaler,
        strutStyle: strut,
        maxLines: 1,
      )..layout();
      final size = painter.size;
      painter.dispose();
      return size;
    }

    String says(List<String> names) => switch (names) {
      [final one] => l10n.channelTypingOne(one),
      [final a, final b] => l10n.channelTypingTwo(a, b),
      _ => l10n.channelTypingMany,
    };
    return SizedBox(
      height: math.max(Spacing.xl, measured('').height + _padding.vertical),
      child: typing.isEmpty
          ? null
          : IgnorePointer(
              child: SafeArea(
                top: false,
                bottom: false,
                child: Align(
                  alignment: AlignmentDirectional.bottomStart,
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      color: theme.surfaceBackground,
                      borderRadius: const BorderRadius.all(
                        Radius.circular(Spacing.sm),
                      ),
                    ),
                    child: Padding(
                      padding: _padding,
                      child: LayoutBuilder(
                        builder: (context, room) => Text(
                          _shortened(
                            typing,
                            says,
                            (text) => measured(text).width <= room.maxWidth,
                          ),
                          semanticsLabel: says(typing),
                          maxLines: 1,
                          softWrap: false,
                          overflow: TextOverflow.ellipsis,
                          style: style,
                          strutStyle: strut,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
    );
  }

  /// What the line [says] with as much of each name as [fits]: its end tells what
  /// they do.
  static String _shortened(
    List<String> names,
    String Function(List<String>) says,
    bool Function(String) fits,
  ) {
    final whole = says(names);
    if (names.length > 2 || fits(whole)) return whole;
    String cut(int length) => says([
      for (final name in names)
        if (name.characters.length <= length)
          name
        else
          '${name.characters.take(length).toString().trimRight()}…',
    ]);
    var short = 1;
    var long = names.map((name) => name.characters.length).reduce(math.max);
    while (long - short > 1) {
      final middle = (short + long) ~/ 2;
      fits(cut(middle)) ? short = middle : long = middle;
    }
    return cut(short);
  }
}
