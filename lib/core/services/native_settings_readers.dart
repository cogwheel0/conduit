import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show ProviderListenable;

import 'package:conduit_core/features/native_screens/native_screen_choice.dart'
    show nativeScreensOfferedProvider;

import '../../features/chat/providers/text_to_speech_provider.dart';
import '../../features/chat/services/voice_input_service.dart'
    show
        localVoiceRecognitionAvailableProvider,
        serverVoiceRecognitionAvailableProvider;

import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show chatDataControlsEntryVisibleProvider;

import '../../l10n/app_localizations.dart';

import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/kept_only_here.dart';
import 'package:conduit_core/providers/openwebui_accounts_controller.dart'
    show waitingMessagesProvider;
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart'
    show PrimaryAccountKind, primaryAccountKindProvider;
import 'package:conduit_core/features/automations/providers/automation_providers.dart'
    show scheduledTasksEntryVisibleProvider;
import 'package:conduit_core/features/calendar/providers/calendar_providers.dart'
    show calendarAvailableProvider;
import 'package:conduit_core/features/integrations/providers/personal_connections_providers.dart'
    show personalConnectionsEntryVisibleProvider;
import 'package:conduit_core/navigation/routes.dart'
    show permittedWorkspaceSections;
import 'package:conduit_core/features/workspace/providers/workspace_capabilities_provider.dart'
    show workspaceCapabilitiesProvider;

import 'package:conduit_core/utils/debug_logger.dart';
import 'package:conduit_core/features/push/providers/push_providers.dart';

import '../../features/hermes/widgets/hermes_connection_switcher.dart'
    show hermesConnectionPressedProvider;
import '../../features/push/widgets/push_target_actions.dart'
    show pushTargetNeedsAttention;

import 'package:conduit_core/features/direct_connections/providers/direct_connection_providers.dart'
    show
        appleOnDeviceEnabledProvider,
        applePccEnabledProvider,
        applePccPlatformSupportedProvider,
        directConnectionProfilesProvider;

import '../utils/native_sheet_utils.dart';
import 'native_sheet_bridge.dart';
import '../../features/settings/pages/push_page_ids.dart'
    show buildPushTargetLoadingPage;

import 'package:conduit_core/features/chat/server_speech/server_speech.dart';
import 'package:conduit_core/features/chat/server_speech/server_speech_providers.dart';

import '../../shared/theme/theme_providers.dart';
import '../utils/account_display.dart';

/// Reads a provider once; both `Ref.read` and `WidgetRef.read` fit.
typedef NativeSheetProviderReader = T Function<T>(
  ProviderListenable<T> provider,
);

/// Which root rows the signed-in account is offered right now, read from the
/// providers the Flutter Settings page watches.
NativeProfileRootVisibility readNativeProfileRootVisibility(
  NativeSheetProviderReader read,
) => NativeProfileRootVisibility(
  showCalendar: read(calendarAvailableProvider),
  canManageWorkspace: read(workspaceCapabilitiesProvider).maybeWhen(
    data: (value) => permittedWorkspaceSections(value).isNotEmpty,
    orElse: () => false,
  ),
  showScheduledTasks: read(scheduledTasksEntryVisibleProvider),
  showPersonalConnections: read(personalConnectionsEntryVisibleProvider),
  showChatDataControls: read(chatDataControlsEntryVisibleProvider),
  showNotificationsWithoutAccount:
      !demoIsOn(read) && read(notificationsWithoutAccountProvider),
  showLibreChatPersonalization:
      !demoIsOn(read) &&
      read(primaryAccountKindProvider) == PrimaryAccountKind.libreChat,
  // Asked of iOS as Settings opens; false until it has answered.
  showLabs: read(nativeScreensOfferedProvider).value ?? false,
  inDemo: read(reviewerModeProvider),
);

/// The Hermes connection to show as in use: the one picked last until the switch to
/// it has ended; null while Hermes is off.
String? _hermesMarkedId(NativeSheetProviderReader read) =>
    read(hermesConnectionPressedProvider) ??
    (read(hermesEnabledProvider)
        ? read(hermesActiveConnectionIdProvider)
        : null);

/// Whom the account card atop the native Settings root is for, and what it
/// says, read now. An Open WebUI account's card opens its profile, with
/// Accounts in a row of its own, so it does not count the others.
({AccountCardKind kind, String title, String? subtitle}) readNativeAccountCard(
  NativeSheetProviderReader read,
  AppLocalizations l10n, {
  required NativeProfileRootAccount? account,
}) {
  return accountCardSummary(
    l10n,
    signedInName: account?.displayName,
    signedInEmail: account?.email,
    accounts: read(openWebUiAccountsProvider).value ?? const [],
    hermesConnections: read(hermesConnectionsProvider),
    hermesInUseId: _hermesMarkedId(read),
    countsOthers: account == null,
    libreChatPrimary:
        read(primaryAccountKindProvider) == PrimaryAccountKind.libreChat
        ? read(activeLibreChatAccountProvider)
        : null,
    libreChatAccounts:
        read(libreChatRegistryProvider).value?.accounts ?? const [],
    demo: read(reviewerModeProvider),
  );
}

/// Which speech engines can work now, read from the providers the voice
/// features use. Device recognition still being checked counts as able.
NativeVoiceEngineAvailability readNativeVoiceEngineAvailability(
  NativeSheetProviderReader read,
) {
  final tts = read(textToSpeechServiceProvider);
  final server = read(serverSpeechProviderProvider);
  return NativeVoiceEngineAvailability(
    deviceRecognition:
        read(localVoiceRecognitionAvailableProvider).value ?? true,
    serverRecognition: read(serverVoiceRecognitionAvailableProvider),
    lacksVoiceProvider:
        server?.source == ServerSpeechSource.direct && !server!.canTranscribe,
    deviceSpeech: tts.deviceEngineAvailable || !tts.isInitialized,
    serverSpeech: server?.canSynthesize == true,
    voiceSamples: read(voiceSamplesAllowedProvider),
  );
}

/// The language the app is set to, as the App Language row names it: a
/// language tag, or `system`.
String readNativeAppLanguageTag(NativeSheetProviderReader read) =>
    read(appLocaleProvider)?.toLanguageTag() ?? 'system';

/// The saved Open WebUI accounts besides the active one, read now; null
/// when they could not be read.
int? readNativeOtherAccountCount(NativeSheetProviderReader read) {
  final others = read(
    openWebUiAccountsProvider,
  ).value?.where((entry) => !entry.isActive).length;
  if (others == null) return null;
  // Saved LibreChat accounts are others too: signing out of every account
  // would forget them, and their chats, with this one. Not read yet, there
  // may be some.
  // One that can't be read is kept until it is removed itself.
  final libreChat = read(libreChatRegistryProvider).value;
  if (libreChat == null) return null;
  return others + libreChat.accounts.length + libreChat.unread.length;
}

/// The page that signs out of one saved account, read now.
NativeSheetDetailConfig readNativeAccountSignOutDetail(
  NativeSheetProviderReader read,
  AppLocalizations l10n,
) => buildNativeAccountSignOutDetail(
  l10n,
  accounts: read(openWebUiAccountsProvider).value,
  libreChatAccounts:
      read(libreChatRegistryProvider).value?.accounts ?? const [],
);

/// The Add Account page, read now.
NativeSheetDetailConfig readNativeAddAccountDetail(
  NativeSheetProviderReader read,
  AppLocalizations l10n,
) => buildNativeAddAccountDetail(
  l10n,
  libreChatEnabled: read(libreChatBackendEnabledProvider),
);

/// The native Accounts page, read now.
NativeSheetDetailConfig readNativeAccountsDetail(
  NativeSheetProviderReader read,
  AppLocalizations l10n,
) {
  // The Apple toggles default to on: only where Apple Intelligence can exist
  // are they rows.
  final apple = read(applePccPlatformSupportedProvider);
  final libreChatSession = read(libreChatSessionProvider).value;
  return buildNativeAccountsDetail(
    l10n,
    libreChatEnabled: read(libreChatBackendEnabledProvider),
    libreChatAccounts:
        read(libreChatRegistryProvider).value?.accounts ?? const [],
    libreChatUnread: read(libreChatRegistryProvider).value?.unread ?? const [],
    libreChatInChargeId:
        read(primaryAccountKindProvider) == PrimaryAccountKind.libreChat
        ? read(activeLibreChatAccountProvider)?.id
        : null,
    // Only a session known to be signed in is shown in use: one that could
    // not be read keeps its sign-in a tap away.
    libreChatInChargeSignedIn: libreChatSession is LibreChatSignedInState,
    accounts: read(openWebUiAccountsProvider).value,
    hermesConnections: read(hermesConnectionsProvider),
    hermesInUseId: _hermesMarkedId(read),
    directProfiles: read(directConnectionProfilesProvider).value,
    appleOnDevice: apple && read(appleOnDeviceEnabledProvider),
    applePcc: apple && read(applePccEnabledProvider),
    pushAttention: readNativePushAttention(read),
    onlyHere: read(keptOnlyHereProvider),
    messagesWait: readNativeMessagesWait(read),
  );
}

/// Whether messages wait in an account's chats, which signing out loses.
bool readNativeMessagesWait(NativeSheetProviderReader read) {
  final waiting = read(waitingMessagesProvider)();
  return waiting.kept || waiting.lost;
}

/// The push scopes whose setup needs the user, where push is on: the
/// account rows say so, as the Flutter account rows' chip did.
Set<String> readNativePushAttention(NativeSheetProviderReader read) {
  final push = read(pushStateIfUsedProvider);
  return {
    if (push != null && push.enabled)
      for (final target in push.targets.values)
        if (pushTargetNeedsAttention(target)) target.scope,
  };
}

/// The pages of the push targets that need the user, which the Accounts
/// rows' menus open.
List<NativeSheetDetailConfig> readNativePushAttentionPages(
  NativeSheetProviderReader read,
  AppLocalizations l10n,
) => [
  for (final scope in readNativePushAttention(read))
    buildPushTargetLoadingPage(l10n, scope),
];

/// Waits for what the native Accounts page shows from secure storage:
/// LibreChat's saved accounts, rather than showing none, and the session of
/// the one in charge, which while loading is neither signed in nor out.
Future<void> settleNativeAccountsDetail(NativeSheetProviderReader read) async {
  // Not for ever: storage that does not answer leaves the accounts as the
  // providers have them.
  const patience = Duration(seconds: 2);
  try {
    await read(libreChatRegistryProvider.future).timeout(patience);
    if (read(primaryAccountKindProvider) == PrimaryAccountKind.libreChat) {
      await read(libreChatSessionProvider.future).timeout(patience);
    }
  } catch (error) {
    DebugLogger.warning(
      'native-accounts-librechat-unreadable',
      scope: 'native-sheet/hydration',
      data: {'error': error.runtimeType.toString()},
    );
  }
}
