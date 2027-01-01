import 'package:conduit/shared/utils/chat_title_text.dart';
import 'package:conduit_core/features/hermes/services/hermes_session_provenance.dart';
import 'package:conduit_core/features/librechat/models/librechat_share.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart';
import 'package:conduit_core/features/sharing/models/resource_access.dart';
import 'package:conduit_core/features/sharing/providers/resource_access_controller.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/primary_account_providers.dart'
    show chatRefusalOwnerProvider;
import 'package:conduit/features/workspace/widgets/resource_sharing_sheet.dart';
import 'package:conduit/core/services/haptic_service.dart';
import 'package:conduit/core/services/native_sheet_bridge.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    as chat;
import 'package:conduit_core/features/chat/views/chat_page_rules.dart'
    show ChatShareSheetRow, chatShareSheetRows;
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/shared/theme/theme_extensions.dart';
import 'package:conduit/shared/utils/server_said_text.dart';
import 'package:conduit/shared/widgets/closes_for_chat.dart';
import 'package:conduit/shared/widgets/conduit_components.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:conduit/shared/widgets/sheet_handle.dart';
import 'package:conduit/shared/widgets/themed_sheets.dart';
import 'package:conduit/shared/widgets/utility_components.dart';
import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:share_plus/share_plus.dart';

/// Opens the Audience session for [conversation], or returns null when there
/// is no signed-in session to open it in. The key is the chat's own id: the
/// link's `share_id` names a snapshot, and the grants hang off the chat.
ResourceAccessController? _openAudience(
  dynamic ref,
  Conversation conversation,
) {
  // A LibreChat link opens for whoever has it (signed in to the server,
  // unless it allows anonymous viewing); there is no audience to choose.
  if (isLibreChatConversation(conversation)) return null;
  return ResourceAccessController.open(
    ref,
    kind: ResourceKind.chat,
    resourceId: conversation.id,
  );
}

/// Asks LibreChat for chat [conversationId]'s link for as long as the sheet
/// waits. An answer that comes later is dropped, not recorded on the chat,
/// so copying never updates a link the sheet did not show.
Future<String?> _lookUpLibreChatLinkInTime(
  dynamic ref,
  String conversationId,
) => chat.lookUpLibreChatShareLink(
  ref,
  conversationId,
  timeout: chat.kChatShareLinkLookupTimeout,
);

/// The share id of LibreChat chat [conversationId]'s link as its server
/// knows it, empty when it has none; null when the server could not say.
/// LibreChat's conversation does not carry its link, so one made in its web
/// app or on another device is only known once looked up.
Future<String?> _lookUpLibreChatLink(
  dynamic ref,
  String conversationId, {
  Future<String?> Function(dynamic ref, String conversationId) lookUp =
      _lookUpLibreChatLinkInTime,
}) async {
  try {
    return await lookUp(ref, conversationId) ?? '';
  } catch (_) {
    return null;
  }
}

/// Whether the sheet asks Open WebUI for [conversation]'s link: the one the
/// chat list shows may have been made or deleted elsewhere since.
bool _looksUpOpenWebUiLink(Conversation conversation) =>
    !isLibreChatConversation(conversation) &&
    !isDirectLocalConversation(conversation) &&
    !isNativeHermesConversation(conversation);

/// Open WebUI chat [conversationId]'s link as its server, or else its stored
/// copy, knows it; null when another account is in use by then.
Future<chat.OpenWebUiShareLinkLookup?> _lookUpOpenWebUiLink(
  dynamic ref,
  String conversationId,
) async {
  try {
    return await chat.lookUpOpenWebUiShareLink(
      ref,
      conversationId,
      timeout: chat.kChatShareLinkLookupTimeout,
    );
  } catch (_) {
    return null;
  }
}

Future<void> showChatShareSheet({
  required BuildContext context,
  required Conversation conversation,
}) async {
  if (isUnsentChat(conversation)) {
    // Its server may have made it since the menu or the list took it.
    final (:id, :gone) = await openableChatId(
      ProviderScope.containerOf(context, listen: false),
      conversation.id,
    );
    if (!context.mounted) return;
    if (id == null || id == conversation.id) {
      final l10n = AppLocalizations.of(context)!;
      AdaptiveSnackBar.show(
        context,
        message: gone == ChatGone.deleted
            ? l10n.notificationDeviceChatGone
            : l10n.chatShareUnavailableUnsent,
        type: AdaptiveSnackBarType.error,
      );
      return;
    }
    conversation = conversation.copyWith(id: id);
  }
  if (PlatformUiCapabilities.isIOS) {
    try {
      return await _showNativeChatShareSheet(
        context: context,
        conversation: conversation,
      );
    } catch (_) {
      if (!context.mounted) {
        return;
      }
    }
  }
  return ThemedSheets.showCustom<void>(
    context: context,
    routeSettings: const ClosesForChat(),
    useSafeArea: true,
    isScrollControlled: true,
    builder: (_) => ChatShareSheet(conversation: conversation),
  );
}

/// Why the link could not be made or updated.
String _notShared(AppLocalizations l10n, Object error) =>
    error is chat.ChatShareForbiddenException
    ? l10n.libraryAccessAccountCantShare
    : chatActionFailed(l10n, error, l10n.chatShareFailed);

/// Why a chat without a link offers nothing: the account may not make one, or
/// its server could not say. Null while it is being asked.
String? _nothingToShare(
  AppLocalizations l10n,
  FeatureAvailabilityReader read,
  Conversation conversation,
) {
  if (!isLibreChatConversation(conversation)) {
    return openWebUiAccountMay(read, 'share')
        ? l10n.unableToConnectServer
        : l10n.libraryAccessAccountCantShare;
  }
  final capabilities = read(libreChatCapabilitiesProvider);
  if (capabilities.isLoading) return null;
  // Rights that came too late for the sheet can allow it after all.
  return capabilities.asData?.value.sharedLinks == false
      ? l10n.libraryAccessAccountCantShare
      : l10n.unableToConnectServer;
}

Future<void> _showNativeChatShareSheet({
  required BuildContext context,
  required Conversation conversation,
}) async {
  final container = ProviderScope.containerOf(context, listen: false);
  final l10n = AppLocalizations.of(context)!;
  final conversationId = conversationScopedId(conversation);
  // The native sheet cannot change once shown: the core asks the chat's
  // server first whether it has a link made elsewhere, so the sheet offers
  // to update or delete it, and whether this account may make one.
  final askedFor = container.read(activeLibreChatAccountProvider)?.id;
  // Nobody else gets the link, or is told of it.
  final openedFor = container.read(chatRefusalOwnerProvider);
  bool isTheirs() => container.read(chatRefusalOwnerProvider) == openedFor;
  final chat.ChatShareLinkState state;
  try {
    state = await chat.lookUpChatShareLink(container, conversation);
  } catch (_) {
    // Another Open WebUI account is in use by now.
    return;
  }
  if (!context.mounted) return;
  // Another LibreChat account in use now would share or delete through its
  // own server, which can hold a chat with the same id: no sheet.
  final libreChat = isLibreChatConversation(conversation);
  bool sameAccount() =>
      isTheirs() &&
      (!libreChat ||
          !chat.libreChatActionAccountChanged(
            openedFor: askedFor,
            active: container.read(activeLibreChatAccountProvider)?.id,
          ));
  if (!sameAccount()) return;
  if (state.unavailable != null) return;
  var linkShareId = state.shareId;
  var hasExistingShare = linkShareId.isNotEmpty;
  // The link shown, when the server could not confirm it: copying then asks
  // again rather than snapshot a link the sheet did not show.
  String? unconfirmedShareId = state.confirmed ? null : linkShareId;
  final canPublish = state.canPublish;

  void showMessage(String message, {required AdaptiveSnackBarType type}) {
    if (!context.mounted || !isTheirs()) return;
    AdaptiveSnackBar.show(context, message: message, type: type);
  }

  if (!canPublish && !hasExistingShare) {
    showMessage(
      _nothingToShare(l10n, container.read, conversation) ??
          l10n.unableToConnectServer,
      type: AdaptiveSnackBarType.error,
    );
    return;
  }

  Rect? shareOriginForContext() {
    final renderObject = context.findRenderObject();
    if (renderObject is! RenderBox || !renderObject.hasSize) {
      return null;
    }
    return renderObject.localToGlobal(Offset.zero) & renderObject.size;
  }

  Future<String> ensureShareUrl() async {
    final link = await chat.shareConversationLink(
      container,
      conversationId,
      unconfirmedShareId: libreChat ? linkShareId : unconfirmedShareId,
    );
    hasExistingShare = true;
    linkShareId = link.shareId;
    unconfirmedShareId = null;
    return link.url;
  }

  /// The link there is, as it is: this account may not update it.
  String linkAsIs() =>
      chat.chatShareLinkUrl(container, conversation, linkShareId);

  /// Copies the link; [announce] is false when the sheet comes straight back
  /// and says so itself, since a toast would sit behind it.
  Future<void> copyLink({required bool announce, bool asIs = false}) async {
    try {
      final url = asIs ? linkAsIs() : await ensureShareUrl();
      if (!isTheirs()) return;
      await Clipboard.setData(ClipboardData(text: url));
      ConduitHaptics.success();
      if (announce) {
        showMessage(l10n.sharedChatCopied, type: AdaptiveSnackBarType.success);
      }
    } catch (error) {
      showMessage(_notShared(l10n, error), type: AdaptiveSnackBarType.error);
    }
  }

  Future<void> shareLink({bool asIs = false}) async {
    try {
      final url = asIs ? linkAsIs() : await ensureShareUrl();
      if (!isTheirs()) return;
      await SharePlus.instance.share(
        ShareParams(text: url, sharePositionOrigin: shareOriginForContext()),
      );
    } catch (error) {
      showMessage(_notShared(l10n, error), type: AdaptiveSnackBarType.error);
    }
  }

  Future<void> deleteLink() async {
    try {
      // The delete reaches the chat's own server (Open WebUI or LibreChat)
      // and checks for its client itself.
      await chat.deleteConversationShareLink(container, conversationId);
      hasExistingShare = false;
      linkShareId = '';
      unconfirmedShareId = null;
      if (isTheirs()) ConduitHaptics.success();
      showMessage(l10n.sharedLinkDeleted, type: AdaptiveSnackBarType.success);
    } catch (error) {
      showMessage(
        chatActionFailed(l10n, error, l10n.deleteSharedLinkFailed),
        type: AdaptiveSnackBarType.error,
      );
    }
  }

  // Captured once, when the share flow opens, not when Who has access is
  // chosen. The row itself only shows while the chat has a link.
  final audience = _openAudience(container, conversation);

  // The native sheet closes on every action. A link created from it brings
  // the sheet straight back, so who has access can be chosen right away.
  var linkJustCopied = false;
  for (var pass = 0; pass < 2; pass++) {
    final reopened = pass > 0;
    final hadLink = hasExistingShare;
    final result = await NativeSheetBridge.instance.presentSheet(
      root: NativeSheetDetailConfig(
        id: 'chat-share',
        title: l10n.shareChat,
        subtitle: linkJustCopied
            ? l10n.sharedChatCopied
            : hasExistingShare
            ? l10n.shareChatExisting
            : l10n.shareChatDescription,
        sections: _nativeShareSections(
          l10n,
          chatShareSheetRows(
            unavailable: false,
            linked: hasExistingShare,
            canPublish: canPublish,
            audienceOffered: state.audienceOffered && audience != null,
          ),
        ),
      ),
      // The first presentation falls back to the Flutter sheet on failure;
      // a failed return trip just ends the flow.
      rethrowErrors: !reopened,
    );

    if (!sameAccount()) return;
    final actionId = result?.actionId;
    final reopenAfterLink =
        !hadLink &&
        audience != null &&
        (actionId == 'copy-link' || actionId == 'share-link');
    linkJustCopied = false;
    switch (actionId) {
      case 'copy-link':
        await copyLink(announce: !reopenAfterLink);
        linkJustCopied = hasExistingShare;
        break;
      case 'copy-link-as-is':
        await copyLink(announce: true, asIs: true);
        break;
      case 'share-link':
        await shareLink();
        break;
      case 'share-link-as-is':
        await shareLink(asIs: true);
        break;
      case 'delete-link':
        await deleteLink();
        break;
      case 'audience':
        if (audience != null && context.mounted) {
          await ResourceSharingSheet.showWith(
            context,
            audience,
            resourceName: chatTitleText(l10n, conversation.title),
          );
        }
        break;
    }

    if (!reopenAfterLink ||
        !hasExistingShare ||
        !context.mounted ||
        !sameAccount()) {
      break;
    }
  }
}

/// The native share sheet's sections for [rows] (the core's
/// `chatShareSheetRows`): copying and sharing, who has access, and deleting.
List<NativeSheetSectionConfig> _nativeShareSections(
  AppLocalizations l10n,
  List<ChatShareSheetRow> rows,
) {
  NativeSheetItemConfig item(ChatShareSheetRow row) => switch (row) {
    ChatShareSheetRow.copyLink ||
    ChatShareSheetRow.updateAndCopyLink => NativeSheetItemConfig(
      id: 'copy-link',
      title: row == ChatShareSheetRow.copyLink
          ? l10n.copyLink
          : l10n.updateAndCopyLink,
      sfSymbol: 'square.on.square',
    ),
    ChatShareSheetRow.copyLinkAsIs => NativeSheetItemConfig(
      id: 'copy-link-as-is',
      title: l10n.copyLink,
      sfSymbol: 'square.on.square',
    ),
    ChatShareSheetRow.shareLink ||
    ChatShareSheetRow.shareLinkAsIs => NativeSheetItemConfig(
      id: row == ChatShareSheetRow.shareLink
          ? 'share-link'
          : 'share-link-as-is',
      title: l10n.shareSystemSheet,
      sfSymbol: 'square.and.arrow.up',
    ),
    ChatShareSheetRow.audience => NativeSheetItemConfig(
      id: 'audience',
      title: l10n.chatShareAudience,
      subtitle: l10n.chatShareAudienceDescription,
      sfSymbol: 'person.2',
      showsDisclosure: true,
    ),
    ChatShareSheetRow.deleteLink => NativeSheetItemConfig(
      id: 'delete-link',
      title: l10n.shareChatDeleteLink,
      subtitle: l10n.shareChatDeleteAndCreate,
      sfSymbol: 'trash',
      destructive: true,
    ),
  };
  final link = [
    for (final row in rows)
      if (row != ChatShareSheetRow.audience &&
          row != ChatShareSheetRow.deleteLink)
        item(row),
  ];
  return [
    if (link.isNotEmpty) NativeSheetSectionConfig(items: link),
    if (rows.contains(ChatShareSheetRow.audience))
      NativeSheetSectionConfig(items: [item(ChatShareSheetRow.audience)]),
    if (rows.contains(ChatShareSheetRow.deleteLink))
      NativeSheetSectionConfig(items: [item(ChatShareSheetRow.deleteLink)]),
  ];
}

class ChatShareSheet extends ConsumerStatefulWidget {
  ChatShareSheet({
    super.key,
    required this.conversation,
    Future<ShareResult> Function(ShareParams params)? share,
    Future<String?> Function(dynamic ref, String conversationId)?
    lookUpLibreChatLink,
  }) : share = share ?? SharePlus.instance.share,
       lookUpLibreChatLink = lookUpLibreChatLink ?? _lookUpLibreChatLinkInTime;

  final Conversation conversation;
  final Future<ShareResult> Function(ShareParams params) share;

  /// Asks LibreChat for a LibreChat chat's link without publishing it.
  final Future<String?> Function(dynamic ref, String conversationId)
  lookUpLibreChatLink;

  @override
  ConsumerState<ChatShareSheet> createState() => _ChatShareSheetState();
}

class _ChatShareSheetState extends ConsumerState<ChatShareSheet>
    with HoldsOpen {
  late final String _conversationSelectionId;

  /// The app's container, which outlives the sheet: a request still out when
  /// the sheet closes records its answer through it.
  late final ProviderContainer _container;
  ResourceAccessController? _audience;
  String? _shareId;
  String? _libreChatAccount;

  bool get _sameAccount =>
      !isLibreChatConversation(widget.conversation) ||
      !chat.libreChatActionAccountChanged(
        openedFor: _libreChatAccount,
        active: _container.read(activeLibreChatAccountProvider)?.id,
      );

  /// [_shareId] as shown when the server could not confirm it.
  String? _unconfirmedShareId;
  bool _isSharing = false;
  bool _isDeleting = false;
  bool _isLookingUp = false;

  /// The link is being made, updated or deleted.
  bool _changesLink = false;

  /// Where to say how that ended once the sheet has gone.
  late final BuildContext _app;

  /// Whom the sheet was opened for: nobody else gets its link, or is told of it.
  late final Object _openedFor;

  bool get _isTheirs => _container.read(chatRefusalOwnerProvider) == _openedFor;

  @override
  bool get holdsOpen => _changesLink;

  @override
  void initState() {
    super.initState();
    _app = Navigator.of(context, rootNavigator: true).context;
    _conversationSelectionId = conversationScopedId(widget.conversation);
    _container = ProviderScope.containerOf(context, listen: false);
    _openedFor = _container.read(chatRefusalOwnerProvider);
    _shareId = widget.conversation.shareId;
    // Captured as the share flow opens, before any request or confirmation.
    _audience = _openAudience(ref, widget.conversation);
    if (isLibreChatConversation(widget.conversation)) {
      _libreChatAccount = _container.read(activeLibreChatAccountProvider)?.id;
      _isLookingUp = true;
      _lookUpLink();
    } else if (_looksUpOpenWebUiLink(widget.conversation)) {
      _isLookingUp = true;
      _lookUpOpenWebUiLinkForSheet();
    }
  }

  /// Finds the Open WebUI chat's link before anything can be copied: one
  /// made or deleted elsewhere may not be stored here yet, and Open WebUI
  /// updates a link the chat has when asked to share.
  Future<void> _lookUpOpenWebUiLinkForSheet() async {
    final found = await _lookUpOpenWebUiLink(
      _container,
      _conversationSelectionId,
    );
    if (!mounted) return;
    setState(() {
      if (found != null && (found.confirmed || found.shareId.isNotEmpty)) {
        _shareId = found.shareId.isEmpty ? null : found.shareId;
      }
      if (found == null || !found.confirmed) {
        _unconfirmedShareId = _shareId ?? '';
      }
      _isLookingUp = false;
    });
  }

  /// Finds a link the LibreChat chat got elsewhere before anything can be
  /// copied, so copying never updates a link the sheet did not show.
  Future<void> _lookUpLink() async {
    final found = await _lookUpLibreChatLink(
      _container,
      _conversationSelectionId,
      lookUp: widget.lookUpLibreChatLink,
    );
    if (!mounted) return;
    setState(() {
      final lookup = libreChatShareLookup(stored: _shareId, answer: found);
      _shareId = lookup.shareId;
      _isLookingUp = false;
    });
  }

  Future<R> _changing<R>(Future<R> Function() change) async {
    _changesLink = true;
    try {
      return await change();
    } finally {
      _changesLink = false;
    }
  }

  Future<String> _ensureShareUrl() async {
    // An existing share is snapshotted again each time the user copies the
    // link, so the URL points at the latest persisted conversation state.
    final link = await _changing(
      () => chat.shareConversationLink(
        _container,
        _conversationSelectionId,
        // Use the sheet's snapshot even if another lookup changed the stored
        // row.
        unconfirmedShareId: isLibreChatConversation(widget.conversation)
            ? _shareId ?? ''
            : _unconfirmedShareId,
      ),
    );
    _unconfirmedShareId = null;
    if (mounted) {
      setState(() => _shareId = link.shareId);
    }
    return link.url;
  }

  /// The link there is, as it is: this account may not update it.
  String _linkAsIs() =>
      chat.chatShareLinkUrl(_container, widget.conversation, _shareId ?? '');

  Future<void> _copyLink({bool asIs = false}) async {
    if (_isSharing || _isDeleting || _isLookingUp || !_sameAccount) return;
    final l10n = AppLocalizations.of(context)!;
    setState(() => _isSharing = true);
    try {
      final url = asIs ? _linkAsIs() : await _ensureShareUrl();
      if (!_isTheirs) return;
      await Clipboard.setData(ClipboardData(text: url));
      ConduitHaptics.success();
      _showSnack(l10n.sharedChatCopied, type: AdaptiveSnackBarType.success);
    } catch (error) {
      _showSnack(_notShared(l10n, error), type: AdaptiveSnackBarType.error);
    } finally {
      if (mounted) {
        setState(() => _isSharing = false);
      }
    }
  }

  Future<void> _shareLink({bool asIs = false}) async {
    if (_isSharing || _isDeleting || _isLookingUp || !_sameAccount) return;
    final l10n = AppLocalizations.of(context)!;
    setState(() => _isSharing = true);
    try {
      final url = asIs ? _linkAsIs() : await _ensureShareUrl();
      if (!_isTheirs) return;
      await widget.share(ShareParams(text: url));
    } catch (error) {
      _showSnack(_notShared(l10n, error), type: AdaptiveSnackBarType.error);
    } finally {
      if (mounted) {
        setState(() => _isSharing = false);
      }
    }
  }

  Future<void> _deleteLink() async {
    if (_isDeleting || _isSharing || _isLookingUp || !_sameAccount) return;
    final l10n = AppLocalizations.of(context)!;
    setState(() => _isDeleting = true);
    try {
      await _changing(
        () => chat.deleteConversationShareLink(
          _container,
          _conversationSelectionId,
        ),
      );
      _unconfirmedShareId = null;
      if (mounted) {
        setState(() => _shareId = null);
      }
      if (_isTheirs) ConduitHaptics.success();
      _showSnack(l10n.sharedLinkDeleted, type: AdaptiveSnackBarType.success);
    } catch (error) {
      _showSnack(
        chatActionFailed(l10n, error, l10n.deleteSharedLinkFailed),
        type: AdaptiveSnackBarType.error,
      );
    } finally {
      if (mounted) {
        setState(() => _isDeleting = false);
      }
    }
  }

  void _showSnack(
    String message, {
    AdaptiveSnackBarType type = AdaptiveSnackBarType.info,
  }) {
    final where = mounted ? context : _app;
    if (!where.mounted || !_isTheirs) return;
    AdaptiveSnackBar.show(where, message: message, type: type);
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final theme = context.conduitTheme;
    final shareId = _shareId;
    final hasExistingShare = shareId != null && shareId.isNotEmpty;
    // Making or updating a link takes the server's permission (LibreChat's
    // role, Open WebUI's `chat.share`, an admin always), deleting one does
    // not: a chat with a link and no permission copies it as it is.
    final canPublish = isLibreChatConversation(widget.conversation)
        ? ref.watch(libreChatSharingOfferedProvider)
        : ref.watch(chat.openWebUiChatActionOfferedProvider('share'));
    final accountChanged =
        isLibreChatConversation(widget.conversation) &&
        chat.libreChatActionAccountChanged(
          openedFor: _libreChatAccount,
          active: ref.watch(activeLibreChatAccountProvider)?.id,
        );
    final rows = chatShareSheetRows(
      unavailable: accountChanged,
      linked: hasExistingShare,
      canPublish: canPublish,
      audienceOffered: _audience != null,
    );
    final asIs = rows.contains(ChatShareSheetRow.copyLinkAsIs);
    final nothingToShare = rows.isEmpty && !accountChanged && !_isLookingUp
        ? _nothingToShare(l10n, ref.watch, widget.conversation)
        : null;

    return DecoratedBox(
      decoration: BoxDecoration(
        color: theme.surfaceBackground,
        borderRadius: const BorderRadius.vertical(
          top: Radius.circular(AppBorderRadius.xl),
        ),
      ),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(
          Spacing.lg,
          0,
          Spacing.lg,
          Spacing.lg,
        ),
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const SheetHandle(),
              Row(
                children: [
                  Icon(
                    CupertinoIcons.link,
                    color: theme.iconPrimary,
                    size: IconSize.lg,
                  ),
                  const SizedBox(width: Spacing.sm),
                  Expanded(
                    child: Text(
                      l10n.shareChat,
                      style: AppTypography.headlineSmallStyle.copyWith(
                        color: theme.textPrimary,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                  SheetCloseButton(
                    tooltip: l10n.closeButtonSemantic,
                    onPressed: () => Navigator.of(context).maybePop(),
                    color: theme.iconSecondary,
                  ),
                ],
              ),
              const SizedBox(height: Spacing.md),
              Text(
                hasExistingShare
                    ? l10n.shareChatExisting
                    : nothingToShare ?? l10n.shareChatDescription,
                style: AppTypography.bodyMediumStyle.copyWith(
                  color: theme.textSecondary,
                  height: 1.35,
                ),
              ),
              if (rows.contains(ChatShareSheetRow.shareLink) || asIs) ...[
                const SizedBox(height: Spacing.lg),
                ConduitButton(
                  key: const Key('chat-share-copy'),
                  text: rows.contains(ChatShareSheetRow.updateAndCopyLink)
                      ? l10n.updateAndCopyLink
                      : l10n.copyLink,
                  onPressed: _isDeleting || _isLookingUp
                      ? null
                      : () => _copyLink(asIs: asIs),
                  isLoading: _isSharing || _isLookingUp,
                  icon: CupertinoIcons.square_on_square,
                  isFullWidth: true,
                ),
                const SizedBox(height: Spacing.sm),
                ConduitButton(
                  key: const Key('chat-share-system'),
                  text: l10n.shareSystemSheet,
                  onPressed: _isDeleting || _isLookingUp
                      ? null
                      : () => _shareLink(asIs: asIs),
                  isSecondary: true,
                  icon: CupertinoIcons.share,
                  isFullWidth: true,
                ),
              ],
              if (rows.contains(ChatShareSheetRow.audience)) ...[
                const SizedBox(height: Spacing.lg),
                InsetGroupedList(
                  children: [
                    UtilityRow(
                      key: const Key('chat-share-audience'),
                      title: l10n.chatShareAudience,
                      subtitle: l10n.chatShareAudienceDescription,
                      leading: Icon(
                        CupertinoIcons.person_2,
                        color: theme.iconPrimary,
                        size: IconSize.medium,
                      ),
                      showChevron: true,
                      onTap: () => ResourceSharingSheet.showWith(
                        context,
                        _audience!,
                        resourceName: chatTitleText(
                          l10n,
                          widget.conversation.title,
                        ),
                      ),
                    ),
                  ],
                ),
              ],
              if (rows.contains(ChatShareSheetRow.deleteLink)) ...[
                const SizedBox(height: Spacing.md),
                InsetGroupedList(
                  children: [
                    UtilityRow(
                      key: const Key('chat-share-delete'),
                      // Like the native sheet: the action, then what it means.
                      title: l10n.shareChatDeleteLink,
                      subtitle: l10n.shareChatDeleteAndCreate,
                      leading: Icon(
                        CupertinoIcons.trash,
                        color: theme.error,
                        size: IconSize.medium,
                      ),
                      destructive: true,
                      enabled: !_isSharing && !_isLookingUp,
                      trailing: _isDeleting
                          ? const ConduitLoadingIndicator(
                              size: IconSize.small,
                              isCompact: true,
                            )
                          : null,
                      onTap: _isDeleting || _isSharing || _isLookingUp
                          ? null
                          : _deleteLink,
                    ),
                  ],
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}
