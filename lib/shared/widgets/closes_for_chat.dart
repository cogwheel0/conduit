import 'package:flutter/widgets.dart';

import '../services/navigation_service.dart';

/// Settings of a route pushed without the router that may be closed when a
/// chat has to be seen: it holds nothing of the user's, or says when it does
/// ([HoldsOpen]). A route without them stays
/// (`NavigationService.closeOverChat`).
final class ClosesForChat extends RouteSettings {
  const ClosesForChat();
}

/// The content of a [ClosesForChat] route that stays for a while: with words
/// typed in it, or while something is under way whose end only it tells.
mixin HoldsOpen<T extends StatefulWidget> on State<T> {
  bool get holdsOpen;

  bool _holds() => holdsOpen && NavigationService.goesForChat(context);

  @override
  void initState() {
    super.initState();
    NavigationService.unsavedHolders.add(_holds);
  }

  @override
  void dispose() {
    NavigationService.unsavedHolders.remove(_holds);
    super.dispose();
  }
}
