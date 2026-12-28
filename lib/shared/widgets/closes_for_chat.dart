import 'package:flutter/widgets.dart';

/// Settings of a route pushed without the router that may be closed when a
/// chat has to be seen: it holds nothing of the user's. A route without them
/// stays (`NavigationService.closeOverChat`).
final class ClosesForChat extends RouteSettings {
  const ClosesForChat();
}
