import 'dart:async';

import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/channels/providers/channel_providers.dart';
import 'package:conduit_core/features/channels/utils/channel_link_target.dart';
import 'package:conduit_core/models/channel.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:dio/dio.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show ProviderListenable;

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

/// Whether [error] says that this account may not read the channel or the
/// message, or that it is gone. Open WebUI words a 401 for an account without
/// channels as one for a token that ran out, so the account's own permissions
/// tell the two apart.
bool channelRefusedHere(
  T Function<T>(ProviderListenable<T>) read,
  Object? error,
) {
  if (!refusesChannel(error) || !read(isAuthenticatedProvider2)) return false;
  if (error is! DioException || error.response?.statusCode != 401) return true;
  final features = read(userPermissionsProvider).value?['features'];
  return features is Map && features['channels'] == false;
}

extension LastRead on AsyncValue<Object?> {
  /// Whether the last read went through, with none under way: on a connection
  /// that is back, any other is made again.
  bool get isRead => this is AsyncData && !isLoading;
}

/// The messages of a channel or thread as far as they are read: [data] once
/// there are some, also when a later read fails for want of a connection
/// ([own]: they are of the session signed in now), but not when it is refused;
/// else why there are none, or that they are on their way.
/// The provider tries a failed read again for half a minute, as loading: the
/// reason shows from the first failure on.
class ChannelReadState<T> extends ConsumerWidget {
  const ChannelReadState({
    super.key,
    required this.read,
    required this.own,
    required this.empty,
    required this.data,
    required this.loading,
    required this.failed,
    required this.onRetry,
  });

  final AsyncValue<T> read;
  final bool own;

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
    final refused =
        online && read.hasError && channelRefusedHere(ref.watch, read.error);
    if (read.hasValue &&
        (read.isRead || own && !refused && !(read.hasError && empty))) {
      return data(read.requireValue);
    }
    if (online && (!read.hasError || read.isLoading && !read.retrying)) {
      return loading;
    }
    final l10n = AppLocalizations.of(context)!;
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
