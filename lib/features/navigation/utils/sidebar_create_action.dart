import 'dart:async';

import 'package:conduit/l10n/app_localizations.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:dio/dio.dart' show DioException;
import 'package:intl/intl.dart';

import 'package:conduit_core/error/api_error.dart';
import 'package:conduit_core/error/api_error_handler.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/features/direct_connections/services/direct_model_registry.dart'
    show isLocallyMintedDirectModel;
import 'package:conduit_core/features/hermes/models/hermes_model.dart'
    show isHermesModel, kHermesModelIdPrefix;
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart'
    show hermesConfigProvider, hermesSecretsLoadingProvider;
import 'package:conduit_core/features/navigation/models/sidebar_navigation_model.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:conduit_core/providers/chat_picks_session.dart';
import 'package:conduit_core/services/settings_service.dart';

import '../../../core/services/haptic_service.dart';
import '../../../shared/services/navigation_service.dart';

import 'package:conduit_core/utils/debug_logger.dart';
import 'package:conduit_core/utils/read_settled.dart';

import '../../../shared/utils/api_error_messages.dart';
import '../../../shared/utils/ui_utils.dart';
import '../../../shared/widgets/sidebar_layout_contract.dart';
import '../providers/sidebar_providers.dart';
import '../providers/conversation_selection_provider.dart';

import '../../channels/widgets/channel_form_dialog.dart';

import 'package:conduit_core/features/channels/utils/channel_actions.dart';

import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    as chat;
import 'package:conduit_core/features/chat/services/chat_model_service.dart';
import 'package:conduit_core/features/chat/services/openwebui_session_request.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';

import '../../notes/providers/notes_providers.dart';

typedef SidebarCreateActionHandler = Future<void> Function(
  BuildContext context,
  WidgetRef ref,
);
typedef SidebarCreateActionIconBuilder = IconData Function();

final class SidebarCreateAction {
  const SidebarCreateAction({
    required SidebarCreateActionIconBuilder iconBuilder,
    required this.sfSymbol,
    required this.label,
    required SidebarCreateActionHandler handler,
  }) : _iconBuilder = iconBuilder,
       _handler = handler;

  final String sfSymbol;
  final String Function(AppLocalizations l10n) label;
  final SidebarCreateActionIconBuilder _iconBuilder;
  final SidebarCreateActionHandler _handler;

  IconData get icon => _iconBuilder();

  Future<void> run(BuildContext context, WidgetRef ref) =>
      _handler(context, ref);
}

String _newChatLabel(AppLocalizations l10n) => l10n.newChat;
String _newNoteLabel(AppLocalizations l10n) => l10n.createNote;
String _newChannelLabel(AppLocalizations l10n) => l10n.channelCreateTitle;

IconData _newChatIcon() => UiUtils.newChatIcon;
IconData _newNoteIcon() => UiUtils.newNoteIcon;
IconData _newChannelIcon() => UiUtils.newChannelIcon;

const chatSidebarCreateAction = SidebarCreateAction(
  iconBuilder: _newChatIcon,
  sfSymbol: 'square.and.pencil',
  label: _newChatLabel,
  handler: _startNewChat,
);

const hermesChatSidebarCreateAction = SidebarCreateAction(
  iconBuilder: _newChatIcon,
  sfSymbol: 'square.and.pencil',
  label: _newChatLabel,
  handler: _startNewHermesChat,
);

const noteSidebarCreateAction = SidebarCreateAction(
  iconBuilder: _newNoteIcon,
  sfSymbol: 'doc.badge.plus',
  label: _newNoteLabel,
  handler: _createNote,
);

const channelSidebarCreateAction = SidebarCreateAction(
  iconBuilder: _newChannelIcon,
  sfSymbol: 'number',
  label: _newChannelLabel,
  handler: _createChannel,
);

/// How a New Chat went.
enum NewChatStart {
  started,

  /// Something newer came first while the model was looked up (another
  /// chat, a page, a message sent): nothing started, and nothing to say.
  overtaken,

  /// No model to start one with: the person was told.
  failed,
}

/// The native drawer's New Chat: as the Chats history's, whichever history
/// the hidden Flutter sidebar shows.
Future<NewChatStart> startNewChatFromNativeDrawer(
  BuildContext context,
  WidgetRef ref,
) => _startNewChat(context, ref, anyHistory: true);

/// Unless [anyHistory], a model lookup outlived by a switch to another
/// history starts nothing.
Future<NewChatStart> _startNewChat(
  BuildContext context,
  WidgetRef ref, {
  bool anyHistory = false,
}) async {
  ConduitHaptics.selectionClick();
  final sliding = ref.read(appSettingsProvider).slidingSidebarEnabled;
  if (sliding) {
    ref.read(conversationSelectionProvider.notifier).cancel();
  }
  // It starts at once on the usual model, which the server can still say later. Only
  // where that is a Hermes agent's, which this history starts none on, or could turn
  // out to be, is another one looked for first.
  final known = knownDefaultModel(ref.read);
  final waits = known == null
      ? (ref.read(appSettingsProvider).defaultModel ?? '').startsWith(
              kHermesModelIdPrefix,
            ) ||
            ref.read(preferredBackendProvider) == PreferredBackend.hermes ||
            _hermesCouldStepIn(ref)
      : isHermesModel(known);
  if (sliding && waits && ref.read(openWebUiAccountAvailableProvider)) {
    final epoch = ref.read(openWebUiAuthSessionEpochProvider);
    final api = ref.read(apiServiceProvider);
    final routeRevision = NavigationService.currentRouteRevision;
    final selectionGeneration = ref
        .read(conversationSelectionProvider)
        .generation;
    final selected = ref.read(selectedModelProvider);
    final manual = ref.read(isManualModelSelectionProvider);
    // A message sent while the model is looked up starts or continues a
    // conversation the late New Chat must not clear. Streaming replies change
    // neither.
    final conversationId = ref.read(activeConversationProvider)?.id;
    final sentMessages = _userMessageCount(ref);
    bool isCurrent() =>
        ref.read(activeConversationProvider)?.id == conversationId &&
        _userMessageCount(ref) == sentMessages &&
        ref.read(appSettingsProvider).slidingSidebarEnabled &&
        ref.read(openWebUiAuthSessionEpochProvider) == epoch &&
        identical(ref.read(apiServiceProvider), api) &&
        NavigationService.currentRouteRevision == routeRevision &&
        ref.read(conversationSelectionProvider).generation ==
            selectionGeneration &&
        (!ref.read(isManualModelSelectionProvider) ||
            (manual && identical(ref.read(selectedModelProvider), selected))) &&
        (anyHistory ||
            ref.read(sidebarSelectedHistoryTabProvider) == SidebarTabId.chats);
    var modelsFailed = false;
    final models = await ref.read(modelsProvider.future).catchError((Object _) {
      modelsFailed = true;
      return <Model>[];
    });
    if (!context.mounted || !isCurrent()) return NewChatStart.overtaken;
    // This history starts chats on every backend but Hermes, which has its
    // own. Otherwise the choice follows the default a new chat restores.
    final usable = [
      for (final model in models)
        if (!model.isHidden && !isHermesModel(model)) model,
    ];
    final candidates = chat.folderDefaultModelCandidates(models);
    final defaultId = ref.read(appSettingsProvider).defaultModel;
    final hasDefault = defaultId != null && defaultId.isNotEmpty;
    var model = usable.where((model) => model.id == defaultId).firstOrNull;
    if (model == null &&
        ref.read(preferredBackendProvider) == PreferredBackend.direct) {
      model = usable.where(isLocallyMintedDirectModel).firstOrNull;
    }
    if (model == null && candidates.isNotEmpty) {
      final cached = await ref
          .read(optimizedStorageServiceProvider)
          .getLocalDefaultModel()
          .catchError((Object _) => null);
      if (!context.mounted || !isCurrent()) return NewChatStart.overtaken;
      final fallback = candidates.where((m) => m.id == cached?.id).firstOrNull;
      if (hasDefault) model = fallback;
      if (model == null) {
        final serverDefault = api == null
            ? null
            : await askDefaultModel(
                api,
                listed: candidates,
                known: fallback != null,
              ).catchError((Object _) => null);
        if (!context.mounted || !isCurrent()) return NewChatStart.overtaken;
        model =
            candidates
                .where((model) => model.id == serverDefault)
                .firstOrNull ??
            candidates
                .where((model) => model.name == serverDefault)
                .singleOrNull ??
            fallback;
      }
    }
    model ??= candidates.firstOrNull;
    if (model == null && usable.isNotEmpty) {
      // Only Direct models are on offer: the default decides, and the chat
      // asks for a model where there is none.
      chat.startNewChat(ref);
      NavigationService.router.go(Routes.chat);
      _closeSidebarIfNeeded(context);
      return NewChatStart.started;
    }
    if (model == null) {
      final l10n = AppLocalizations.of(context)!;
      AdaptiveSnackBar.show(
        context,
        message: modelsFailed
            ? l10n.failedToLoadModels
            : l10n.noModelsAvailable,
        type: modelsFailed
            ? AdaptiveSnackBarType.error
            : AdaptiveSnackBarType.info,
      );
      return NewChatStart.failed;
    }
    chat.startNewChat(
      ref,
      modelForNewConversation: model,
      pickedFor: PickedFor.usual,
    );
    unawaited(
      chat.takeNewChatFolderModel(
        ProviderScope.containerOf(context, listen: false),
      ),
    );
  } else {
    chat.startNewChat(ref);
    if (sliding &&
        known == null &&
        ref.read(openWebUiAccountAvailableProvider)) {
      unawaited(
        _sayModelsUnread(
          context,
          ProviderScope.containerOf(context, listen: false),
        ),
      );
    }
  }
  NavigationService.router.go(Routes.chat);
  _closeSidebarIfNeeded(context);
  return NewChatStart.started;
}

/// Where the server has no models, a Hermes agent is the usual one. That isn't known
/// before one of the server's is listed, nor whether Hermes can be used before its
/// credentials have been read.
bool _hermesCouldStepIn(WidgetRef ref) {
  final hermes = ref.read(hermesConfigProvider);
  return (hermes.isUsable ||
          hermes.enabled && ref.read(hermesSecretsLoadingProvider)) &&
      !(ref.read(modelsProvider).value ?? const <Model>[]).any(
        (model) => ModelService.of(model).isOpenWebUi,
      );
}

/// Says that the models could not be read, if the chat started just now is still the
/// new one on show and has none.
Future<void> _sayModelsUnread(
  BuildContext context,
  ProviderContainer container,
) async {
  final session = container.read(chatPicksSessionProvider.notifier);
  final started = session.conversation;
  try {
    await readSettled(container, modelsProvider.future);
    return;
  } catch (_) {
    // Said below.
  }
  if (!context.mounted ||
      !identical(session.conversation, started) ||
      session.draftIsOpenChat ||
      container.read(selectedModelProvider) != null) {
    return;
  }
  AdaptiveSnackBar.show(
    context,
    message: AppLocalizations.of(context)!.failedToLoadModels,
    type: AdaptiveSnackBarType.error,
  );
}

/// Messages the person has sent in the open transcript. Without one there is
/// nothing a late New Chat could clear.
int _userMessageCount(WidgetRef ref) {
  if (!ref.read(chat.chatMessagesProvider.exists)) return 0;
  return ref
      .read(chat.chatMessagesProvider)
      .where((message) => message.role == 'user')
      .length;
}

/// The native drawer's New Chat while it shows the Hermes history: as that
/// history's own.
Future<NewChatStart> startNewHermesChatFromNativeDrawer(
  BuildContext context,
  WidgetRef ref,
) async {
  await _startNewHermesChat(context, ref);
  return NewChatStart.started;
}

Future<void> _startNewHermesChat(BuildContext context, WidgetRef ref) async {
  ConduitHaptics.selectionClick();
  if (ref.read(appSettingsProvider).slidingSidebarEnabled) {
    ref.read(conversationSelectionProvider.notifier).cancel();
  }
  await chat.startNewHermesChat(ref);
  if (!context.mounted) return;
  NavigationService.router.go(Routes.chat);
  _closeSidebarIfNeeded(context);
}

Future<void> _createNote(BuildContext context, WidgetRef ref) async {
  ConduitHaptics.lightImpact();
  final defaultTitle = DateFormat('yyyy-MM-dd').format(DateTime.now());
  final note = await ref
      .read(noteCreatorProvider.notifier)
      .createNote(title: defaultTitle);

  if (note == null || !context.mounted) {
    return;
  }

  NavigationService.router.go('/notes/${note.id}');
  _closeSidebarIfNeeded(context);
}

Future<void> _createChannel(BuildContext context, WidgetRef ref) async {
  ConduitHaptics.lightImpact();
  final container = ProviderScope.containerOf(context, listen: false);
  if (openWebUiAccountGone(container)) return;
  final session = ref.read(openWebUiAuthSessionEpochProvider);
  final l10n = AppLocalizations.of(context)!;
  await showCreateChannelFormDialog(
    context,
    onSubmit: (form) async {
      try {
        await createGroupChannel(
          container,
          session: session,
          name: form.name,
          description: form.description,
          isPrivate: form.isPrivate,
        );
        return null;
      } on OpenWebUiAccountChangedException {
        // Not the account in charge now, which has nothing to hear of it.
        return null;
      } catch (error, stackTrace) {
        DebugLogger.error(
          'create-channel-failed',
          scope: 'navigation/sidebar-create',
          error: error,
          stackTrace: stackTrace,
        );
        return switch (error) {
          OpenWebUiNotConnectedException() => l10n.unableToConnectServer,
          DioException() || ApiError() => describeApiError(
            ApiErrorHandler().transformError(error, logErrorDetails: false),
            l10n,
          ),
          _ => l10n.channelCreateError,
        };
      }
    },
  );
}

void _closeSidebarIfNeeded(BuildContext context) {
  closeSidebarDrawerIfOverlay(context);
}
