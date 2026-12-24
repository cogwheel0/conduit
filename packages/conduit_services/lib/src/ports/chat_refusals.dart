import 'package:conduit_core/providers/primary_account_providers.dart';
import 'package:conduit_core/sync/refused_chat_changes.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:riverpod/riverpod.dart';

import '../event_bus.dart';

/// How the core says that a server refused a change of a chat
/// (`hostChatChangeRefusedProvider`): the windows are told, each refusal once.
/// One found before the services or a window were there waits for the first
/// window that listens.
final class ChatRefusalsPort {
  (EventBus, ProviderContainer)? _to;
  final List<(ChatChangeRefused, PrimaryAccountRef?)> _owed = [];
  final List<ChatChangeRefused> _early = [];

  void attach(EventBus events, ProviderContainer container) {
    _to = (events, container);
    _early
      ..forEach(_tell)
      ..clear();
  }

  void detach() => _to = null;

  void refused(ChatRefusal refusal, String title) => _tell(
    ChatChangeRefused(
      refusal: switch (refusal) {
        ChatRefusal.changed => ChatRefusalKind.changed,
        ChatRefusal.moved => ChatRefusalKind.moved,
        ChatRefusal.deleted => ChatRefusalKind.deleted,
        ChatRefusal.gone => ChatRefusalKind.gone,
        ChatRefusal.goneKept => ChatRefusalKind.goneKept,
      },
      title: title,
    ),
  );

  void _tell(ChatChangeRefused refused) {
    final to = _to;
    if (to == null) {
      _early.add(refused);
      return;
    }
    final (events, container) = to;
    if (events.emit(ConduitEventSpecs.chatsChangeRefused, refused) > 0) return;
    _owed.add((refused, container.read(primaryAccountProvider)));
  }

  /// What no window has heard yet, for one that listens now: nothing of an
  /// account no longer in charge.
  List<ChatChangeRefused> takeOwed() {
    final to = _to;
    if (to == null || _owed.isEmpty) return const [];
    final account = to.$2.read(primaryAccountProvider);
    final owed = [
      for (final (refused, of) in _owed)
        if (of == account) refused,
    ];
    _owed.clear();
    return owed;
  }
}
