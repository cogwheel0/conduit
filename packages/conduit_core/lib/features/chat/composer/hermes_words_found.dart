import 'dart:async';

import 'package:clock/clock.dart';
import 'package:riverpod/riverpod.dart';

import '../../../providers/app_providers.dart';
import '../../../providers/chat_entry_readiness_providers.dart';
import '../../../providers/chat_picks_session.dart';
import '../../../utils/debug_logger.dart';
import '../../hermes/models/hermes_model.dart';
import '../../hermes/providers/hermes_providers.dart';
import '../../navigation/providers/front_requests.dart';
import '../providers/attached_files_provider.dart';
import '../providers/chat_model_choice.dart' show chooseModelByHand;
import '../providers/chat_providers.dart';
import '../providers/context_attachments_provider.dart';
import 'composer_draft_binding.dart';
import 'composer_draft_context.dart';
import 'composer_draft_store.dart';
import 'launch_hold.dart';
import 'pending_photo_pick.dart';

/// How long a start may take until the account and the Hermes connection are
/// there. Later than that, New Chat no longer changes under the person.
const _startTakes = Duration(seconds: 30);

/// Once at each start: opens New Chat on the Hermes agent whose words wait there,
/// when New Chat's own message box is empty. The default model knows nothing of
/// them, and nobody would see them. It counts as picked by hand, as the default
/// is worked out anew while the account and its models arrive.
///
/// The host's start holds it. A host with one draft for all models has no use
/// for it ([windowsKeepDraftsProvider]).
final hermesWordsFoundProvider = Provider<void>((ref) {
  unawaited(
    _find(ref).catchError((Object error) {
      DebugLogger.warning(
        'hermes-words-not-looked-for',
        scope: 'chat/drafts',
        data: {'errorType': error.runtimeType.toString()},
      );
    }),
  );
});

/// Whether both places can be read and the agent be written to, once that is
/// known. Whether its server answers is no question: the words are what counts.
///
/// False ends the search: a connection that is switched on or signed in to
/// later is a choice of its own, made elsewhere in the app.
final _readyProvider = Provider.autoDispose<bool?>((ref) {
  // First: the connections are not to be loaded sooner than the start does it.
  if (!ref.watch(chatEntryReadyProvider)) return null;
  final hermes = ref.watch(hermesConfigProvider);
  if (!hermes.isUsable || hermes.awaitsSignIn) {
    return hermes.enabled && ref.watch(hermesSecretsLoadingProvider)
        ? null
        : false;
  }
  return newChatDraftOfAnyModel(ref.watch, folderId: null).store == null
      ? null
      : true;
});

Future<void> _find(Ref ref) async {
  // Android closed the app behind a photo's picker: that shows its own box.
  if (PendingPhotoPick.left() != null) return;
  final picks = ref.read(chatPicksSessionProvider.notifier);
  final conversation = picks.conversation;
  bool untouched() =>
      ref.mounted &&
      ref.read(launchHoldProvider).lasts &&
      identical(picks.conversation, conversation) &&
      ref.read(activeConversationProvider) == null &&
      !ref.read(isLoadingConversationProvider) &&
      ref.read(newChatDraftFolderProvider) == null &&
      !ref.read(isManualModelSelectionProvider) &&
      !ref.read(reviewerModeProvider) &&
      !ref.read(temporaryChatEnabledProvider) &&
      !ref.read(frontRequestsProvider).sharesComing &&
      ref.read(prefilledInputTextProvider) == null &&
      ref.read(attachedFilesProvider).isEmpty &&
      ref.read(contextAttachmentsProvider).isEmpty &&
      !ref.read(messageBoxesProvider).beginNewChat &&
      switch (ref.read(selectedModelProvider)) {
        final model? => !isHermesModel(model),
        null => true,
      };

  if (!await _ready(ref) || !untouched()) return;
  final own = newChatDraftOfAnyModel(ref.read, folderId: null);
  if (await _holds(own) || !untouched()) return;
  final agent = hermesSyntheticModel(name: ref.read(hermesConfigProvider).name);
  ComposerDraftContext waiting() => resolveComposerDraftContext(
    ref.read,
    active: null,
    selected: agent,
    pendingFolderId: null,
    temporaryEnabled: false,
  );
  final there = waiting();
  if (!await _holds(there) || !untouched()) return;
  // Another connection was made active meanwhile, or this one is gone.
  if (composerDraftKey(waiting()) != composerDraftKey(there) ||
      !draftOwnerStands(ref.read, there.owner)) {
    return;
  }
  chooseModelByHand(ref, agent);
}

Future<bool> _ready(Ref ref) async {
  final began = clock.now();
  final over = Completer<bool>();
  void end(bool ready) {
    if (!over.isCompleted) over.complete(ready);
  }

  // Not [Ref.listen]: a provider that nobody watches has its listeners paused.
  final watch = ref.container.listen<bool?>(_readyProvider, (_, ready) {
    if (ready == null) return;
    end(ready && clock.now().difference(began) <= _startTakes);
  }, fireImmediately: true);
  final undo = ref.onDispose(() => end(false));
  final ready = await over.future;
  undo();
  watch.close();
  return ready;
}

/// Whether anything unsent is stored at [place], a recording among it. A message that never got to its
/// server is in the draft once that is read, as when its box is shown.
Future<bool> _holds(ComposerDraftContext place) async {
  final store = place.store;
  if (store == null) return false;
  final draft = await store.read(place.scope, place.chatId);
  return !draftIsBlank(draft) ||
      (await store.readItems(place.scope, place.chatId)).isNotEmpty ||
      await store.recordings.listsAny(place.scope, place.chatId);
}
