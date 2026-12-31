import 'package:conduit_core/models/chat_title.dart';
import 'package:conduit_core/sync/refused_chat_changes.dart';
import 'package:conduit_protocol/conduit_protocol.dart';

import '../event_bus.dart';

/// How the core says that a server refused a change of a chat
/// (`hostChatChangeRefusedProvider`): the windows are told, each refusal once.
/// One no window heard waits for the first that listens, as long as the
/// session it belongs to lasts ([chatRefusalOwnerProvider]).
final class ChatRefusalsPort {
  EventBus? _events;
  Object? Function() _inCharge = () => null;
  final List<(ChatChangeRefused, Object?)> _owed = [];

  void attach(EventBus events, {required Object? Function() inCharge}) {
    _events = events;
    _inCharge = inCharge;
    // A window may listen already.
    _owed.removeWhere((owed) => owed.$2 == inCharge() && _reaches(owed.$1));
  }

  void detach() => _events = null;

  void refused(ChatRefusal refusal, String title, {required Object? owner}) {
    final refused = ChatChangeRefused(
      refusal: switch (refusal) {
        ChatRefusal.changed => ChatRefusalKind.changed,
        ChatRefusal.moved => ChatRefusalKind.moved,
        ChatRefusal.deleted => ChatRefusalKind.deleted,
        ChatRefusal.gone => ChatRefusalKind.gone,
      },
      title: shownChatNameOf(title),
    );
    if (!_reaches(refused)) _owed.add((refused, owner));
  }

  bool _reaches(ChatChangeRefused refused) =>
      (_events?.emit(ConduitEventSpecs.chatsChangeRefused, refused) ?? 0) > 0;

  /// What no window has heard yet, for one that listens now: nothing of an
  /// session that has ended or an account no longer in charge.
  List<ChatChangeRefused> takeOwed() {
    if (_owed.isEmpty) return const [];
    final owner = _inCharge();
    final owed = [
      for (final (refused, of) in _owed)
        if (of == owner) refused,
    ];
    _owed.clear();
    return owed;
  }
}
