import 'dart:async';

import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/composer/composer_draft_context.dart';
import 'package:conduit_core/database/account_storage_isolation.dart'
    show conversationUsesOpenWebUiStorage;
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show UsesModel, chatModelNow;
import 'package:conduit_core/features/chat/services/chat_model_service.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/interface_settings.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:conduit_core/providers/chat_picks_session.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:riverpod/misc.dart' show ProviderOrFamily;
import 'package:riverpod/riverpod.dart';

/// Whether a dictation that has ended sends its message (Auto-Send): it was
/// dictated into the message box, which held [base] before, it was not
/// [cancelled], and [text], what the box holds now, has new words.
///
/// `dictation_auto_send.json` has the cases; the Mac runs them against its
/// own copy.
bool sendsDictation({
  required String? base,
  required String text,
  required bool cancelled,
  required bool autoSend,
}) =>
    autoSend &&
    !cancelled &&
    base != null &&
    text.trim().isNotEmpty &&
    text.trim() != base.trim();

/// What words are spoken for: the draft with its account and chat, the
/// conversation on screen (two empty ones have the same draft), and the
/// model that would answer, by its service too: two may use one id.
typedef DictationTarget = ({
  ComposerDraftContext draft,
  Object conversation,
  String? modelId,
  ModelService? service,
});

/// Only the send's own answer to which model it goes to counts: while that is
/// still looked for, or is none, there is none to speak to.
DictationTarget dictationTarget(ComposerDraftRead read) {
  final model = switch (chatModelNow(read, read(activeConversationProvider))) {
    UsesModel(:final model) => model,
    _ => null,
  };
  return (
    draft: read(composerDraftContextProvider),
    conversation: read(chatPicksSessionProvider.notifier).conversation,
    modelId: model?.id,
    service: model == null ? null : ModelService.of(model),
  );
}

/// The Open WebUI account's Interface settings, null while it is not signed in.
/// Its own read of them, as it is read anew more often than the others need
/// ([readAccountSwitchesAnew]).
final _accountInterfaceSettingsProvider = FutureProvider<InterfaceSettings?>((
  ref,
) async {
  final api = ref.watch(apiServiceProvider);
  if (api == null || !ref.watch(isAuthenticatedProvider2)) return null;
  final settings = api.getUserSettings();
  final server = api.getServerInterfaceDefaults();
  // The first that fails counts at once: until then the last answer does.
  await Future.wait<Object>([settings, server], eagerError: true);
  return InterfaceSettings.fromUserSettings(
    await settings,
    serverDefaults: (await server).ui,
  );
});

/// Has the account's switches read again, as they may have been set on the
/// web or the Mac since. Until the answer is there, the last one counts.
void readAccountSwitchesAnew(void Function(ProviderOrFamily) invalidate) =>
    invalidate(_accountInterfaceSettingsProvider);

/// The model whose switch counts in the open chat, or in a new one: the one the
/// send finds ([chatModelNow]), or one picked by hand and still looked for.
/// Null while nobody can say.
Model? _nextModel(FeatureAvailabilityReader read) {
  final chat = read(activeConversationProvider);
  // For a watcher: a pick is read from its notifier.
  read(isManualModelSelectionProvider);
  return switch (chatModelNow(read, chat)) {
    UsesModel(:final model) => model,
    _ => read(isManualModelSelectionProvider.notifier).pickIn(chat),
  };
}

/// Whether the next message goes to an Open WebUI account, by [_nextModel]
/// ([accountAutoSendCounts]).
bool goesToOpenWebUi(FeatureAvailabilityReader read) {
  final model = _nextModel(read);
  return accountAutoSendCounts(
    read,
    chat: model == null ? read(activeConversationProvider) : null,
    model: model,
  );
}

/// Whether the next message in [chat] (null for a new one) goes to an Open
/// WebUI account, signed in yet or not, so that its Auto-Send counts: by
/// [model]. While that is not known, an open chat's saved model says it, and
/// with no chat the Chats tab's account, if there is one or may be.
bool accountAutoSendCounts(
  FeatureAvailabilityReader read, {
  required Conversation? chat,
  required Model? model,
}) {
  if (model != null) return answeredByOpenWebUi(read, model);
  if (chat != null) {
    return conversationUsesOpenWebUiStorage(chat) &&
        ModelService.saved(chat.model?.trim() ?? '', chat).isOpenWebUi;
  }
  if (read(primaryAccountKindProvider) != PrimaryAccountKind.openWebUi) {
    return false;
  }
  final server = read(activeServerProvider);
  return server.isLoading || server.hasError || server.value != null;
}

/// The switch that counts in the open chat, as Settings shows it: the
/// [account]'s, which the web client and the Mac use too, or this device's.
/// [on] is null while the account's isn't known.
typedef AccountOrDeviceSwitch = ({bool? on, bool account});

/// [setting] in a chat of the Open WebUI account's, [onDevice] in any other.
AccountOrDeviceSwitch accountOrDeviceSwitch(
  Ref ref,
  InterfaceSwitch setting, {
  required bool Function() onDevice,
}) {
  if (!goesToOpenWebUi(ref.watch)) return (on: onDevice(), account: false);
  final account = lastServerAnswerWhileRefreshed(
    ref.watch(_accountInterfaceSettingsProvider),
  );
  return (on: account?[setting], account: true);
}

typedef AutoSendSwitch = AccountOrDeviceSwitch;

final dictationAutoSendSwitchProvider = Provider<AutoSendSwitch>(
  (ref) => accountOrDeviceSwitch(
    ref,
    InterfaceSwitch.speechAutoSend,
    onDevice: () => ref.watch(
      appSettingsProvider.select((settings) => settings.voiceAutoSendFinal),
    ),
  ),
);

/// Auto-Send for dictation in the open chat ([dictationAutoSendSwitchProvider]).
/// Off while the account's isn't known: nothing goes out unasked.
final dictationAutoSendProvider = NotifierProvider<DictationAutoSend, bool>(
  DictationAutoSend.new,
);

class DictationAutoSend extends AccountOrDeviceSetting {
  @override
  InterfaceSwitch get inAccount => InterfaceSwitch.speechAutoSend;

  @override
  Provider<AccountOrDeviceSwitch> get shown => dictationAutoSendSwitchProvider;

  @override
  Future<void> setOnDevice(bool on) =>
      ref.read(appSettingsProvider.notifier).setVoiceAutoSendFinal(on);
}

/// A setting that is the account's in its chats and this device's in others.
abstract class AccountOrDeviceSetting extends Notifier<bool> {
  InterfaceSwitch get inAccount;
  Provider<AccountOrDeviceSwitch> get shown;
  Future<void> setOnDevice(bool on);

  @override
  bool build() => ref.watch(shown).on ?? false;

  /// Sets the switch that was shown, the [account]'s or this device's, and
  /// completes once it is read back, or that has failed. Throws when it isn't
  /// stored. Nothing if the other one counts by now.
  Future<void> set(bool on, {required bool account}) async {
    if (goesToOpenWebUi(ref.read) != account) return;
    if (!account) return setOnDevice(on);
    final api = ref.read(apiServiceProvider);
    if (api == null || !ref.read(isAuthenticatedProvider2)) {
      throw StateError('No account is signed in');
    }
    await api.updateUserInterfaceSettings(
      InterfaceSettingsChange(switches: {inAccount: on}),
    );
    ref.invalidate(rawUserSettingsProvider);
    ref.invalidate(_accountInterfaceSettingsProvider);
    // Until it can be read, the switch isn't known.
    await _readBack();
  }

  /// Completes with the first answer to the read just begun, or its first
  /// failure: its `future` would wait for every retry. Those go on without it.
  Future<void> _readBack() async {
    final ended = Completer<void>();
    ref.read(_accountInterfaceSettingsProvider);
    final read = ref.container.listen(_accountInterfaceSettingsProvider, (
      _,
      answer,
    ) {
      if (ended.isCompleted || answer.isLoading && !answer.hasError) return;
      ended.complete();
    });
    try {
      await ended.future;
    } finally {
      read.close();
    }
  }
}
