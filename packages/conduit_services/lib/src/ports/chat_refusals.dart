import 'package:conduit_core/providers/primary_account_providers.dart';
import 'package:conduit_core/sync/refused_chat_changes.dart';
import 'package:conduit_protocol/conduit_protocol.dart';

import '../event_bus.dart';

/// How the core says that a server refused a change of a chat
/// (`hostChatChangeRefusedProvider`): the windows are told, each refusal once.
/// One no window heard waits, with its account, for the first that listens.
final class ChatRefusalsPort {
  EventBus? _events;
  PrimaryAccountRef? Function() _inCharge = () => null;
  final List<(ChatChangeRefused, PrimaryAccountRef?)> _owed = [];

  void attach(
    EventBus events, {
    required PrimaryAccountRef? Function() inCharge,
  }) {
    _events = events;
    _inCharge = inCharge;
  }

  void detach() => _events = null;

  void refused(
    ChatRefusal refusal,
    String title, {
    required PrimaryAccountRef? account,
  }) {
    final refused = ChatChangeRefused(
      refusal: switch (refusal) {
        ChatRefusal.changed => ChatRefusalKind.changed,
        ChatRefusal.moved => ChatRefusalKind.moved,
        ChatRefusal.deleted => ChatRefusalKind.deleted,
        ChatRefusal.gone => ChatRefusalKind.gone,
      },
      title: title,
    );
    final reached = _events?.emit(
      ConduitEventSpecs.chatsChangeRefused,
      refused,
    );
    if ((reached ?? 0) == 0) _owed.add((refused, account));
  }

  /// What no window has heard yet, for one that listens now: nothing of an
  /// account no longer in charge.
  List<ChatChangeRefused> takeOwed() {
    if (_owed.isEmpty) return const [];
    final account = _inCharge();
    final owed = [
      for (final (refused, of) in _owed)
        if (of == account) refused,
    ];
    _owed.clear();
    return owed;
  }
}
