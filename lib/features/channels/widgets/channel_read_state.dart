import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit_core/features/channels/providers/channel_providers.dart';
import 'package:conduit_core/features/channels/utils/channel_refusal.dart';
import 'package:conduit_core/models/channel.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../shared/theme/theme_extensions.dart';
import '../../../shared/utils/file_refusal_text.dart' show fileNotSentText;
import '../../../shared/widgets/conduit_components.dart';

/// Why a channel could not be read or posted to: the connection, or
/// [otherwise] for any other [error].
String channelFailureText(
  WidgetRef ref,
  AppLocalizations l10n,
  Object? error,
  String otherwise,
) => channelUnreachable(error, online: ref.read(isOnlineProvider))
    ? l10n.unableToConnectServer
    : otherwise;

/// Why files were not sent to a channel.
String channelFileFailureText(
  WidgetRef ref,
  AppLocalizations l10n,
  Object error,
) => fileNotSentText(
  l10n,
  error,
  channelFailureText(ref, l10n, error, l10n.channelSendError),
);

/// Channel [channelId] as far as this session knows it: the open channel when
/// it is this one, else its row in the channel list. The open channel stays
/// when its page goes, and a list being read for another account still holds
/// the last one's.
Channel? watchKnownChannel(WidgetRef ref, String channelId) {
  final active = ref.watch(activeChannelProvider);
  if (active?.id == channelId) return active;
  return ref.watch(
    channelsListProvider.select(
      (list) => list.hasError || list.isReloading
          ? null
          : list.value?.where((channel) => channel.id == channelId).firstOrNull,
    ),
  );
}

extension LastRead on AsyncValue<Object?> {
  /// Whether the last read went through, with none under way: on a connection
  /// that is back, any other is made again.
  bool get isRead => this is AsyncData && !isLoading;
}

/// The messages of a channel or thread as far as they are read: [data] once
/// there are some to show ([own]: of the session signed in now, in a channel
/// that is not [refused]), also when a later read fails; else why there are
/// none, or that they are on their way.
/// The provider tries a failed read again for half a minute, as loading: the
/// reason shows from the first failure on.
class ChannelReadState<T> extends ConsumerWidget {
  const ChannelReadState({
    super.key,
    required this.read,
    required this.own,
    required this.refused,
    required this.empty,
    required this.data,
    required this.loading,
    required this.failed,
    required this.onRetry,
  });

  final AsyncValue<T> read;
  final bool own;
  final bool refused;

  /// Whether what was read shows no message: then a failed read is told.
  final bool empty;
  final Widget Function(T value) data;

  final Widget loading;

  /// Lays out why there are no messages, in their place.
  final Widget Function(Widget reason) failed;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final online = ref.watch(isOnlineProvider);
    if (read.hasValue && own && !(read.hasError && empty)) {
      return data(read.requireValue);
    }
    if (online && !refused && read.isLoading && !read.retrying) return loading;
    final l10n = AppLocalizations.of(context)!;
    return failed(
      Padding(
        padding: const EdgeInsets.all(Spacing.xl),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              refused
                  ? l10n.channelLinkUnavailable
                  : channelFailureText(
                      ref,
                      l10n,
                      read.error,
                      l10n.errorMessage,
                    ),
              textAlign: TextAlign.center,
              style: AppTypography.bodyMediumStyle.copyWith(
                color: context.conduitTheme.textSecondary,
              ),
            ),
            if (!refused) ...[
              const SizedBox(height: Spacing.md),
              ConduitButton(
                text: l10n.retry,
                isCompact: true,
                onPressed: () {
                  if (ref.read(userPermissionsProvider).hasError) {
                    ref.invalidate(userPermissionsProvider);
                  }
                  onRetry();
                },
              ),
            ],
          ],
        ),
      ),
    );
  }
}
