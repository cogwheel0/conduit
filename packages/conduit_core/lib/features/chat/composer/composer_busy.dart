// What a chat's message box offers while an answer runs: Stop, Queue, and a
// Hermes Desktop Gateway's Steer and Send Next, what Return does, and, idle
// and empty, a voice call from the round button. The rule every UI follows (mobile's composer, the desktop's, the native
// iPhone page's), held to `test/fixtures/chat_page/busy_composer.json`.
import 'package:riverpod/misc.dart' show Override;
import 'package:riverpod/riverpod.dart';

import 'package:conduit_core/features/chat/composer/composer_availability.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/services/chat_draft_queue.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/providers/app_providers.dart';

/// How long a press on Stop does nothing once it has taken Send's place in the
/// message box: a second press meant for Send. For that button alone, and not
/// for a screen reader's; a key, a menu and every other way stop at once.
const Duration kStopTakesSendsPlace = Duration(milliseconds: 500);

/// What a Hermes Desktop Gateway takes from the message box while it works.
enum ComposerBusyHermes {
  /// Not a Hermes Desktop chat, or nothing runs there.
  none,

  /// A turn the gateway reports running: Steer and Send Next.
  steer,

  /// A turn streaming here that the gateway has not reported running (an
  /// older gateway's): Return sends the words next, and nothing else.
  nextOnly,
}

/// What the open chat's answer allows, before anything is typed.
///
/// * [answering]: a reply is being written: one streaming in the chat, or a
///   Hermes Desktop turn the gateway runs (recovered ones too).
/// * [stop]: that reply is this account's to stop, and is being written: an
///   answer waiting in the outbox has nothing to stop, and offers Cancel.
/// * [queue]: a message typed now is queued behind it
///   ([chatDraftQueueOfferProvider]).
typedef ComposerBusyFacts = ({
  bool answering,
  bool stop,
  bool queue,
  ComposerBusyHermes hermes,
});

/// [ComposerBusyFacts] from what the chat says of itself.
ComposerBusyFacts composerBusyFactsOf({
  required bool streaming,
  required bool ownStreaming,
  required bool queueOffer,
  required bool hermesDesktop,
  HermesDesktopTurnState? turnState,
}) {
  final desktopRunning =
      hermesDesktop && turnState == HermesDesktopTurnState.running;
  return (
    answering: streaming || desktopRunning,
    stop: ownStreaming || desktopRunning,
    queue: queueOffer,
    hermes: desktopRunning
        ? ComposerBusyHermes.steer
        : hermesDesktop && streaming
        ? ComposerBusyHermes.nextOnly
        : ComposerBusyHermes.none,
  );
}

/// [ComposerBusyFacts] for the open chat, read through [read].
ComposerBusyFacts composerBusyFacts(ComposerAvailabilityRead read) {
  final hermesDesktop = hermesTakesBusyMessages(
    read,
    read(selectedModelProvider),
    read(activeConversationProvider),
  );
  return composerBusyFactsOf(
    streaming:
        read(isNextMessageHeldProvider) || read(queueAwaitsCopyProvider),
    ownStreaming: read(isOwnChatStreamingProvider),
    queueOffer: read(chatDraftQueueOfferProvider),
    hermesDesktop: hermesDesktop,
    turnState: hermesDesktop
        ? read(hermesDesktopTurnStateProvider).asData?.value
        : null,
  );
}

/// [composerBusyFacts] for the open chat, as it changes.
final composerBusyFactsProvider = Provider<ComposerBusyFacts>(_busyFacts);

ComposerBusyFacts _busyFacts(Ref ref) => composerBusyFacts(ref.watch);

/// Whether Redirect stands beside Steer and Send Next in the open chat: a
/// Desktop Gateway that serves `session.redirect`
/// ([composerRedirectAvailable]).
final composerRedirectOfferedProvider = Provider<bool>(
  (ref) =>
      composerRedirectAvailable(
        ref.watch,
        ref.watch(selectedModelProvider),
        ref.watch(activeConversationProvider),
      ),
);

/// The busy rule's share of a chat scope: its facts made again in the scope,
/// so they follow its chat and its Hermes turn, not the root's.
List<Override> chatSessionScopedComposerBusyOverrides() => <Override>[
  composerBusyFactsProvider.overrideWith(_busyFacts),
];

/// What Return (Enter, a hardware keyboard's) does with the message box.
enum ComposerBusyReturn {
  /// Sends it: no answer runs.
  send,

  /// Queues it behind the answer.
  queue,

  /// Hands it to the Hermes Desktop turn as the next message.
  sendNext,

  /// Nothing: the words wait.
  nothing,
}

/// What the message box offers now.
///
/// * [stop]: Stop.
/// * [queue]: a Queue control.
/// * [steer]: Steer and Send Next controls.
/// * [returnKey]: what Return does.
/// * [voiceCall]: the round button starts a voice call.
typedef ComposerBusyActions = ({
  bool stop,
  bool queue,
  bool steer,
  ComposerBusyReturn returnKey,
  bool voiceCall,
});

/// What the message box offers with [facts], [typed] words (trimmed, not
/// empty) and [files] in its tray, one of them not [uploading] yet or
/// failed. [sendingDraft]:
/// the words on screen are themselves being sent, so the answer they start
/// is not one to queue them behind. [voiceCall]: the chat offers a voice
/// call from the box.
///
/// [ownModels]: the message has models of its own, picked for it alone (an
/// `@` model, a comparison). A queued message goes to the chat's model, and
/// one handed to Hermes' turn to that turn's, so neither takes it: it waits in
/// the box for the answer's end, and is sent by hand.
///
/// Queue takes files alone, and files still uploading. A Hermes turn takes
/// words alone: with [files] nothing is handed to it, as the words would go
/// without them, and the message waits in the box for the turn's end. An idle
/// send waits for a file still uploading. The round button starts a call only
/// with nothing to send and no answer running, another person's included.
ComposerBusyActions composerBusyActions(
  ComposerBusyFacts facts, {
  required bool typed,
  bool files = false,
  bool uploading = false,
  bool sendingDraft = false,
  bool voiceCall = false,
  bool ownModels = false,
}) {
  final draft = typed || files;
  final waits =
      ownModels &&
      (facts.answering ||
          facts.queue ||
          facts.hermes != ComposerBusyHermes.none);
  return (
    stop: facts.answering && facts.stop,
    queue:
        draft && facts.answering && !sendingDraft && facts.queue && !waits,
    steer:
        typed && !files && facts.hermes == ComposerBusyHermes.steer && !waits,
    returnKey: waits
        ? ComposerBusyReturn.nothing
        : facts.queue && draft
        ? ComposerBusyReturn.queue
        : !draft || uploading
        ? ComposerBusyReturn.nothing
        : facts.hermes != ComposerBusyHermes.none
        ? (files ? ComposerBusyReturn.nothing : ComposerBusyReturn.sendNext)
        : facts.answering
        ? ComposerBusyReturn.nothing
        : ComposerBusyReturn.send,
    voiceCall: voiceCall && !draft && !facts.answering,
  );
}
