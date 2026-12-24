import 'dart:async';

import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/channels/providers/channel_providers.dart';
import 'package:conduit_core/features/channels/utils/channel_link_target.dart';
import 'package:conduit_core/models/channel.dart';
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:dio/dio.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../shared/theme/theme_extensions.dart';
import '../../../shared/widgets/conduit_components.dart';

/// Why a channel could not be read or posted to: the connection, or
/// [otherwise] for any other [error].
String channelFailureText(
  AppLocalizations l10n,
  Object? error, {
  required bool online,
  required String otherwise,
}) =>
    !online ||
        error is TimeoutException ||
        error is DioException && error.response == null
    ? l10n.unableToConnectServer
    : otherwise;

/// Channel [channelId]'s row in the channel list, which names it until its
/// details are read, or when they can't be.
Channel? watchListedChannel(WidgetRef ref, String channelId) => ref.watch(
  channelsListProvider.select(
    (list) =>
        list.value?.where((channel) => channel.id == channelId).firstOrNull,
  ),
);

/// The messages of a channel or thread as far as they are read: [data] once
/// there are some, also when a later read fails ([own]: they are of the session
/// signed in now), else why there are none, or that they are on their way.
/// The provider tries a failed read again for half a minute, as loading: the
/// reason shows from the first failure on.
class ChannelReadState<T> extends ConsumerWidget {
  const ChannelReadState({
    super.key,
    required this.read,
    required this.own,
    required this.data,
    required this.loading,
    required this.failed,
    required this.onRetry,
  });

  final AsyncValue<T> read;
  final bool own;
  final Widget Function(T value) data;

  final Widget loading;

  /// Lays out why there are no messages, in their place.
  final Widget Function(Widget reason) failed;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final online = ref.watch(isOnlineProvider);
    if (read.hasValue && (own || !read.isLoading && !read.hasError)) {
      return data(read.requireValue);
    }
    if (online && (!read.hasError || read.isLoading && !read.retrying)) {
      return loading;
    }
    final l10n = AppLocalizations.of(context)!;
    final refused =
        online &&
        refusesChannel(read.error) &&
        ref.watch(isAuthenticatedProvider2);
    return failed(
      Padding(
        padding: const EdgeInsets.all(Spacing.xl),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              channelFailureText(
                l10n,
                read.error,
                online: online,
                otherwise: refused
                    ? l10n.channelLinkUnavailable
                    : l10n.errorMessage,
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
                onPressed: onRetry,
              ),
            ],
          ],
        ),
      ),
    );
  }
}
