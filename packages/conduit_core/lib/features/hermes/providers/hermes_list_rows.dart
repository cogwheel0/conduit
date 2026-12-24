import 'package:riverpod/riverpod.dart';

import 'package:conduit_core/features/hermes/services/hermes_backend_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart';

final Expando<HermesBackendService> _readFrom = Expando(
  'hermes-list-read-from',
);

/// [list], marked as [service]'s answer, for [hermesStillRead].
T hermesReadFrom<T extends Object>(HermesBackendService service, T list) {
  _readFrom[list] = service;
  return list;
}

/// What [list] shows for [service], the connection in use: also while it is
/// read again, or could not be, what this connection last answered. A list
/// that reloads for another connection still holds the last one's answer,
/// which is left out.
T? hermesStillRead<T extends Object>(
  HermesBackendService? service,
  AsyncValue<T?> list,
) {
  final value = list.value;
  if (value == null || list is AsyncData) return value;
  return service != null && identical(_readFrom[value], service)
      ? value
      : null;
}

/// Whether the gateway of [service] said itself that it has no Bot Mode, so
/// that a read that fails now leaves nothing out. An empty roster doesn't
/// say so.
bool hermesLacksBots(HermesBackendService? service) =>
    service is HermesDesktopApiService && service.lacksBots;

/// [hermesLacksBots], of Group Chats.
bool hermesLacksRooms(HermesBackendService? service) =>
    service is HermesDesktopApiService && service.lacksRooms;
