import 'package:conduit_protocol/conduit_protocol.dart';

import 'event_bus.dart';
import 'handoff_service.dart';
import 'notes_service.dart';
import 'notifications_service.dart';
import 'ports/chat_refusals.dart';
import 'ui_requests_service.dart';

/// Sends [sessionId], a window that subscribes, what is still open: the
/// questions waiting on an answer, the handoffs, and the Open WebUI chats
/// waiting on the user. A window that opens while a question waits sees it
/// too; otherwise a tool approval asked before the window existed could only
/// be answered by one that no longer does, and a chat that began waiting
/// before a reconnect would never alert. A refused note delete or change of
/// a chat no window has heard of goes to the first that listens for it.
void sendStillOpen(
  EventBus events,
  String sessionId, {
  UiRequestsService? questions,
  HandoffService? handoffs,
  NotificationsService? notifications,
  NotesService? notes,
  ChatRefusalsPort? chatRefusals,
}) {
  for (final request in questions?.pending ?? const <UiRequest>[]) {
    events.emitTo(sessionId, ConduitEventSpecs.uiRequest, request);
  }
  for (final request in handoffs?.pending ?? const <HandoffRequest>[]) {
    events.emitTo(sessionId, ConduitEventSpecs.handoffRequested, request);
  }
  for (final notice in notifications?.waiting ?? const <WaitingNotice>[]) {
    events.emitTo(sessionId, ConduitEventSpecs.notificationsWaiting, notice);
  }
  const changed = ConduitEventSpecs.notesChanged;
  if (events.wantedBy(sessionId, changed.name, null)) {
    for (final refused in notes?.takeRefusedDeletes() ?? const []) {
      events.emitTo(sessionId, changed, refused);
    }
  }
  const chatRefused = ConduitEventSpecs.chatsChangeRefused;
  if (events.wantedBy(sessionId, chatRefused.name, null)) {
    for (final refused in chatRefusals?.takeOwed() ?? const []) {
      events.emitTo(sessionId, chatRefused, refused);
    }
  }
}
