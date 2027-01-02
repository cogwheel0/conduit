import 'package:conduit_core/features/direct_connections/services/direct_chat_bridge.dart';
import 'package:conduit_core/features/hermes/models/hermes_approval_state.dart';
import 'package:conduit_core/features/hermes/services/hermes_run_transport.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/openwebui_chat_prompt.dart';

/// Whether [answer] waits for the person: for an approval, or for an answer to
/// a question it asked. Both are given in the chat. [asksHere] is the chat's
/// `openWebUiAsksHereProvider`.
bool answerWaitsForPerson(ChatMessage answer, {required bool asksHere}) {
  if (findPendingOpenWebUiToolPrompt([answer]) != null) return true;
  if (asksHere && answer.isStreaming) return true;
  final metadata = answer.metadata;
  final direct = metadata?[kDirectMcpApprovalMetadataKey];
  if (direct is Map && direct['state'] == 'pending') return true;
  if (metadata?['transport'] != kHermesTransport) return false;
  final approval = metadata?[kHermesApprovalMeta];
  if (approval is Map && hermesApprovalIsOpen(approval['state'])) return true;
  final decision = metadata?[kHermesDecisionMeta];
  return decision is Map && decision['state'] == 'pending';
}

/// Whether [answer], which waited for the person as it was being written, can
/// still be given what it asked for. One that was stopped keeps its card, but
/// only what Open WebUI asks in a finished answer can be answered then.
bool answerCanStillWait(ChatMessage answer) =>
    answer.isStreaming || findPendingOpenWebUiToolPrompt([answer]) != null;
