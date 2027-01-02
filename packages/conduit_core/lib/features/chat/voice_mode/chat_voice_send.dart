/// How a voice call puts what was said into its chat.
library;

import 'dart:async';

import 'package:riverpod/riverpod.dart';

import 'package:conduit_core/features/chat/models/chat_context_attachment.dart';
import 'package:conduit_core/features/chat/composer/draft_boxes.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show
        ChatSendPlaceholderHandle,
        ChatSendVoiceContext,
        EarlierMessagesYes,
        chatMessagesProvider,
        durableSend,
        stopGenerationProvider,
        stoppedAnswersProvider;
import 'package:conduit_core/features/chat/providers/openwebui_chat_prompt_provider.dart'
    show openWebUiAsksHereProvider;
import 'package:conduit_core/features/chat/services/answer_waits.dart';
import 'package:conduit_core/features/chat/services/chat_draft_queue.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/voice/voice_session.dart'
    show ChatVoiceModeNotice;
import 'package:conduit_core/providers/app_providers.dart'
    show activeConversationProvider, isActiveConversationInPlaceRemap;

/// One turn a call sends: the user's words in a Standard call, and in a
/// realtime call a request the voice hands to the chat's model, or what was
/// said with the voice's own reply to it. The same durable send a typed
/// message uses ([durableSend]), with [ref] the call's own. [agreed] is the yes
/// the call took its chat along with, for its first turn.
///
/// A Standard call's words are sent once their turn has started; an answer
/// still being written in the chat ends first. Throws [VoiceWordsNotSent] for
/// words that did not go out for that.
typedef ChatVoiceSend = Future<void> Function(
  dynamic ref,
  String text, {
  List<String>? toolIds,
  List<ChatContextAttachment>? contextAttachments,
  bool isVoiceMode,
  ChatSendVoiceContext? voice,
  void Function(ChatSendPlaceholderHandle handle)?
  onAssistantPlaceholderCreated,
  EarlierMessagesYes? agreed,
});

/// The send a call's turns go through. [durableSend] everywhere mobile runs;
/// a host that follows each turn it starts (the desktop daemon, which
/// projects a chat scope's turns onto its windows) overrides it in its chat
/// scopes, so what is said in a call streams into the chat like a typed
/// message.
final chatVoiceSendProvider = Provider<ChatVoiceSend>((_) => _durableVoiceSend);

/// Words of a call that did not go out: the answer before them could not be
/// stopped, or waits for the person, or another chat is open by now. [kept]
/// says whether they wait, unsent, in the chat they were said in.
final class VoiceWordsNotSent implements Exception {
  const VoiceWordsNotSent({required this.kept});

  /// Leaves [text] unsent in [chat], where anything can wait there.
  VoiceWordsNotSent.leftIn(dynamic ref, QueuedChat? chat, String text)
    : kept =
          chat != null &&
          (ref.read(chatDraftQueueProvider.notifier)
                  as ChatDraftQueueController)
              .waitIn(chat, [text]);

  final bool kept;

  ChatVoiceModeNotice get notice => kept
      ? ChatVoiceModeNotice.wordsWait
      : ChatVoiceModeNotice.transcriptNotSaved;
}

/// Whether an answer that is talked over, and ends with [over], does in time.
Future<bool> talkedOverInTime(Future<void> over) async {
  final late = Completer<bool>();
  final timer = Timer(const Duration(seconds: 5), () => late.complete(false));
  try {
    return await Future.any([over.then((_) => true), late.future]);
  } finally {
    timer.cancel();
  }
}

/// The last message of each chat whose answer this app fetches itself (a Hermes
/// or Direct one): its send lasts as long as that is written.
final class _Answering {
  final sends = <({String? chatId, Future<void> over})>[];
}

final _answeringProvider = Provider<_Answering>((_) => _Answering());

Future<void> _durableVoiceSend(
  dynamic ref,
  String text, {
  List<String>? toolIds,
  List<ChatContextAttachment>? contextAttachments,
  bool isVoiceMode = false,
  ChatSendVoiceContext? voice,
  void Function(ChatSendPlaceholderHandle handle)?
  onAssistantPlaceholderCreated,
  EarlierMessagesYes? agreed,
}) async {
  Future<void> send([void Function()? onTurnStarted]) {
    // A call started over New Chat makes a chat of its own, and takes nothing
    // of the draft there.
    final apart = ref.read(activeConversationProvider) == null;
    Future<void> send() => durableSend(
      ref,
      text,
      null,
      toolIds: toolIds,
      contextAttachments: contextAttachments ?? (apart ? const [] : null),
      isVoiceMode: isVoiceMode,
      voice: voice,
      onAssistantPlaceholderCreated: onAssistantPlaceholderCreated,
      onTurnStarted: onTurnStarted,
      agreed: agreed,
    );
    if (!apart) return send();
    return (ref.read(draftBoxesProvider) as DraftBoxes).apart(send);
  }

  // A realtime call follows its turns itself.
  if (!isVoiceMode || voice != null) return send();

  final answering = ref.read(_answeringProvider) as _Answering;
  final chat = ref.read(activeConversationProvider) as Conversation?;
  final place = chat == null ? null : queuedChatOf(ref, chat);
  final before = answering.sends
      .where((it) => _isShown(ref, it.chatId))
      .lastOrNull;
  if (before case final last?) {
    final over = await _endAnswer(ref, last.over);
    if (!over || !_isShown(ref, chat?.id)) {
      throw VoiceWordsNotSent.leftIn(ref, place, text);
    }
  }

  // From its start on, the person can talk over the answer. What fails later
  // shows on the answer, which the call follows.
  final started = Completer<void>();
  final sending = send(() {
    if (!started.isCompleted) started.complete();
  });
  final over = sending.then<void>((_) {}, onError: (Object _) {});
  await Future.any([sending, started.future]);
  if (!started.isCompleted) return;
  final shown = ref.read(activeConversationProvider) as Conversation?;
  final last = (chatId: shown?.id, over: over);
  answering.sends.add(last);
  unawaited(over.then((_) => answering.sends.remove(last)));
}

/// Whether the chat [id] is the open one, be it under another id by now.
bool _isShown(dynamic ref, String? id) {
  final shown = ref.read(activeConversationProvider)?.id as String?;
  return shown == id || isActiveConversationInPlaceRemap(ref, id, shown);
}

/// Stops the open chat's answer, whose send ends with [over], and says whether
/// it ended in time. One that waits for the person is left alone.
Future<bool> _endAnswer(dynamic ref, Future<void> over) async {
  final answer =
      (ref.read(chatMessagesProvider) as List<ChatMessage>).lastOrNull;
  if (answer != null && answer.role == 'assistant' && answer.isStreaming) {
    if (answerWaitsForPerson(
      answer,
      asksHere: ref.read(openWebUiAsksHereProvider) as bool,
    )) {
      return false;
    }
    final stopped = ref.read(stoppedAnswersProvider) as Set<String>;
    if (!stopped.contains(answer.id)) {
      (ref.read(stopGenerationProvider) as void Function())();
    }
  }
  return talkedOverInTime(over);
}
