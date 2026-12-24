import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:conduit_core/services/socket_service.dart';
import 'package:flutter_riverpod/misc.dart' show Override;

/// What a channel's page asks of the connection: online, with [socket].
List<Override> channelConnection([SocketService? socket]) => [
  socketServiceProvider.overrideWithValue(socket),
  isOnlineProvider.overrideWithValue(true),
];
